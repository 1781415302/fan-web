package services

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	"fan-web/database"
	"fan-web/models"
	"fan-web/services/matching"
)

type LibraryService struct {
	bangumi *BangumiService
	// matching 可选；nil 表示完整 legacy。由 WithLibraryMatching 注入（S0 接缝）。
	matching *MatchingRuntime
	// newSession 包内测试可注入带 fake Provider 的 Session；生产为 nil。
	newSession func(context.Context) *MatchingSession
	// rootMu 只保护 rootPath 的读写，与 scanMu 分离：
	// 读根目录（GET /library/dirs）不该跟整次扫描（Walk + Bangumi HTTP）抢同一把锁，
	// 否则扫描期间目录列表会一直堵到扫描结束。
	rootMu   sync.RWMutex
	rootPath string
	// scanMu 串行化库扫描，防止两个并发 Scan 对同一分组"先查后插"交错写入，
	// 与数据库唯一索引共同保证不产生重复番剧/剧集。
	scanMu sync.Mutex
}

type LibraryScanResult struct {
	TotalFiles   int                `json:"total_files"`
	Skipped      int                `json:"skipped"`
	NewAnimes    int                `json:"new_animes"`
	NewEpisodes  int                `json:"new_episodes"`
	Unidentified []UnidentifiedFile `json:"unidentified"`
}

type UnidentifiedFile struct {
	FileName   string           `json:"file_name"`
	Reason     string           `json:"reason"`
	FilePath   string           `json:"file_path"`
	Candidates []MatchCandidate `json:"candidates"`
}

type libraryFile struct {
	fileName string
	relDir   string
	fullPath string
}

type parsedLibraryFile struct {
	libraryFile
	parsed ParsedFilename
}

// LibraryOption 配置 LibraryService 的可选接缝。
type LibraryOption func(*LibraryService)

// WithLibraryMatching 注入匹配 Runtime；无 opts 时保持 nil/legacy。
func WithLibraryMatching(r *MatchingRuntime) LibraryOption {
	return func(s *LibraryService) { s.matching = r }
}

// NewLibraryService 构造库扫描服务。没有 opts 时完整 legacy；Scan() 既有签名不变。
func NewLibraryService(bangumi *BangumiService, rootPath string, opts ...LibraryOption) *LibraryService {
	s := &LibraryService{bangumi: bangumi, rootPath: rootPath}
	for _, opt := range opts {
		opt(s)
	}
	return s
}

// SetRootPath 更新视频根目录，初始化完成时调用。
// 只持 rootMu：写入不需要等待正在进行的扫描。
func (s *LibraryService) SetRootPath(rootPath string) {
	s.rootMu.Lock()
	defer s.rootMu.Unlock()
	s.rootPath = rootPath
}

// RootPath 返回当前视频根目录，供 handler 接线 ListSubDirs。
// 只持 rootMu 读锁，不与 scanMu 冲突：扫描期间仍能立即响应。
func (s *LibraryService) RootPath() string {
	s.rootMu.RLock()
	defer s.rootMu.RUnlock()
	return s.rootPath
}

// groupKey 是扫描分组键：同目录同有效标题为一组。
type groupKey struct {
	relDir string
	title  string // effectiveTitle（含季号合成后缀 "第N季"）
}

// scanContext 单次扫描的共享状态。processGroup 串行调用（Scan 持 scanMu），无需锁。
type scanContext struct {
	episodesBySubject map[int]subjectEpisodesResult // subjectID → 本篇剧集（记忆化）
	// rootPath 是本次扫描启动时拷到的快照：扫描全程使用它，
	// 期间根目录被改也不会让本次扫描的遍历与改名判定用上不一致的根。
	rootPath string
}

type subjectEpisodesResult struct {
	episodes []BangumiEpisode
	err      error // 失败也缓存：同次扫描不重复打失败 API
}

// boundTitleMinScore 快通道标题冲突闸，对所有组统一适用。
const boundTitleMinScore = 0.5

func effectiveTitle(parsed ParsedFilename, relDir string) string {
	effTitle := parsed.Title
	if effTitle != "" {
		return effTitle
	}
	hint := DeriveDirTitle(relDir)
	if hint.Title == "" {
		return ""
	}
	season := parsed.Season
	if season == 0 {
		season = hint.Season
	}
	if season > 0 {
		return fmt.Sprintf("%s 第%d季", hint.Title, season)
	}
	return hint.Title
}

func stripSeasonSuffix(title string) string {
	t := stripAll(title, matchSeasonRe)
	t = strings.Join(strings.Fields(t), " ")
	return strings.Trim(t, " -")
}

func (s *LibraryService) Scan() (*LibraryScanResult, error) {
	s.scanMu.Lock()
	defer s.scanMu.Unlock()

	if s.useMatchingV2() {
		return s.scanV2()
	}

	ctx := &scanContext{
		episodesBySubject: make(map[int]subjectEpisodesResult),
		rootPath:          s.RootPath(),
	}

	result := &LibraryScanResult{Unidentified: make([]UnidentifiedFile, 0)}
	allFiles, err := s.collectFiles(ctx.rootPath)
	if err != nil {
		return nil, err
	}
	result.TotalFiles = len(allFiles)

	// 先解析每一个视频（含已关联），按 (relDir, effectiveTitle) 标记真集号 1。
	hasRealEp1 := make(map[groupKey]struct{})
	parsedFiles := make([]parsedLibraryFile, 0, len(allFiles))
	for _, file := range allFiles {
		parsed := ParseFilename(file.fileName)
		eff := effectiveTitle(parsed, file.relDir)
		if parsed.EpisodeNum == 1 && eff != "" {
			hasRealEp1[groupKey{relDir: file.relDir, title: eff}] = struct{}{}
		}
		parsedFiles = append(parsedFiles, parsedLibraryFile{libraryFile: file, parsed: parsed})
	}

	groups := make(map[groupKey][]parsedLibraryFile)
	for _, file := range parsedFiles {
		associated, err := database.IsFileAssociated(file.fileName, file.relDir)
		if err != nil {
			log.Printf("[Library] 查询文件关联状态失败 %q: %v", file.fileName, err)
			addUnidentified(result, file.fileName, file.relDir, "查询文件状态失败")
			continue
		}
		if associated {
			result.Skipped++
			continue
		}

		eff := effectiveTitle(file.parsed, file.relDir)
		if eff == "" {
			addUnidentified(result, file.fileName, file.relDir, "无法解析文件名")
			continue
		}
		if file.parsed.EpisodeNum == 0 {
			if _, marked := hasRealEp1[groupKey{relDir: file.relDir, title: eff}]; marked {
				addUnidentified(result, file.fileName, file.relDir, "同目录已有第 1 集")
				continue
			}
		}
		if file.parsed.EpisodeNum > 0 || file.parsed.Kind == "movie" || isStrongTitle(eff) {
			key := groupKey{relDir: file.relDir, title: eff}
			groups[key] = append(groups[key], file)
			continue
		}
		addUnidentified(result, file.fileName, file.relDir, "无法识别集数")
	}

	keys := make([]groupKey, 0, len(groups))
	for key := range groups {
		keys = append(keys, key)
	}
	sort.Slice(keys, func(i, j int) bool {
		if keys[i].relDir != keys[j].relDir {
			return keys[i].relDir < keys[j].relDir
		}
		return keys[i].title < keys[j].title
	})
	for _, key := range keys {
		s.processGroup(key, groups[key], ctx, result)
	}
	return result, nil
}

func (s *LibraryService) collectFiles(rootPath string) ([]libraryFile, error) {
	files := make([]libraryFile, 0)
	err := filepath.WalkDir(rootPath, func(path string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		// 跳过目录与符号链接。符号链接一并跳过既是防止目录穿越（逃逸 rootPath）
		// 的安全护栏，也意味着指向视频文件的软链不会被扫描入库；当前取舍为
		// 优先安全、不支持软链视频，后续如需支持须对软链目标做在 rootPath 内校验。
		if entry.IsDir() || entry.Type()&os.ModeSymlink != 0 {
			return nil
		}
		name := entry.Name()
		if strings.Contains(name, ":Zone.Identifier") || !videoExts[strings.ToLower(filepath.Ext(name))] {
			return nil
		}
		relPath, err := filepath.Rel(rootPath, path)
		if err != nil {
			return err
		}
		relDir := filepath.Dir(relPath)
		if relDir == "." {
			relDir = ""
		}
		files = append(files, libraryFile{fileName: name, relDir: relDir, fullPath: path})
		return nil
	})
	if err != nil {
		return nil, fmt.Errorf("遍历视频根目录失败: %w", err)
	}
	sort.Slice(files, func(i, j int) bool {
		if files[i].relDir != files[j].relDir {
			return files[i].relDir < files[j].relDir
		}
		return files[i].fileName < files[j].fileName
	})
	return files, nil
}

func (s *LibraryService) subjectEpisodes(ctx *scanContext, subjectID int) ([]BangumiEpisode, error) {
	if ctx != nil {
		if cached, ok := ctx.episodesBySubject[subjectID]; ok {
			return cached.episodes, cached.err
		}
	}
	var episodes []BangumiEpisode
	var err error
	if s.bangumi == nil {
		err = fmt.Errorf("Bangumi 服务不可用")
	} else {
		episodes, err = s.bangumi.ListPublicSubjectEpisodes(subjectID)
	}
	if ctx != nil {
		if ctx.episodesBySubject == nil {
			ctx.episodesBySubject = make(map[int]subjectEpisodesResult)
		}
		ctx.episodesBySubject[subjectID] = subjectEpisodesResult{episodes: episodes, err: err}
	}
	return episodes, err
}

func groupMaxEpNumber(files []parsedLibraryFile, subject *BangumiSubjectInfo) int {
	maxEp := 0
	for _, file := range files {
		ep := 0
		if file.parsed.EpisodeNum > 0 {
			ep = file.parsed.EpisodeNum
		} else if subjectAllowsEpisodeOne(subject, file.parsed) {
			ep = 1
		}
		if ep > maxEp {
			maxEp = ep
		}
	}
	return maxEp
}

func (s *LibraryService) resolveCeiling(ctx *scanContext, subject *BangumiSubjectInfo, files []parsedLibraryFile) int {
	maxEp := groupMaxEpNumber(files, subject)
	if maxEp == 0 {
		return 0
	}
	base := 0
	if subject != nil {
		base = subject.TotalEpisodes
	}
	if maxEp <= base {
		return base
	}
	if subject == nil {
		log.Printf("[Library] 无法拉取剧集上限：条目为空")
		return 0
	}
	episodes, err := s.subjectEpisodes(ctx, subject.ID)
	if err != nil {
		log.Printf("[Library] 获取条目 %d 剧集失败，越界校验放行: %v", subject.ID, err)
		return 0
	}
	return episodeCeiling(subject, episodes)
}

func groupAllProducibleOverflow(files []parsedLibraryFile, subject *BangumiSubjectInfo, ceiling int) bool {
	if ceiling <= 0 {
		return false
	}
	saw := false
	for _, file := range files {
		ep := 0
		if file.parsed.EpisodeNum > 0 {
			ep = file.parsed.EpisodeNum
		} else if subjectAllowsEpisodeOne(subject, file.parsed) {
			ep = 1
		} else {
			continue
		}
		saw = true
		if ep <= ceiling {
			return false
		}
	}
	return saw
}

func boundTitleScore(title string, anime *models.Anime) float64 {
	norm := normalizeTitle(title)
	score := diceBigram(norm, normalizeTitle(anime.Title))
	if cn := diceBigram(norm, normalizeTitle(anime.TitleCn)); cn > score {
		score = cn
	}
	return score
}

func (s *LibraryService) processGroup(key groupKey, files []parsedLibraryFile, ctx *scanContext, result *LibraryScanResult) {
	if len(files) == 0 {
		return
	}
	groupDir := key.relDir
	title := key.title

	// 快通道：先于 bangumi==nil（离线可用）。
	boundAnimes, listErr := database.ListAnimesByFilePath(groupDir)
	if listErr != nil {
		log.Printf("[Library] 按目录查询番剧失败 %q: %v", groupDir, listErr)
	} else if len(boundAnimes) == 1 && boundAnimes[0].BangumiID > 0 {
		anime := boundAnimes[0]
		// 组标题带季号时不剥季硬绑，避免 S02 写进已绑定的 S1。
		if extractSeason(title) == 0 {
			t := stripSeasonSuffix(title)
			if boundTitleScore(t, &anime) >= boundTitleMinScore {
				subject := &BangumiSubjectInfo{
					ID:            anime.BangumiID,
					Name:          anime.Title,
					NameCn:        anime.TitleCn,
					TotalEpisodes: anime.EpCount,
				}
				ceiling := s.resolveCeiling(ctx, subject, files)
				s.persistGroupEpisodes(&anime, files, subject, ceiling, ctx.rootPath, result)
				return
			}
		}
	}

	if s.bangumi == nil {
		addGroupUnidentified(result, files, "Bangumi 服务不可用")
		return
	}

	var searchResults []BangumiSearchItem
	var err error
	if year := groupASCIIYear(files); year != "" {
		searchResults, err = s.bangumi.Search(title + " " + year)
		if err != nil {
			addGroupUnidentified(result, files, "搜索失败: "+err.Error())
			return
		}
	}
	if len(searchResults) == 0 {
		searchResults, err = s.bangumi.Search(title)
		if err != nil {
			addGroupUnidentified(result, files, "搜索失败: "+err.Error())
			return
		}
	}

	// 渐进缩短搜索：完整标题无结果时，逐步去掉末尾单词重试
	if len(searchResults) == 0 {
		words := strings.Fields(title)
		for i := len(words) - 1; i > 0 && len(searchResults) == 0; i-- {
			shorter := strings.Join(words[:i], " ")
			searchResults, err = s.bangumi.Search(shorter)
			if err != nil {
				addGroupUnidentified(result, files, "搜索失败: "+err.Error())
				return
			}
		}
	}

	if len(searchResults) == 0 {
		addGroupUnidentified(result, files, "无搜索结果")
		return
	}

	decision := DecideBangumiMatch(title, searchResults)
	subjectCache := make(map[int]*BangumiSubjectInfo)

	// 组内任一 EpisodeNum==0 且第一轮未 Accept 才走别名轮。纯编号 TV 组零次额外 GetSubject。
	if (!decision.Accept || decision.Winner == nil) && groupHasNoEpisode(files) {
		aliasesByID := make(map[int][]string, len(decision.Candidates))
		for _, cand := range decision.Candidates {
			subject, getErr := s.bangumi.GetSubject(cand.ID)
			if getErr != nil {
				continue
			}
			subjectCache[cand.ID] = subject
			aliasesByID[cand.ID] = subject.Aliases
		}
		decision = DecideBangumiMatchWithAliases(title, searchResults, aliasesByID)
	}

	if !decision.Accept || decision.Winner == nil {
		candidates := decision.Candidates
		if candidates == nil {
			candidates = []MatchCandidate{}
		}
		for _, file := range files {
			result.Unidentified = append(result.Unidentified, UnidentifiedFile{
				FileName:   file.fileName,
				Reason:     "匹配置信度不足",
				FilePath:   file.relDir,
				Candidates: candidates,
			})
		}
		return
	}

	winner := decision.Winner
	subject := subjectCache[winner.ID]
	if subject == nil {
		subject, err = s.bangumi.GetSubject(winner.ID)
		if err != nil {
			log.Printf("[Library] 获取 Bangumi 详情失败 %d，使用搜索结果: %v", winner.ID, err)
			subject = &BangumiSubjectInfo{
				ID:            winner.ID,
				Name:          winner.Name,
				NameCn:        winner.NameCn,
				Summary:       winner.Summary,
				Cover:         winner.Cover,
				TotalEpisodes: winner.EpsCount,
			}
		}
	}

	anime, err := database.GetAnimeByBangumiID(subject.ID)
	if err != nil {
		addGroupUnidentified(result, files, "查询已有番剧失败")
		return
	}
	if anime != nil && NormalizeRelDir(anime.FilePath) != NormalizeRelDir(groupDir) {
		addGroupUnidentified(result, files, fmt.Sprintf("番剧已存在但目录不同（已有: %s，当前: %s）", anime.FilePath, groupDir))
		return
	}
	if anime != nil {
		ceiling := s.resolveCeiling(ctx, subject, files)
		s.persistGroupEpisodes(anime, files, subject, ceiling, ctx.rootPath, result)
		return
	}

	ceiling := s.resolveCeiling(ctx, subject, files)
	if ceiling > 0 && groupMaxEpNumber(files, subject) > 0 && groupAllProducibleOverflow(files, subject, ceiling) {
		addGroupUnidentified(result, files, fmt.Sprintf("全部文件集数超出条目范围（上限 %d），疑似匹配错误", ceiling))
		return
	}
	if !groupProducesAnyEpisode(files, subject) {
		addGroupUnidentified(result, files, "无法识别集数")
		return
	}
	anime, err = database.CreateAnime(&models.Anime{
		Title:     subject.Name,
		TitleCn:   subject.NameCn,
		BangumiID: subject.ID,
		Cover:     subject.Cover,
		Summary:   subject.Summary,
		EpCount:   subject.TotalEpisodes,
		FilePath:  groupDir,
	})
	if err != nil {
		addGroupUnidentified(result, files, "创建番剧失败")
		return
	}
	if NormalizeRelDir(anime.FilePath) != NormalizeRelDir(groupDir) {
		addGroupUnidentified(result, files, fmt.Sprintf("番剧已存在但目录不同（已有: %s，当前: %s）", anime.FilePath, groupDir))
		return
	}
	result.NewAnimes++
	s.persistGroupEpisodes(anime, files, subject, ceiling, ctx.rootPath, result)
}

func (s *LibraryService) persistGroupEpisodes(anime *models.Anime, files []parsedLibraryFile, subject *BangumiSubjectInfo, ceiling int, rootPath string, result *LibraryScanResult) {
	existingEpisodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		addGroupUnidentified(result, files, "查询已有集数失败")
		return
	}
	existingByNumber := make(map[int]models.Episode, len(existingEpisodes))
	for _, episode := range existingEpisodes {
		existingByNumber[episode.EpNumber] = episode
	}
	for _, file := range files {
		epNum := 0
		if file.parsed.EpisodeNum > 0 {
			epNum = file.parsed.EpisodeNum
		} else if subjectAllowsEpisodeOne(subject, file.parsed) {
			epNum = 1
		} else {
			addUnidentified(result, file.fileName, file.relDir, "无法识别集数")
			continue
		}
		if ceiling > 0 && epNum > ceiling {
			addUnidentified(result, file.fileName, file.relDir, fmt.Sprintf("集数超出条目范围（第 %d 集 / 上限 %d）", epNum, ceiling))
			continue
		}
		existing, exists := existingByNumber[epNum]
		if !exists {
			err := database.CreateEpisode(&models.Episode{
				AnimeID:  anime.ID,
				EpNumber: epNum,
				FilePath: file.fileName,
			})
			if err != nil {
				log.Printf("[Library] 创建集数失败 %q: %v", file.fileName, err)
				addUnidentified(result, file.fileName, file.relDir, "创建集数失败")
				continue
			}
			existingByNumber[epNum] = models.Episode{
				EpNumber: epNum,
				FilePath: file.fileName,
			}
			result.NewEpisodes++
			continue
		}
		// 集号已存在且文件名一致：正常跳过。
		if existing.FilePath == file.fileName {
			continue
		}
		// 集号已存在但文件名不一致：若旧文件仍在磁盘上，说明是同一集号的另一个文件，
		// 无法自动判定，报告给用户；若旧文件已不存在，则视为文件改名，更新 file_path。
		oldPath := filepath.Join(rootPath, anime.FilePath, existing.FilePath)
		if _, statErr := os.Stat(oldPath); statErr == nil {
			addUnidentified(result, file.fileName, file.relDir, "集数已存在（旧文件仍在磁盘上），无法自动关联")
			continue
		} else if !os.IsNotExist(statErr) {
			log.Printf("[Library] 检查旧文件 %q 失败: %v", oldPath, statErr)
			addUnidentified(result, file.fileName, file.relDir, "检查旧文件失败")
			continue
		}
		if err := database.UpdateEpisodeFilePath(existing.ID, file.fileName); err != nil {
			log.Printf("[Library] 更新改名文件路径失败 %q: %v", file.fileName, err)
			addUnidentified(result, file.fileName, file.relDir, "更新改名文件路径失败")
			continue
		}
		existingByNumber[epNum] = models.Episode{
			ID:       existing.ID,
			EpNumber: epNum,
			FilePath: file.fileName,
		}
		result.Skipped++
	}
}

func groupHasNoEpisode(files []parsedLibraryFile) bool {
	for _, file := range files {
		if file.parsed.EpisodeNum == 0 {
			return true
		}
	}
	return false
}

func groupASCIIYear(files []parsedLibraryFile) string {
	for _, file := range files {
		if year := filenameASCIIYear(file.fileName); year != "" {
			return year
		}
	}
	return ""
}

func filenameASCIIYear(filename string) string {
	for _, m := range bracketPattern.FindAllStringSubmatch(filename, -1) {
		if yearBracketContentRe.MatchString(m[1]) {
			return m[1]
		}
	}
	return ""
}

func groupProducesAnyEpisode(files []parsedLibraryFile, subject *BangumiSubjectInfo) bool {
	for _, file := range files {
		if file.parsed.EpisodeNum > 0 || subjectAllowsEpisodeOne(subject, file.parsed) {
			return true
		}
	}
	return false
}

func addGroupUnidentified(result *LibraryScanResult, files []parsedLibraryFile, reason string) {
	for _, file := range files {
		addUnidentified(result, file.fileName, file.relDir, reason)
	}
}

func addUnidentified(result *LibraryScanResult, fileName, relDir, reason string) {
	result.Unidentified = append(result.Unidentified, UnidentifiedFile{
		FileName:   fileName,
		Reason:     reason,
		FilePath:   relDir,
		Candidates: []MatchCandidate{},
	})
}

func (s *LibraryService) useMatchingV2() bool {
	return s.matching != nil && s.matching.Engine() == matching.EngineV2
}

func (s *LibraryService) openMatchingSession(ctx context.Context) *MatchingSession {
	if s.newSession != nil {
		return s.newSession(ctx)
	}
	return s.matching.NewSession(ctx)
}

// libraryV2GroupPlan 单目录内一组的决策结果（先不写入）。
type libraryV2GroupPlan struct {
	group     matching.Group
	decision  matching.Decision
	subject   *matching.Subject
	fromBound bool
	bindings  []matching.EpisodeBinding
	rejected  map[string]string
}

// scanV2：ParseFile/GroupFiles → Session.Resolve → CheckBindingConflicts → ReconcileEpisodes(RemoveMissing=false)。
func (s *LibraryService) scanV2() (*LibraryScanResult, error) {
	rootPath := s.RootPath()
	result := &LibraryScanResult{Unidentified: make([]UnidentifiedFile, 0)}

	allFiles, err := s.collectFiles(rootPath)
	if err != nil {
		return nil, err
	}
	result.TotalFiles = len(allFiles)

	// 一次批量读取归属索引代替逐文件问库；索引仅作快照预过滤，
	// 后续跨番冲突仍由认领事务按数据库实时状态裁决。读取失败则整趟作业报错。
	index, err := database.LoadAssociations()
	if err != nil {
		log.Printf("[Library] 读取已关联文件索引失败: %v", err)
		return nil, fmt.Errorf("读取已关联文件索引失败: %w", err)
	}
	associated := make(map[string]bool, len(allFiles))
	for _, file := range allFiles {
		if _, ok := index[database.NewFileKey(NormalizeRelDir(file.relDir), file.fileName)]; ok {
			associated[libraryFileKey(file.relDir, file.fileName)] = true
		}
	}

	inputs := make([]matching.FileInput, 0, len(allFiles))
	for _, file := range allFiles {
		inputs = append(inputs, matching.FileInput{Name: file.fileName, Dir: file.relDir})
	}
	groups := matching.GroupFiles(inputs)

	presentByDir := make(map[string][]string)
	for _, file := range allFiles {
		presentByDir[file.relDir] = append(presentByDir[file.relDir], file.fileName)
	}

	byDir := make(map[string][]matching.Group)
	for _, g := range groups {
		byDir[g.Dir] = append(byDir[g.Dir], g)
	}
	dirs := make([]string, 0, len(byDir))
	for dir := range byDir {
		dirs = append(dirs, dir)
	}
	sort.Strings(dirs)

	session := s.openMatchingSession(context.Background())

	for _, dir := range dirs {
		if err := s.scanV2Directory(session, dir, byDir[dir], associated, presentByDir[dir], result); err != nil {
			log.Printf("[Library] 目录 %q 匹配基础设施错误，已写入的其他目录保留，下次扫描续扫: %v", dir, err)
			return result, err
		}
	}
	return result, nil
}

func libraryFileKey(dir, name string) string {
	return dir + "\x00" + name
}

func (s *LibraryService) scanV2Directory(
	session *MatchingSession,
	dir string,
	groups []matching.Group,
	associated map[string]bool,
	presentFiles []string,
	result *LibraryScanResult,
) error {
	boundAnimes, listErr := database.ListAnimesByFilePath(dir)
	if listErr != nil {
		log.Printf("[Library] 按目录查询番剧失败 %q: %v", dir, listErr)
		boundAnimes = nil
	}
	var bound *BoundMatch
	if len(boundAnimes) == 1 && boundAnimes[0].BangumiID > 0 {
		sub := subjectFromBoundAnime(boundAnimes[0])
		bound = &BoundMatch{Subject: sub, UniqueDirectory: true}
	}

	plans := make([]libraryV2GroupPlan, 0, len(groups))
	for _, full := range groups {
		pending, skipped := splitGroupByAssociation(full, associated)
		result.Skipped += skipped
		if len(pending.Files) == 0 {
			continue
		}

		res, err := session.Resolve(pending, bound)
		if err != nil {
			// 条目级 404：隔离本组，不把整库扫描当基础设施故障终止。
			if errors.Is(err, ErrBangumiNotFound) {
				addPendingUnidentified(result, pending, "条目详情不可访问（可能未公开或无权查看）", nil)
				continue
			}
			return err
		}
		if res.Decision.Candidates == nil {
			res.Decision.Candidates = []matching.Candidate{}
		}

		switch res.Decision.Code {
		case matching.Accepted:
			if res.Subject == nil || res.Subject.ID <= 0 {
				addPendingUnidentified(result, pending, "接受结果缺少条目", matchCandidatesFromDecision(res.Decision))
				continue
			}
			bindings := append([]matching.EpisodeBinding(nil), res.Chapters.Bindings...)
			rejected := res.Chapters.Rejected
			if rejected == nil {
				rejected = map[string]string{}
			}
			for name, reason := range rejected {
				addUnidentifiedWithCandidates(result, name, dir, reason, matchCandidatesFromDecision(res.Decision))
			}
			if len(bindings) == 0 {
				// 已全部拒绝或无可入库编号：不创建空番剧
				if len(rejected) == 0 {
					addPendingUnidentified(result, pending, "无可入库集数绑定", matchCandidatesFromDecision(res.Decision))
				}
				continue
			}
			plans = append(plans, libraryV2GroupPlan{
				group:     pending,
				decision:  res.Decision,
				subject:   res.Subject,
				fromBound: res.FromExistingBound,
				bindings:  bindings,
				rejected:  rejected,
			})
		default:
			reason := res.Decision.Reason
			if reason == "" {
				if res.Decision.Code == matching.NoCandidates {
					reason = "无搜索结果"
				} else {
					reason = "匹配置信度不足"
				}
			}
			addPendingUnidentified(result, pending, reason, matchCandidatesFromDecision(res.Decision))
		}
	}

	if len(plans) == 0 {
		return nil
	}

	batches := make([]matching.BindingBatch, 0, len(plans)+len(boundAnimes))
	for _, plan := range plans {
		batches = append(batches, matching.BindingBatch{
			Dir:       dir,
			SubjectID: plan.subject.ID,
			Existing:  false,
			Bindings:  plan.bindings,
		})
	}
	existingBatches, err := libraryExistingBindingBatches(dir, presentFiles)
	if err != nil {
		return err
	}
	batches = append(batches, existingBatches...)

	conflicts := matching.CheckBindingConflicts(batches)
	conflictReason := make(map[string]string)
	for _, c := range conflicts {
		for _, name := range c.Files {
			if _, ok := conflictReason[name]; ok {
				continue
			}
			conflictReason[name] = c.Reason
		}
	}

	// 按 subject 汇总仍合法的新绑定
	type subjectWrite struct {
		subject   matching.Subject
		fromBound bool
		bindings  []matching.EpisodeBinding
		cands     []MatchCandidate
	}
	bySubject := make(map[int]*subjectWrite)
	subjectOrder := make([]int, 0)

	for _, plan := range plans {
		legal := make([]matching.EpisodeBinding, 0, len(plan.bindings))
		for _, b := range plan.bindings {
			if reason, hit := conflictReason[b.FileName]; hit {
				addUnidentifiedWithCandidates(result, b.FileName, dir, reason, matchCandidatesFromDecision(plan.decision))
				continue
			}
			legal = append(legal, b)
		}
		if len(legal) == 0 {
			continue
		}
		sw, ok := bySubject[plan.subject.ID]
		if !ok {
			sw = &subjectWrite{
				subject:   *plan.subject,
				fromBound: plan.fromBound,
				cands:     matchCandidatesFromDecision(plan.decision),
			}
			bySubject[plan.subject.ID] = sw
			subjectOrder = append(subjectOrder, plan.subject.ID)
		}
		sw.bindings = append(sw.bindings, legal...)
		if plan.fromBound {
			sw.fromBound = true
		}
	}

	for _, sid := range subjectOrder {
		sw := bySubject[sid]
		if err := s.persistSubjectV2(dir, sw.subject, sw.fromBound, sw.bindings, presentFiles, sw.cands, result); err != nil {
			return err
		}
	}
	return nil
}

func splitGroupByAssociation(full matching.Group, associated map[string]bool) (pending matching.Group, skipped int) {
	rebuild := make([]matching.FileInput, 0, len(full.Files))
	for _, ev := range full.Files {
		if associated[libraryFileKey(full.Dir, ev.Name)] {
			skipped++
			continue
		}
		rebuild = append(rebuild, matching.FileInput{Name: ev.Name, Dir: full.Dir})
	}
	if len(rebuild) == 0 {
		return matching.Group{Key: full.Key, Dir: full.Dir}, skipped
	}
	regrouped := matching.GroupFiles(rebuild)
	if len(regrouped) == 1 {
		return regrouped[0], skipped
	}
	// 去掉已关联文件后若拆成多组，仍保留原组 Key，仅携带 pending 证据与原 Query，
	// 由章节核对拒绝不支持编号；不在此处二次拆组写入。
	files := make([]matching.FileEvidence, 0, len(rebuild))
	for _, in := range rebuild {
		files = append(files, matching.ParseFile(in))
	}
	return matching.Group{Key: full.Key, Dir: full.Dir, Files: files, Query: full.Query}, skipped
}

func (s *LibraryService) persistSubjectV2(
	dir string,
	subject matching.Subject,
	fromBound bool,
	bindings []matching.EpisodeBinding,
	presentFiles []string,
	cands []MatchCandidate,
	result *LibraryScanResult,
) error {
	if len(bindings) == 0 {
		return nil
	}

	anime, err := database.GetAnimeByBangumiID(subject.ID)
	if err != nil {
		addBindingsUnidentified(result, dir, bindings, "查询已有番剧失败", cands)
		return nil
	}
	if anime != nil && NormalizeRelDir(anime.FilePath) != NormalizeRelDir(dir) {
		reason := fmt.Sprintf("番剧已存在但目录不同（已有: %s，当前: %s）", anime.FilePath, dir)
		addBindingsUnidentified(result, dir, bindings, reason, cands)
		return nil
	}

	created := false
	if anime == nil {
		if fromBound || !subject.Detailed {
			addBindingsUnidentified(result, dir, bindings, "缺少已核对详情，不能创建新番剧", cands)
			return nil
		}
		anime, err = database.CreateAnime(&models.Anime{
			Title:     subject.Name,
			TitleCn:   subject.NameCn,
			BangumiID: subject.ID,
			Cover:     subject.Cover,
			Summary:   subject.Summary,
			EpCount:   subject.EpisodeCount,
			FilePath:  dir,
		})
		if err != nil {
			addBindingsUnidentified(result, dir, bindings, "创建番剧失败", cands)
			return nil
		}
		if NormalizeRelDir(anime.FilePath) != NormalizeRelDir(dir) {
			reason := fmt.Sprintf("番剧已存在但目录不同（已有: %s，当前: %s）", anime.FilePath, dir)
			addBindingsUnidentified(result, dir, bindings, reason, cands)
			return nil
		}
		created = true
		result.NewAnimes++
	}

	existing, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		addBindingsUnidentified(result, dir, bindings, "查询已有集数失败", cands)
		return nil
	}
	expected := append([]models.Episode(nil), existing...)

	existingByFile := make(map[string]models.Episode, len(existing))
	for _, ep := range existing {
		existingByFile[ep.FilePath] = ep
	}

	desired := append([]models.Episode(nil), existing...)
	newCount := 0
	newBindings := make([]matching.EpisodeBinding, 0, len(bindings))
	for _, b := range bindings {
		if b.FileName == "" || b.StoredNumber <= 0 {
			addUnidentifiedWithCandidates(result, b.FileName, dir, "无效集数绑定", cands)
			continue
		}
		if _, ok := existingByFile[b.FileName]; ok {
			continue
		}
		desired = append(desired, models.Episode{
			AnimeID:  anime.ID,
			EpNumber: b.StoredNumber,
			FilePath: b.FileName,
		})
		newBindings = append(newBindings, b)
		newCount++
	}
	if newCount == 0 {
		// 新建了空番剧但没有可加入剧集：保留可恢复空条目并报告（不删除）。
		if created {
			addBindingsUnidentified(result, dir, bindings, "创建番剧后无新剧集可写入", cands)
		}
		return nil
	}

	if err := database.ReconcileEpisodes(anime.ID, database.EpisodeReconcileInput{
		ExpectedAnime: *anime,
		Expected:      expected,
		Desired:       desired,
		PresentFiles:  append([]string(nil), presentFiles...),
		Renames:       nil,
		RemoveMissing: false,
	}); err != nil {
		log.Printf("[Library] Reconcile 失败 anime=%d dir=%q: %v", anime.ID, dir, err)
		addBindingsUnidentified(result, dir, newBindings, "写入剧集失败: "+err.Error(), cands)
		return nil
	}
	result.NewEpisodes += newCount
	return nil
}

func addPendingUnidentified(result *LibraryScanResult, group matching.Group, reason string, cands []MatchCandidate) {
	if cands == nil {
		cands = []MatchCandidate{}
	}
	for _, ev := range group.Files {
		addUnidentifiedWithCandidates(result, ev.Name, group.Dir, reason, cands)
	}
}

func addBindingsUnidentified(result *LibraryScanResult, dir string, bindings []matching.EpisodeBinding, reason string, cands []MatchCandidate) {
	for _, b := range bindings {
		addUnidentifiedWithCandidates(result, b.FileName, dir, reason, cands)
	}
}

func addUnidentifiedWithCandidates(result *LibraryScanResult, fileName, relDir, reason string, cands []MatchCandidate) {
	if cands == nil {
		cands = []MatchCandidate{}
	}
	// 拷贝切片，避免后续修改共享底层数组。
	copied := append([]MatchCandidate(nil), cands...)
	result.Unidentified = append(result.Unidentified, UnidentifiedFile{
		FileName:   fileName,
		Reason:     reason,
		FilePath:   relDir,
		Candidates: copied,
	})
}
