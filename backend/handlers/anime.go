package handlers

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"log"
	"mime"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gin-gonic/gin"

	"fan-web/database"
	"fan-web/middleware"
	"fan-web/models"
	"fan-web/services"
	"fan-web/services/matching"
	"fan-web/utils"
)

type AnimeHandler struct {
	bangumi     *services.BangumiService
	scanner     *services.ScannerService
	coverClient *http.Client
	coverSem    chan struct{}
	coverLimit  *coverProxyLimiter
	// confirmLocks 收件箱确认按 bangumi_id 的进程内互斥：int → *sync.Mutex。
	confirmLocks sync.Map
}

func NewAnimeHandler(bangumi *services.BangumiService, scanner *services.ScannerService) *AnimeHandler {
	return &AnimeHandler{
		bangumi:     bangumi,
		scanner:     scanner,
		coverClient: newCoverClient(),
		coverSem:    make(chan struct{}, maxCoverConcurrency),
		coverLimit:  &coverProxyLimiter{},
	}
}

// newCoverClient 构造封面代理客户端：每次重定向都重新校验目标主机，最多 3 次。
func newCoverClient() *http.Client {
	client := &http.Client{Timeout: 15 * time.Second}
	client.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if len(via) > maxCoverRedirects {
			return fmt.Errorf("封面代理重定向次数超限")
		}
		if !isTrustedCoverURL(req.URL) {
			return fmt.Errorf("封面代理指向非信任主机")
		}
		return nil
	}
	return client
}

// normalizedImageType 解析并规范化允许的 JPEG/PNG/WebP/GIF 类型。
func normalizedImageType(contentType string) (string, bool) {
	mediaType, _, err := mime.ParseMediaType(contentType)
	if err != nil {
		return "", false
	}
	mediaType = strings.ToLower(mediaType)
	if mediaType == "image/pjpeg" {
		mediaType = "image/jpeg"
	}
	switch mediaType {
	case "image/jpeg", "image/png", "image/webp", "image/gif":
		return mediaType, true
	default:
		return "", false
	}
}

func (h *AnimeHandler) List(c *gin.Context) {
	userID, ok := middleware.CurrentUserID(c)
	if !ok {
		utils.Error(c, utils.CodeUnauthenticated, "未登录")
		return
	}
	page, _ := strconv.Atoi(c.DefaultQuery("page", "1"))
	pageSize, _ := strconv.Atoi(c.DefaultQuery("page_size", "20"))
	keyword := strings.TrimSpace(c.Query("keyword"))
	if page < 1 {
		page = 1
	}
	if pageSize < 1 || pageSize > 100 {
		pageSize = 20
	}

	animes, total, err := database.ListAnimes(page, pageSize, keyword, userID)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "查询番剧列表失败")
		return
	}
	utils.Success(c, gin.H{
		"items":     animes,
		"total":     total,
		"page":      page,
		"page_size": pageSize,
	})
}

func (h *AnimeHandler) Get(c *gin.Context) {
	id, ok := animeID(c)
	if !ok {
		return
	}
	anime, err := database.GetAnimeByID(id)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			utils.Error(c, utils.CodeNotFound, "番剧不存在")
			return
		}
		utils.Error(c, utils.CodeInternal, "查询番剧失败")
		return
	}
	utils.Success(c, anime)
}

// Cover proxies trusted Bangumi cover URLs so mobile clients only need to
// reach the configured server, not the external image host directly.
const (
	maxCoverBytes        = 10 << 20 // 10 MiB
	maxCoverRedirects    = 3
	maxCoverConcurrency  = 4
	coverRateLimitWindow = time.Minute
	coverRateLimitMax    = 120
)

// coverProxyLimiter 封面代理的固定窗口速率限制（按处理器实例），
// 防止任意登录用户对第三方 CDN 产生出站流量放大。
type coverProxyLimiter struct {
	mu     sync.Mutex
	window time.Time
	count  int
}

func (l *coverProxyLimiter) allow(now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if now.Sub(l.window) >= coverRateLimitWindow {
		l.window = now
		l.count = 0
	}
	if l.count >= coverRateLimitMax {
		return false
	}
	l.count++
	return true
}

func (h *AnimeHandler) Cover(c *gin.Context) {
	id, ok := animeID(c)
	if !ok {
		return
	}
	anime, err := database.GetAnimeByID(id)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			c.Status(http.StatusNotFound)
			return
		}
		c.Status(http.StatusInternalServerError)
		return
	}
	coverURL, err := url.Parse(strings.TrimSpace(anime.Cover))
	if err != nil || !isTrustedCoverURL(coverURL) {
		c.Status(http.StatusNotFound)
		return
	}

	// 速率限制与并发上限：防止任意登录用户并发请求造成内存与出站流量放大。
	if h.coverLimit != nil && !h.coverLimit.allow(time.Now()) {
		c.Status(http.StatusTooManyRequests)
		return
	}
	if h.coverSem != nil {
		select {
		case h.coverSem <- struct{}{}:
			defer func() { <-h.coverSem }()
		default:
			c.Status(http.StatusTooManyRequests)
			return
		}
	}

	request, err := http.NewRequestWithContext(c.Request.Context(), http.MethodGet, coverURL.String(), nil)
	if err != nil {
		c.Status(http.StatusBadGateway)
		return
	}
	request.Header.Set("User-Agent", "fan-web/1.0 (private anime library)")
	client := h.coverClient
	if client == nil {
		client = http.DefaultClient
	}
	response, err := client.Do(request)
	if err != nil {
		c.Status(http.StatusBadGateway)
		return
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		c.Status(http.StatusBadGateway)
		return
	}

	declaredType, ok := normalizedImageType(response.Header.Get("Content-Type"))
	if !ok {
		c.Status(http.StatusUnsupportedMediaType)
		return
	}

	if response.ContentLength > maxCoverBytes {
		c.Status(http.StatusBadGateway)
		return
	}

	// 必须先完整校验再返回，避免已发送 200 后才发现超限或类型伪造。
	limited := io.LimitReader(response.Body, maxCoverBytes+1)
	body, readErr := io.ReadAll(limited)
	if readErr != nil {
		c.Status(http.StatusBadGateway)
		return
	}
	if len(body) > maxCoverBytes {
		c.Status(http.StatusBadGateway)
		return
	}
	detectedType, ok := normalizedImageType(http.DetectContentType(body))
	if !ok || detectedType != declaredType {
		c.Status(http.StatusUnsupportedMediaType)
		return
	}
	c.Header("Cache-Control", "private, max-age=86400")
	c.Header("X-Content-Type-Options", "nosniff")
	c.Data(http.StatusOK, detectedType, body)
}

func isTrustedCoverURL(coverURL *url.URL) bool {
	if coverURL == nil || (coverURL.Scheme != "https" && coverURL.Scheme != "http") {
		return false
	}
	host := strings.ToLower(coverURL.Hostname())
	return host == "lain.bgm.tv" || strings.HasSuffix(host, ".bgm.tv")
}

type createAnimeRequest struct {
	BangumiID int    `json:"bangumi_id"`
	FilePath  string `json:"file_path"`
}

func (h *AnimeHandler) Create(c *gin.Context) {
	var request createAnimeRequest
	if err := c.ShouldBindJSON(&request); err != nil || request.BangumiID <= 0 {
		utils.Error(c, utils.CodeInvalidParams, "bangumi_id 必须大于 0")
		return
	}
	request.FilePath = strings.TrimSpace(request.FilePath)
	if err := services.ValidateRelativeVideoPath(request.FilePath); err != nil {
		utils.Error(c, utils.CodeInvalidParams, err.Error())
		return
	}
	// 统一为 / 分隔的规范相对目录后再比较与落库（Windows \ 与 Linux / 混合数据一致）。
	request.FilePath = services.NormalizeRelDir(request.FilePath)

	existing, err := database.GetAnimeByBangumiID(request.BangumiID)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "查询已有番剧失败")
		return
	}
	if existing != nil && services.NormalizeRelDir(existing.FilePath) != request.FilePath {
		utils.Error(c, utils.CodeInvalidParams, animeDirMismatchMessage)
		return
	}
	if existing != nil {
		utils.Success(c, existing)
		return
	}

	anime, err := h.createAnimeFromBangumi(request.BangumiID, request.FilePath)
	if err != nil {
		utils.Error(c, utils.CodeInternal, createAnimeErrorMessage(err))
		return
	}
	// 仅在并发 TOCTOU 竞态时触发：并发请求于两次查询之间插入了相同 bangumi_id
	// 但不同路径的记录，CreateAnime 的唯一索引回退返回既有行；正常流程不可达。
	if services.NormalizeRelDir(anime.FilePath) != request.FilePath {
		utils.Error(c, utils.CodeInvalidParams, animeDirMismatchMessage)
		return
	}
	utils.Success(c, anime)
}

// animeDirMismatchMessage 同一 bangumi_id 已绑定其它目录时的统一文案（Create 与 Confirm 共用）。
const animeDirMismatchMessage = "番剧已存在但目录不同"

var (
	errCreateAnimeSubject = errors.New("获取 Bangumi 数据失败")
	errCreateAnimeInsert  = errors.New("创建番剧失败")
)

// createAnimeFromBangumi 按 Bangumi 条目建档（Create 与 Confirm 共用）。
// 返回值可能是唯一索引回退得到的既有行，调用方不得据此判断是否新建。
func (h *AnimeHandler) createAnimeFromBangumi(bangumiID int, filePath string) (*models.Anime, error) {
	anime, _, err := h.createAnimeFromBangumiReportInserted(bangumiID, filePath)
	return anime, err
}

// createAnimeFromBangumiReportInserted 同 createAnimeFromBangumi，额外返回是否真正插入了新行
// （命中唯一索引回退到既有记录时为 false）。
func (h *AnimeHandler) createAnimeFromBangumiReportInserted(bangumiID int, filePath string) (*models.Anime, bool, error) {
	subject, err := h.bangumi.GetSubject(bangumiID)
	if err != nil {
		log.Printf("[Anime] 获取 Bangumi 条目 %d 失败: %v", bangumiID, err)
		return nil, false, fmt.Errorf("%w: %w", errCreateAnimeSubject, err)
	}
	anime, inserted, err := database.CreateAnimeReportInserted(&models.Anime{
		Title:     subject.Name,
		TitleCn:   subject.NameCn,
		BangumiID: subject.ID,
		Cover:     subject.Cover,
		Summary:   subject.Summary,
		EpCount:   subject.TotalEpisodes,
		FilePath:  filePath,
	})
	if err != nil {
		return nil, false, fmt.Errorf("%w: %v", errCreateAnimeInsert, err)
	}
	return anime, inserted, nil
}

func createAnimeErrorMessage(err error) string {
	if errors.Is(err, errCreateAnimeSubject) {
		return errCreateAnimeSubject.Error()
	}
	return errCreateAnimeInsert.Error()
}

type updateAnimeRequest struct {
	Title    string `json:"title"`
	TitleCn  string `json:"title_cn"`
	Summary  string `json:"summary"`
	EpCount  int    `json:"ep_count"`
	FilePath string `json:"file_path"`
}

func (h *AnimeHandler) Update(c *gin.Context) {
	id, ok := animeID(c)
	if !ok {
		return
	}
	var request updateAnimeRequest
	if err := c.ShouldBindJSON(&request); err != nil {
		utils.Error(c, utils.CodeInvalidParams, "请求参数错误")
		return
	}
	request.Title = strings.TrimSpace(request.Title)
	request.TitleCn = strings.TrimSpace(request.TitleCn)
	request.FilePath = strings.TrimSpace(request.FilePath)
	if request.Title == "" || request.EpCount < 0 {
		utils.Error(c, utils.CodeInvalidParams, "标题不能为空且总集数不能为负数")
		return
	}
	if err := services.ValidateRelativeVideoPath(request.FilePath); err != nil {
		utils.Error(c, utils.CodeInvalidParams, err.Error())
		return
	}

	if err := database.UpdateAnime(&models.Anime{
		ID: id, Title: request.Title, TitleCn: request.TitleCn,
		Summary: request.Summary, EpCount: request.EpCount, FilePath: request.FilePath,
	}); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			utils.Error(c, utils.CodeNotFound, "番剧不存在")
			return
		}
		utils.Error(c, utils.CodeInternal, "更新番剧失败")
		return
	}
	utils.Success(c, nil)
}

func (h *AnimeHandler) Delete(c *gin.Context) {
	id, ok := animeID(c)
	if !ok {
		return
	}
	if err := database.DeleteAnime(id); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			utils.Error(c, utils.CodeNotFound, "番剧不存在")
			return
		}
		utils.Error(c, utils.CodeInternal, "删除番剧失败")
		return
	}
	utils.Success(c, nil)
}

func (h *AnimeHandler) Scan(c *gin.Context) {
	id, ok := animeID(c)
	if !ok {
		return
	}
	anime, err := database.GetAnimeByID(id)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			utils.Error(c, utils.CodeNotFound, "番剧不存在")
			return
		}
		utils.Error(c, utils.CodeInternal, "查询番剧失败")
		return
	}
	if h.scanner.MatchEngine() == matching.EngineV2 {
		h.scanV2(c, anime)
		return
	}
	h.scanLegacy(c, anime)
}

// scanLegacy legacy 单番：沿用 ScannerService.Scan 解析，以现有同文件 ID 和集号为准，
// 经 ReconcileEpisodes(RemoveMissing=false) 原子提交（不再调用带删除的 SyncEpisodes）。
// 未出现的旧行保留；新增同号异名或同名异号整批拒绝；前后两次枚举不一致按冲突要求重试；只清本次确认的文件名。
func (h *AnimeHandler) scanLegacy(c *gin.Context, anime *models.Anime) {
	ctx := c.Request.Context()
	existingEpisodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "读取已有集数失败")
		return
	}
	presentBefore, err := h.scanner.PresentVideoFiles(anime.FilePath)
	if err != nil {
		log.Printf("[Anime] 枚举目录 %q 失败: %v", anime.FilePath, err)
		utils.Error(c, utils.CodeInternal, "扫描番剧目录失败")
		return
	}
	episodes, err := h.scanner.Scan(anime.FilePath)
	if err != nil {
		log.Printf("[Anime] 扫描目录 %q 失败: %v", anime.FilePath, err)
		utils.Error(c, utils.CodeInternal, "扫描番剧目录失败")
		return
	}
	if len(existingEpisodes) > 0 && len(episodes) == 0 {
		utils.Error(c, utils.CodeInternal, fwaScanKeepExistingMessage)
		return
	}
	if len(existingEpisodes) == 0 && len(episodes) == 0 {
		// 初始空库且解析为空：直接空成功，不写库、不清收件箱。
		utils.Success(c, gin.H{"scanned": 0, "episodes": []models.Episode{}})
		return
	}
	presentAfter, err := h.scanner.PresentVideoFiles(anime.FilePath)
	if err != nil {
		log.Printf("[Anime] 枚举目录 %q 失败: %v", anime.FilePath, err)
		utils.Error(c, utils.CodeInternal, "扫描番剧目录失败")
		return
	}
	if !fwaSameNames(presentBefore, presentAfter) {
		utils.Error(c, utils.CodeInternal, fwaScanDirChangedMessage)
		return
	}
	desired, err := fwaLegacyDesired(anime.ID, existingEpisodes, episodes, presentAfter)
	if err != nil {
		log.Printf("[Anime] legacy 扫描番剧 %d 拒绝提交: %v", anime.ID, err)
		utils.Error(c, utils.CodeInternal, err.Error())
		return
	}
	if ctx.Err() != nil {
		utils.Error(c, utils.CodeInternal, fwaScanCanceledMessage)
		return
	}
	if err := database.ReconcileEpisodes(anime.ID, database.EpisodeReconcileInput{
		ExpectedAnime: *anime,
		Expected:      existingEpisodes,
		Desired:       desired,
		PresentFiles:  presentAfter,
		RemoveMissing: false,
	}); err != nil {
		log.Printf("[Anime] 保存番剧 %d 集数失败: %v", anime.ID, err)
		if errors.Is(err, database.ErrEpisodeSnapshotChanged) || errors.Is(err, database.ErrEpisodeIdentityConflict) {
			utils.Error(c, utils.CodeInternal, scanV2ErrorMessage(err))
			return
		}
		utils.Error(c, utils.CodeInternal, "保存集数失败")
		return
	}
	storedEpisodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "读取已保存集数失败")
		return
	}
	h.fwaClearConfirmedInbox(ctx, anime.FilePath, storedEpisodes, storedEpisodeFileNames(desired))
	utils.Success(c, gin.H{"scanned": len(storedEpisodes), "episodes": storedEpisodes})
}

// 单番扫描保护文案。
const (
	fwaScanKeepExistingMessage = "未扫描到有效视频，已保留原有剧集"
	fwaScanDirChangedMessage   = "目录在扫描期间发生变化，请重试（未写入任何变更）"
	fwaScanCanceledMessage     = "请求已取消，未写入任何变更"
)

// fwaSameNames 两次目录枚举（均已排序）是否完全一致。
func fwaSameNames(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// fwaLegacyDesired legacy 单番的 Desired：磁盘上仍在的旧行（含未被解析器选中的）原值整行保留；
// 解析结果中同名同号沿用旧行，同名异号或新增文件与任一旧行（含缺失行）同号均整批拒绝；
// 解析出的文件不在第二次枚举中视为目录变化，按冲突要求重试。未出现的旧行留给 RemoveMissing=false。
func fwaLegacyDesired(animeID int64, existing, parsed []models.Episode, present []string) ([]models.Episode, error) {
	presentSet := make(map[string]bool, len(present))
	for _, name := range present {
		presentSet[name] = true
	}
	byPath := make(map[string]models.Episode, len(existing))
	byNumber := make(map[int]models.Episode, len(existing))
	desired := make([]models.Episode, 0, len(existing)+len(parsed))
	for _, ep := range existing {
		byPath[ep.FilePath] = ep
		byNumber[ep.EpNumber] = ep
		if presentSet[ep.FilePath] {
			desired = append(desired, ep)
		}
	}
	for _, p := range parsed {
		if !presentSet[p.FilePath] {
			return nil, errors.New(fwaScanDirChangedMessage)
		}
		if old, ok := byPath[p.FilePath]; ok {
			if old.EpNumber != p.EpNumber {
				return nil, fmt.Errorf("文件 %s 已保存为第 %d 集，本次解析为第 %d 集，未写入任何变更", p.FilePath, old.EpNumber, p.EpNumber)
			}
			continue
		}
		if old, ok := byNumber[p.EpNumber]; ok {
			return nil, fmt.Errorf("第 %d 集已绑定文件 %s，新文件 %s 无法证明是同一集，未写入任何变更", p.EpNumber, old.FilePath, p.FilePath)
		}
		ep := models.Episode{AnimeID: animeID, EpNumber: p.EpNumber, Title: p.Title, FilePath: p.FilePath, Duration: p.Duration}
		byNumber[p.EpNumber] = ep
		desired = append(desired, ep)
	}
	return desired, nil
}

// scanV2：prepareScanV2（ScanForAnime，WithScanContext）→ 空扫描保护 → ReconcileEpisodes(RemoveMissing=false)
// → 返回重新读取的全量剧集（含保留的缺失行）→ 只清本次确认的文件名。
func (h *AnimeHandler) scanV2(c *gin.Context, anime *models.Anime) {
	ctx := c.Request.Context()
	plan, err := h.prepareScanV2(anime, services.WithScanContext(ctx))
	if err != nil {
		var step *scanV2StepError
		if errors.As(err, &step) {
			utils.Error(c, utils.CodeInternal, step.msg)
			return
		}
		utils.Error(c, utils.CodeInternal, scanV2ErrorMessage(err))
		return
	}
	if len(plan.existing) > 0 && (len(plan.inv.PresentFiles) == 0 || len(plan.inv.Desired) == 0) {
		// 已有剧集却扫不到可收纳文件：不提交、不清收件箱。
		utils.Error(c, utils.CodeInternal, fwaScanKeepExistingMessage)
		return
	}
	if ctx.Err() != nil {
		utils.Error(c, utils.CodeInternal, fwaScanCanceledMessage)
		return
	}
	storedEpisodes, err := h.commitScanV2(plan)
	if err != nil {
		var step *scanV2StepError
		if errors.As(err, &step) {
			utils.Error(c, utils.CodeInternal, step.msg)
			return
		}
		utils.Error(c, utils.CodeInternal, scanV2ErrorMessage(err))
		return
	}
	h.fwaClearConfirmedInbox(ctx, anime.FilePath, storedEpisodes, storedEpisodeFileNames(plan.inv.Desired))
	utils.Success(c, gin.H{"scanned": len(storedEpisodes), "episodes": storedEpisodes})
}

// fwaClearConfirmedInbox 只清实际本次已确认（confirmed 且已在 stored 中）的文件名；
// 请求已取消时跳过（入库已成功，不报告回滚）；清理失败只记日志。
func (h *AnimeHandler) fwaClearConfirmedInbox(ctx context.Context, dir string, stored []models.Episode, confirmed []string) {
	storedSet := make(map[string]bool, len(stored))
	for _, ep := range stored {
		storedSet[ep.FilePath] = true
	}
	seen := make(map[string]bool, len(confirmed))
	names := make([]string, 0, len(confirmed))
	for _, name := range confirmed {
		if !storedSet[name] || seen[name] {
			continue
		}
		seen[name] = true
		names = append(names, name)
	}
	if len(names) == 0 {
		return
	}
	if ctx != nil && ctx.Err() != nil {
		log.Printf("[Anime] 请求已取消，跳过清除目录 %q 未识别文件", dir)
		return
	}
	if err := database.DeleteUnidentifiedFiles(dir, names); err != nil {
		log.Printf("[Anime] 精确清除目录 %q 未识别失败: %v", dir, err)
	}
}

// scanV2StepError 读库步骤失败（非匹配/对账错误），msg 为 Scan 路径原有的用户文案。
type scanV2StepError struct {
	msg string
	err error
}

func (e *scanV2StepError) Error() string { return e.msg + ": " + e.err.Error() }
func (e *scanV2StepError) Unwrap() error { return e.err }

// scanV2Plan 单番 v2 扫描的待提交结果：prepareScanV2 只读，commitScanV2 才写库。
type scanV2Plan struct {
	animeID       int64
	expectedAnime models.Anime
	existing      []models.Episode
	inv           services.EpisodeInventory
}

// prepareScanV2 读取快照并生成 Inventory，不写数据库。
func (h *AnimeHandler) prepareScanV2(anime *models.Anime, opts ...services.ScanOption) (scanV2Plan, error) {
	existing, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		return scanV2Plan{}, &scanV2StepError{msg: "读取已有集数失败", err: err}
	}
	dirPeers, err := database.ListAnimesByFilePath(anime.FilePath)
	if err != nil {
		return scanV2Plan{}, &scanV2StepError{msg: "读取同目录番剧失败", err: err}
	}
	peers := make([]models.Anime, 0, len(dirPeers))
	for _, peer := range dirPeers {
		if peer.ID != anime.ID {
			peers = append(peers, peer)
		}
	}

	expectedAnime := *anime
	inv, err := h.scanner.ScanForAnime(*anime, existing, peers, opts...)
	if err != nil {
		log.Printf("[Anime] v2 扫描目录 %q 失败: %v", anime.FilePath, err)
		return scanV2Plan{}, err
	}
	return scanV2Plan{animeID: anime.ID, expectedAnime: expectedAnime, existing: existing, inv: inv}, nil
}

// commitScanV2 以快照 CAS 在单个事务内提交 Inventory（RemoveMissing=false：缺失旧行只走显式清理），
// 并返回提交后重新读取的全量剧集；提交后读取失败返回 scanV2StepError（此时数据已提交）。
func (h *AnimeHandler) commitScanV2(plan scanV2Plan) ([]models.Episode, error) {
	if err := database.ReconcileEpisodes(plan.animeID, fwaReconcileInput(plan)); err != nil {
		log.Printf("[Anime] v2 保存番剧 %d 集数失败: %v", plan.animeID, err)
		return nil, err
	}

	storedEpisodes, err := database.ListEpisodesByAnimeID(plan.animeID)
	if err != nil {
		return nil, &scanV2StepError{msg: "读取已保存集数失败", err: err}
	}
	return storedEpisodes, nil
}

func storedEpisodeFileNames(episodes []models.Episode) []string {
	names := make([]string, 0, len(episodes))
	for _, ep := range episodes {
		if strings.TrimSpace(ep.FilePath) == "" {
			continue
		}
		names = append(names, ep.FilePath)
	}
	return names
}

// 收件箱确认失败 reason（与前端 ConfirmErrorData.reason 一致）。
const (
	confirmReasonReviewRequired    = "review_required"
	confirmReasonUpstream          = "upstream"
	confirmReasonConflict          = "conflict"
	confirmReasonDirMismatch       = "dir_mismatch"
	confirmReasonNoMatch           = "no_match"
	confirmReasonInvalid           = "invalid"
	confirmReasonUnsupportedEngine = "unsupported_engine"
)

type confirmInboxRequest struct {
	BangumiID     int      `json:"bangumi_id"`
	FilePath      string   `json:"file_path"`
	FileNames     []string `json:"file_names"`
	EpisodeOffset int      `json:"episode_offset"`
}

type confirmErrorData struct {
	Reason    string   `json:"reason"`
	Message   string   `json:"message"`
	FileNames []string `json:"file_names,omitempty"`
}

func confirmFail(c *gin.Context, code int, reason, message string, fileNames []string) {
	utils.ErrorWithData(c, code, message, confirmErrorData{Reason: reason, Message: message, FileNames: fileNames})
}

func validateConfirmFileName(name string) bool {
	if strings.TrimSpace(name) == "" {
		return false
	}
	return !strings.ContainsAny(name, "/\\\x00")
}

func (h *AnimeHandler) confirmLock(bangumiID int) *sync.Mutex {
	v, _ := h.confirmLocks.LoadOrStore(bangumiID, &sync.Mutex{})
	return v.(*sync.Mutex)
}

// Confirm POST /api/library/inbox/confirm：收件箱点击确认的原子操作。
// 按 bangumi_id 加进程内互斥 → 查/建番剧 → planInbox（限定导入，只读计划与预检）
// → commitScanV2 原子提交 → 只清本次确认的文件名；失败时回滚本请求新建的番剧，created=false 不删任何数据。
func (h *AnimeHandler) Confirm(c *gin.Context) {
	var request confirmInboxRequest
	if err := c.ShouldBindJSON(&request); err != nil {
		confirmFail(c, utils.CodeInvalidParams, confirmReasonInvalid, "请求参数错误", nil)
		return
	}
	if request.BangumiID <= 0 {
		confirmFail(c, utils.CodeInvalidParams, confirmReasonInvalid, "bangumi_id 必须大于 0", nil)
		return
	}
	request.FilePath = strings.TrimSpace(request.FilePath)
	if err := services.ValidateRelativeVideoPath(request.FilePath); err != nil {
		confirmFail(c, utils.CodeInvalidParams, confirmReasonInvalid, err.Error(), nil)
		return
	}
	if len(request.FileNames) == 0 {
		confirmFail(c, utils.CodeInvalidParams, confirmReasonInvalid, "file_names 不能为空", nil)
		return
	}
	for _, name := range request.FileNames {
		if !validateConfirmFileName(name) {
			confirmFail(c, utils.CodeInvalidParams, confirmReasonInvalid, fmt.Sprintf("文件名不合法: %q", name), nil)
			return
		}
	}
	if request.EpisodeOffset < 0 {
		confirmFail(c, utils.CodeInvalidParams, confirmReasonInvalid, "episode_offset 不能为负数", nil)
		return
	}
	// 建档之前判断引擎：legacy / 无 MatchingRuntime 不落库。
	if h.scanner.MatchEngine() != matching.EngineV2 {
		confirmFail(c, utils.CodeInternal, confirmReasonUnsupportedEngine, "当前匹配引擎不支持收件箱确认，请使用扫描", nil)
		return
	}

	result, fail := h.commitInboxFiles(inboxCommitRequest{
		Context:       c.Request.Context(),
		BangumiID:     request.BangumiID,
		Dir:           services.NormalizeRelDir(request.FilePath),
		FileNames:     request.FileNames,
		EpisodeOffset: request.EpisodeOffset,
	})
	if fail != nil {
		confirmFail(c, fail.code, fail.reason, fail.message, fail.fileNames)
		return
	}
	utils.Success(c, gin.H{
		"anime":    result.anime,
		"created":  result.created,
		"scanned":  len(result.episodes),
		"episodes": result.episodes,
	})
}

// inboxCommitRequest commitInboxFiles 的入参：Dir 须已经 services.NormalizeRelDir 归一。
type inboxCommitRequest struct {
	// Context 本次请求的上下文（Confirm/AssistMatch 显式传 c.Request.Context()）；nil 视同 context.Background()。
	Context       context.Context
	BangumiID     int
	Dir           string
	FileNames     []string
	EpisodeOffset int
	// TrustedTarget 为 true 时 prepareScanV2 追加 services.WithTrustedTarget()（目标条目已由外部确定）。
	TrustedTarget bool
	// TrustedBindings 非空时（配合 TrustedTarget）追加 services.WithTrustedBindings：
	// 提交沿用同一次请求预览得出的章节绑定，归属与快照校验照常进行。
	TrustedBindings []matching.EpisodeBinding
}

// planInbox 收件箱确认/辅助匹配共用的只读计划（契约 4.1，供 FA4/FA5 调用）：
// anime 必传，ID=0 仅预览；核对全批覆盖、偏移、重复号/章节、既有占号、归属及快照，不写数据库。
// 顺序：请求文件与在盘集合求差（缺文件优先 no_match）→ 限定导入 ScanForAnime（ID=0 单独构建临时清单，
// 已建目标走 prepareScanV2）→ 全批覆盖 → 已建目标 ValidateEpisodePlan 事务预检 → 计划结束前检查取消。
func (h *AnimeHandler) planInbox(req inboxCommitRequest, anime *models.Anime) (scanV2Plan, *inboxCommitError) {
	ctx := fwaInboxContext(req)
	if anime == nil || anime.BangumiID <= 0 {
		return scanV2Plan{}, &inboxCommitError{code: utils.CodeInternal, reason: confirmReasonUpstream, message: "目标番剧无效，未写入任何变更"}
	}
	if len(req.FileNames) == 0 {
		// 空目标集合绝不能落到 WithOnlyFiles(nil) 的“不限定”。
		return scanV2Plan{}, &inboxCommitError{code: utils.CodeInvalidParams, reason: confirmReasonInvalid, message: "没有待匹配的文件"}
	}
	if ctx.Err() != nil {
		return scanV2Plan{}, fwaInboxCanceled()
	}

	// 限定模式在匹配前先算请求文件与在盘集合的差集：缺文件优先按 no_match 退出，避免新番空清单被误分为 review。
	present, err := h.scanner.PresentVideoFiles(anime.FilePath)
	if err != nil {
		log.Printf("[Anime] 收件箱计划枚举目录 %q 失败: %v", anime.FilePath, err)
		return scanV2Plan{}, fwaInboxPlanError(err)
	}
	if missing := fwaUncoveredNames(req.FileNames, present); len(missing) > 0 {
		return scanV2Plan{}, fwaInboxNoMatch(missing)
	}

	opts := fwaInboxScanOptions(req)
	var plan scanV2Plan
	if anime.ID == 0 {
		// 新目标仅内存预览：不以 ID=0 读剧集、不进入事务；existing 为空，查同目录 peers。
		peers, err := database.ListAnimesByFilePath(anime.FilePath)
		if err != nil {
			log.Printf("[Anime] 收件箱计划读取同目录番剧 %q 失败: %v", anime.FilePath, err)
			return scanV2Plan{}, &inboxCommitError{code: utils.CodeInternal, reason: confirmReasonUpstream, message: "读取同目录番剧失败"}
		}
		inv, err := h.scanner.ScanForAnime(*anime, []models.Episode{}, peers, opts...)
		if err != nil {
			log.Printf("[Anime] 收件箱计划扫描目录 %q 失败: %v", anime.FilePath, err)
			return scanV2Plan{}, fwaInboxPlanError(err)
		}
		plan = scanV2Plan{animeID: 0, expectedAnime: *anime, existing: []models.Episode{}, inv: inv}
	} else {
		plan, err = h.prepareScanV2(anime, opts...)
		if err != nil {
			return scanV2Plan{}, fwaInboxPlanError(err)
		}
	}

	// 全批覆盖：file_names 必须全部进入最终 Desired，否则只回缺失名。
	stored := make([]string, 0, len(plan.inv.Desired))
	for _, ep := range plan.inv.Desired {
		stored = append(stored, ep.FilePath)
	}
	if missing := fwaUncoveredNames(req.FileNames, stored); len(missing) > 0 {
		return scanV2Plan{}, fwaInboxNoMatch(missing)
	}

	if plan.animeID > 0 {
		// 与提交共用同一校验段的事务预检（快照、既有占号、跨番认领），不写入。
		if err := database.ValidateEpisodePlan(plan.animeID, fwaReconcileInput(plan)); err != nil {
			log.Printf("[Anime] 收件箱计划预检番剧 %d 失败: %v", plan.animeID, err)
			return scanV2Plan{}, fwaInboxPlanError(err)
		}
	}
	if ctx.Err() != nil {
		return scanV2Plan{}, fwaInboxCanceled()
	}
	return plan, nil
}

// fwaInboxContext 请求上下文；nil 视同 context.Background()。
func fwaInboxContext(req inboxCommitRequest) context.Context {
	if req.Context == nil {
		return context.Background()
	}
	return req.Context
}

// fwaInboxScanOptions 收件箱确认/辅助匹配预览与提交共用的范围选项构建器。
func fwaInboxScanOptions(req inboxCommitRequest) []services.ScanOption {
	opts := []services.ScanOption{
		services.WithScanContext(fwaInboxContext(req)),
		services.WithScopedImport(),
		services.WithOnlyFiles(req.FileNames),
		services.WithEpisodeOffset(req.EpisodeOffset),
	}
	if req.TrustedTarget {
		opts = append(opts, services.WithTrustedTarget())
		if len(req.TrustedBindings) > 0 {
			opts = append(opts, services.WithTrustedBindings(req.TrustedBindings))
		}
	}
	return opts
}

// fwaReconcileInput 计划对应的认领输入（预检与提交同一份；常规路径 RemoveMissing=false）。
func fwaReconcileInput(plan scanV2Plan) database.EpisodeReconcileInput {
	return database.EpisodeReconcileInput{
		ExpectedAnime: plan.expectedAnime,
		Expected:      plan.existing,
		Desired:       plan.inv.Desired,
		PresentFiles:  plan.inv.PresentFiles,
		Renames:       plan.inv.Renames,
		RemoveMissing: false,
	}
}

// fwaUncoveredNames 按请求顺序去重返回不在 have 中的文件名。
func fwaUncoveredNames(want, have []string) []string {
	haveSet := make(map[string]bool, len(have))
	for _, name := range have {
		haveSet[name] = true
	}
	var missing []string
	seen := map[string]bool{}
	for _, name := range want {
		if haveSet[name] || seen[name] {
			continue
		}
		seen[name] = true
		missing = append(missing, name)
	}
	return missing
}

// fwaInboxNoMatch 集合缺失只回缺失名。
func fwaInboxNoMatch(missing []string) *inboxCommitError {
	return &inboxCommitError{
		code: utils.CodeInternal, reason: confirmReasonNoMatch,
		message: "这些文件未能归入该条目：" + strings.Join(missing, "、"), fileNames: missing,
	}
}

// fwaInboxCanceled 请求取消：9999 upstream，未写入。
func fwaInboxCanceled() *inboxCommitError {
	return &inboxCommitError{code: utils.CodeInternal, reason: confirmReasonUpstream, message: fwaScanCanceledMessage}
}

// fwaInboxPlanError 收件箱计划/提交错误映射：在 confirmScanErrorReason 基础上，跨番认领等身份冲突与 CAS 失败同为 conflict。
func fwaInboxPlanError(err error) *inboxCommitError {
	reason := confirmScanErrorReason(err)
	if errors.Is(err, database.ErrEpisodeIdentityConflict) {
		reason = confirmReasonConflict
	}
	return &inboxCommitError{code: utils.CodeInternal, reason: reason, message: scanV2ErrorMessage(err)}
}

// inboxCommitResult commitInboxFiles 成功提交后的结果。
type inboxCommitResult struct {
	anime    *models.Anime
	created  bool
	episodes []models.Episode
}

// inboxCommitError commitInboxFiles 的失败描述：code/reason/message/fileNames 与 confirmFail 参数一一对应；
// 进入此结构前已按需回滚本请求新建的番剧。
type inboxCommitError struct {
	code      int
	reason    string
	message   string
	fileNames []string
}

// commitInboxFiles 收件箱确认与辅助匹配共用的原子提交（Confirm 与 AssistMatch 共用）：
// 按 bangumi_id 加进程内互斥 → 重查目标（目录以 NormalizeRelDir 比较）→ CreateAnimeReportInserted →
// planInbox（读取快照、限定导入计划与预检，只读）→ commitScanV2 原子提交 → 只清本次确认的文件名。
// 失败时回滚本请求新建且仍为空的番剧，created=false 不删任何数据；提交后读取失败不回滚、不声称零写入。
func (h *AnimeHandler) commitInboxFiles(req inboxCommitRequest) (inboxCommitResult, *inboxCommitError) {
	ctx := fwaInboxContext(req)
	lock := h.confirmLock(req.BangumiID)
	lock.Lock()
	defer lock.Unlock()

	if ctx.Err() != nil {
		return inboxCommitResult{}, fwaInboxCanceled()
	}
	existing, err := database.GetAnimeByBangumiID(req.BangumiID)
	if err != nil {
		log.Printf("[Anime] 收件箱确认查询番剧 %d 失败: %v", req.BangumiID, err)
		return inboxCommitResult{}, &inboxCommitError{code: utils.CodeInternal, reason: confirmReasonUpstream, message: "查询已有番剧失败"}
	}
	var anime *models.Anime
	created := false
	if existing != nil {
		if services.NormalizeRelDir(existing.FilePath) != req.Dir {
			return inboxCommitResult{}, &inboxCommitError{code: utils.CodeInternal, reason: confirmReasonDirMismatch, message: animeDirMismatchMessage}
		}
		anime = existing
	} else {
		if ctx.Err() != nil {
			return inboxCommitResult{}, fwaInboxCanceled()
		}
		var inserted bool
		anime, inserted, err = h.createAnimeFromBangumiReportInserted(req.BangumiID, req.Dir)
		if err != nil {
			if req.TrustedTarget && errors.Is(err, services.ErrBangumiNotFound) {
				// 仅辅助匹配：目标详情 404 与预览同口径 review_required，且不落空番。
				return inboxCommitResult{}, &inboxCommitError{
					code: utils.CodeInternal, reason: confirmReasonReviewRequired,
					message: scanV2ErrorMessage(fmt.Errorf("%w: 目标条目不存在或不可访问", services.ErrMatchReviewRequired)),
				}
			}
			return inboxCommitResult{}, &inboxCommitError{code: utils.CodeInternal, reason: confirmReasonUpstream, message: createAnimeErrorMessage(err)}
		}
		// 唯一索引回退返回了其它目录的既有行（并发入库竞态）：不是本请求所建，不得回滚。
		if services.NormalizeRelDir(anime.FilePath) != req.Dir {
			return inboxCommitResult{}, &inboxCommitError{code: utils.CodeInternal, reason: confirmReasonDirMismatch, message: animeDirMismatchMessage}
		}
		// created 只取决于本次是否真正 INSERT：回退返回的同目录既有行属于其它流程，失败时不得回滚删除。
		created = inserted
	}

	// 先只读生成整批计划并预检，再原子提交；计划失败时对剧集零写入。
	plan, fail := h.planInbox(req, anime)
	if fail != nil {
		h.rollbackConfirmedAnime(anime.ID, created)
		return inboxCommitResult{}, fail
	}
	if ctx.Err() != nil {
		h.rollbackConfirmedAnime(anime.ID, created)
		return inboxCommitResult{}, fwaInboxCanceled()
	}

	episodes, err := h.commitScanV2(plan)
	if err != nil {
		var step *scanV2StepError
		if errors.As(err, &step) {
			// 事务已提交：不得回滚或声称零写入，提示刷新核验。
			log.Printf("[Anime] 收件箱确认番剧 %d 已提交但读取失败: %v", anime.ID, err)
			return inboxCommitResult{}, &inboxCommitError{code: utils.CodeInternal, reason: confirmReasonUpstream, message: "已提交入库但读取结果失败，请刷新后核验"}
		}
		// 只清理仍为空的新建番剧；已有剧集（含其它流程并发写入）一律保留。
		h.rollbackConfirmedAnime(anime.ID, created)
		return inboxCommitResult{}, fwaInboxPlanError(err)
	}

	h.fwaClearConfirmedInbox(ctx, req.Dir, episodes, req.FileNames)
	return inboxCommitResult{anime: anime, created: created, episodes: episodes}, nil
}

// confirmScanErrorReason 将单番/收件箱扫描与提交错误映射为 ConfirmErrorData.reason。
func confirmScanErrorReason(err error) string {
	switch {
	case errors.Is(err, services.ErrMatchReviewRequired):
		return confirmReasonReviewRequired
	case errors.Is(err, services.ErrMatchUpstream):
		return confirmReasonUpstream
	case errors.Is(err, database.ErrEpisodeSnapshotChanged):
		return confirmReasonConflict
	default:
		return confirmReasonUpstream
	}
}

// rollbackConfirmedAnime 回滚本请求新建的番剧：created=false 不删任何数据。
// 仅当番剧在数据库中仍没有任何剧集时，以单条语句原子删除；只要已有剧集
// （无论是否本请求写入，含其它流程并发写入的同名剧集）就保留并记录日志。
// ReconcileEpisodes 为单事务，失败时本请求对剧集零写入，故无需也不得按文件名推断写入归属。
func (h *AnimeHandler) rollbackConfirmedAnime(animeID int64, created bool) {
	if !created {
		return
	}
	deleted, err := database.DeleteAnimeIfNoEpisodes(animeID)
	if err != nil {
		log.Printf("[Anime] 收件箱确认回滚删除番剧 %d 失败: %v", animeID, err)
		return
	}
	if !deleted {
		log.Printf("[Anime] 收件箱确认回滚：番剧 %d 已含剧集或已不存在，保留", animeID)
	}
}

func scanV2ErrorMessage(err error) string {
	switch {
	case errors.Is(err, services.ErrMatchReviewRequired):
		msg := strings.TrimSpace(err.Error())
		if msg == "" || msg == services.ErrMatchReviewRequired.Error() {
			return "匹配需要人工确认，未写入任何变更"
		}
		return msg + "（未写入任何变更）"
	case errors.Is(err, services.ErrMatchUpstream):
		return "匹配上游不可用，未写入任何变更"
	case errors.Is(err, database.ErrEpisodeSnapshotChanged):
		return "番剧或剧集快照已变更，请重试（未写入任何变更）"
	case errors.Is(err, database.ErrEpisodeIdentityConflict):
		return "剧集文件身份冲突，未写入任何变更"
	default:
		return "扫描番剧目录失败"
	}
}

func (h *AnimeHandler) Episodes(c *gin.Context) {
	id, ok := animeID(c)
	if !ok {
		return
	}
	if _, err := database.GetAnimeByID(id); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			utils.Error(c, utils.CodeNotFound, "番剧不存在")
			return
		}
		utils.Error(c, utils.CodeInternal, "查询番剧失败")
		return
	}
	episodes, err := database.ListEpisodesByAnimeID(id)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "查询集数列表失败")
		return
	}
	utils.Success(c, episodes)
}

func animeID(c *gin.Context) (int64, bool) {
	id, err := strconv.ParseInt(c.Param("id"), 10, 64)
	if err != nil || id <= 0 {
		utils.Error(c, utils.CodeInvalidParams, "无效的番剧 ID")
		return 0, false
	}
	return id, true
}
