package services

import (
	"context"
	"errors"
	"log"
	"sync"
	"time"

	"fan-web/database"
	"fan-web/models"
)

const defaultDrainInterval = 350 * time.Millisecond

const (
	// syncTaskPageSize 每页任务数（第 5.4 节：取 500 一页）。
	syncTaskPageSize = 500
	// syncPatchChunk 每个 PATCH 最多携带的章节数。
	syncPatchChunk = 20
	// syncRetryBase / syncRetryMax 失败退避：30s、60s、120s、240s，最长 300s。
	syncRetryBase = 30 * time.Second
	syncRetryMax  = 300 * time.Second
)

// ErrBindingChanged 同步过程中用户的 Bangumi 绑定已变化（换绑/解绑），旧批次停止；
// 入站返回 9999 并提示重新读取绑定（契约 4.4）。
var ErrBindingChanged = errors.New("Bangumi 绑定已变更，请重新读取绑定状态")

// errSyncTasksStale 多请求上游函数的请求间复核发现绑定、队列行或映射已全部失效，中止旧身份后续请求。
var errSyncTasksStale = errors.New("同步任务已失效，停止后续上游请求")

type BangumiSync struct {
	bangumi  *BangumiService
	interval time.Duration
	drainMu  sync.Mutex

	// wake 容量 1：合并唤醒信号，Wake 永不阻塞。
	wake chan struct{}
	// now 退避计时钟，测试可替换。
	now func() time.Time
	// sleep 节流等待，测试可替换；nil 时使用真实计时器。返回 false 表示 ctx 已取消。
	sleep func(ctx context.Context, d time.Duration) bool

	// retryMu 保护以下进程内退避状态（不持久化，重启后立即消费持久任务）。
	retryMu    sync.Mutex
	userRetry  map[int64]*fwgRetry
	groupRetry map[fwgGroupKey]*fwgRetry
	// globalRetry 高水位/分页查询或单轮 panic 后的定时重试；零值表示无。
	globalRetry *fwgRetry
}

// fwgGroupKey 同一用户同一番剧（anime_id + BangumiID）的任务分组。
type fwgGroupKey struct {
	userID    int64
	animeID   int64
	bangumiID int
}

// fwgRetry 失败退避记录。token 与 maxTaskID 用于判定“换绑清退避”：
// 当前绑定不再是 token，或该分组/用户剩余任务 ID 全部大于 maxTaskID（原失败行已被
// 重建或确认）时视为退避已清。
type fwgRetry struct {
	failures  int
	next      time.Time
	token     string
	maxTaskID int64
}

func NewBangumiSync(bangumi *BangumiService) *BangumiSync {
	return &BangumiSync{
		bangumi:    bangumi,
		interval:   defaultDrainInterval,
		wake:       make(chan struct{}, 1),
		now:        time.Now,
		userRetry:  make(map[int64]*fwgRetry),
		groupRetry: make(map[fwgGroupKey]*fwgRetry),
	}
}

type SyncResult struct {
	Animes         int `json:"animes"`
	EpisodesMarked int `json:"episodes_marked"`
}

func bangumiEpisodeNumber(ep BangumiEpisode) int {
	if ep.Ep == 0 {
		return int(ep.Sort)
	}
	return int(ep.Ep)
}

func matchBangumiEpisode(local models.Episode, episodes []BangumiEpisode) (BangumiEpisode, bool) {
	for _, item := range episodes {
		if local.EpNumber == bangumiEpisodeNumber(item) {
			return item, true
		}
	}
	return BangumiEpisode{}, false
}

func matchLocalEpisode(episodes []models.Episode, bgm BangumiEpisode) (models.Episode, bool) {
	target := bangumiEpisodeNumber(bgm)
	for _, item := range episodes {
		if item.EpNumber == target {
			return item, true
		}
	}
	return models.Episode{}, false
}

// Run 后台唯一消费协程：启动立即扫一轮，Wake/到期重试触发后续轮次，ctx 取消后退出（契约 4.4）。
// 由调用方在监听成功后启动唯一 goroutine；构造函数不自动起常驻协程。
func (s *BangumiSync) Run(ctx context.Context) {
	if s == nil {
		return
	}
	for {
		s.drainRound(ctx)
		if ctx.Err() != nil {
			return
		}
		var timer *time.Timer
		var timerC <-chan time.Time
		if delay, ok := s.nextRetryDelay(); ok {
			timer = time.NewTimer(delay)
			timerC = timer.C
		}
		select {
		case <-ctx.Done():
		case <-s.wakeChan():
		case <-timerC:
		}
		if timer != nil {
			timer.Stop()
		}
		if ctx.Err() != nil {
			return
		}
	}
}

// Wake 合并唤醒信号（容量 1，不阻塞）（契约 4.4）。
func (s *BangumiSync) Wake() {
	if s == nil || s.wake == nil {
		return
	}
	select {
	case s.wake <- struct{}{}:
	default:
	}
}

func (s *BangumiSync) wakeChan() <-chan struct{} {
	if s.wake == nil {
		return nil
	}
	return s.wake
}

// EnqueueWatched 同步兼容入口：有绑定时入队并同步跑一轮 Drain。
func (s *BangumiSync) EnqueueWatched(userID, episodeID int64) {
	if s == nil {
		return
	}
	token, ok, err := database.GetBangumiToken(userID)
	if err != nil {
		log.Printf("[BangumiSync] 读取令牌失败: %v", err)
		return
	}
	if !ok || token == "" {
		return
	}
	if err := database.EnqueueBangumiOutbox(userID, episodeID); err != nil {
		log.Printf("[BangumiSync] 入队失败: %v", err)
		return
	}
	s.Drain()
}

// Drain 同步跑一轮出站同步（无 Run 时也可独立调用）。
// Run、Wake 与到期重试共用 drainMu：同一时刻只有一轮在跑，并发调用阻塞等待而非丢弃，
// 上一轮期间新入队的行由下一轮重新冻结高水位后取到——行不丢。
func (s *BangumiSync) Drain() {
	if s == nil {
		return
	}
	s.drainRound(context.Background())
}

// drainRound 持 drainMu 跑一轮：冻结 max(id)，游标从 0 按 ID 前进，每页 500。
// 无论成功失败游标都推进到本页最后 ID，失败任务留库，后页不会饿死。
// 单轮 panic 记脱敏日志、解锁（defer）并安排重试。
func (s *BangumiSync) drainRound(ctx context.Context) {
	s.drainMu.Lock()
	defer s.drainMu.Unlock()
	roundStart := s.clock()
	defer func() {
		if recovered := recover(); recovered != nil {
			// 只记录类型，不输出值，避免 panic 内容夹带 PAT。
			log.Printf("[BangumiSync] 同步轮次异常（%T），已安排重试", recovered)
			s.scheduleGlobalRetry()
			return
		}
		s.pruneRetries(roundStart)
	}()

	high, err := database.SyncHighWater()
	if err != nil {
		log.Printf("[BangumiSync] 读取同步队列高水位失败: %v", err)
		s.scheduleGlobalRetry()
		return
	}
	s.clearGlobalRetry()
	if high <= 0 {
		return
	}

	round := &fwgRound{
		ctx:    ctx,
		start:  roundStart,
		users:  make(map[int64]*fwgUserState),
		groups: make(map[fwgGroupKey]bool),
		failed: make(map[fwgGroupKey]bool),
	}
	defer func() {
		// 本轮发现仍有效但映射已变的任务：唤醒下一轮按新映射重新读取（容量 1 合并，Run 立即进入下一轮）。
		if round.resync {
			s.Wake()
		}
	}()
	var cursor int64
	for {
		if ctx.Err() != nil {
			return
		}
		tasks, err := database.ListSyncTasks(cursor, high, syncTaskPageSize)
		if err != nil {
			log.Printf("[BangumiSync] 读取同步任务失败: %v", err)
			s.scheduleGlobalRetry()
			return
		}
		if len(tasks) == 0 {
			return
		}
		cursor = tasks[len(tasks)-1].ID
		s.drainPage(round, tasks)
		if len(tasks) < syncTaskPageSize {
			return
		}
	}
}

// fwgRound 单轮内的缓存：每用户每轮一次 GetMe，分组退避判定每轮只做一次。
type fwgRound struct {
	ctx      context.Context
	start    time.Time
	requests int
	users    map[int64]*fwgUserState
	groups   map[fwgGroupKey]bool // true = 本轮跳过该组
	// failed 本轮已记录失败的分组：同组后续分页成功不得清除前页失败的退避。
	failed map[fwgGroupKey]bool
	// resync 本轮发现队列行仍在、绑定未变但映射已变的任务，轮末唤醒下一轮重新读取。
	resync bool
}

type fwgUserState struct {
	token   string
	stopped bool // 本轮停止该用户后续批次
}

type fwgGroup struct {
	key   fwgGroupKey
	tasks []database.SyncTask
}

type fwgUserBatch struct {
	userID int64
	groups []*fwgGroup
}

// fwgGroupPage 每页按用户再按 anime_id/BangumiID 分组，均保持首遇次序。
func fwgGroupPage(tasks []database.SyncTask) []*fwgUserBatch {
	users := make([]*fwgUserBatch, 0)
	userIndex := make(map[int64]*fwgUserBatch)
	groupIndex := make(map[fwgGroupKey]*fwgGroup)
	for _, task := range tasks {
		batch, ok := userIndex[task.UserID]
		if !ok {
			batch = &fwgUserBatch{userID: task.UserID}
			userIndex[task.UserID] = batch
			users = append(users, batch)
		}
		key := fwgGroupKey{userID: task.UserID, animeID: task.AnimeID, bangumiID: task.BangumiID}
		group, ok := groupIndex[key]
		if !ok {
			group = &fwgGroup{key: key}
			groupIndex[key] = group
			batch.groups = append(batch.groups, group)
		}
		group.tasks = append(group.tasks, task)
	}
	return users
}

func (s *BangumiSync) drainPage(round *fwgRound, tasks []database.SyncTask) {
	for _, batch := range fwgGroupPage(tasks) {
		if round.ctx.Err() != nil {
			return
		}
		state := s.prepareUser(round, batch)
		if state == nil || state.stopped {
			continue
		}
		for _, group := range batch.groups {
			if round.ctx.Err() != nil || state.stopped {
				break
			}
			s.drainGroup(round, state, group)
		}
		if !state.stopped && round.ctx.Err() == nil {
			// 用户本页无用户级失败（401/429/其他）：清除用户退避。
			s.clearUserRetry(batch.userID)
		}
	}
}

// prepareUser 读取绑定、判定用户退避并按需 GetMe。返回 nil 或 stopped 表示本轮跳过该用户。
func (s *BangumiSync) prepareUser(round *fwgRound, batch *fwgUserBatch) *fwgUserState {
	userID := batch.userID
	if state, ok := round.users[userID]; ok {
		return state
	}
	state := &fwgUserState{}
	round.users[userID] = state

	token, linked, err := database.GetBangumiToken(userID)
	if err != nil {
		// 查询失败同样定时重试：保留任务，安排全局重试。
		log.Printf("[BangumiSync] 读取令牌失败 user=%d: %v", userID, err)
		s.scheduleGlobalRetry()
		state.stopped = true
		return state
	}
	if !linked || token == "" {
		// 无绑定只清该用户无主行；已绑定（并发换绑）时条件不命中，不触碰新绑定。
		if _, err := database.UnbindIfCurrent(userID, ""); err != nil {
			log.Printf("[BangumiSync] 清除无绑定同步任务失败 user=%d: %v", userID, err)
		}
		state.stopped = true
		return state
	}
	state.token = token
	if s.userInBackoff(userID, token, fwgMinTaskID(batch)) {
		state.stopped = true
		return state
	}
	if !s.beforeRequest(round) {
		state.stopped = true
		return state
	}
	// 节流等待后、紧邻请求前复核绑定：等待期间解绑/换绑则不再用旧 PAT 发请求。
	current, linked, err := database.GetBangumiToken(userID)
	if err != nil {
		log.Printf("[BangumiSync] 复核令牌失败 user=%d: %v", userID, err)
		s.scheduleGlobalRetry()
		state.stopped = true
		return state
	}
	if !linked || current != token {
		state.stopped = true
		return state
	}
	if err := s.bangumi.GetMe(token); err != nil {
		s.handleUserError(round, state, userID, err, fwgMaxTaskID(batch))
		return state
	}
	return state
}

// handleUserError 处理用户级错误：401 仅在同一绑定命中时解除并清队列，失配一律停止旧用户后续批次；
// 429 暂停该用户本轮并退避；其余错误保留任务并退避。
func (s *BangumiSync) handleUserError(round *fwgRound, state *fwgUserState, userID int64, err error, maxTaskID int64) {
	state.stopped = true
	switch {
	case errors.Is(err, ErrBangumiUnauthorized):
		cleared, unbindErr := database.UnbindIfCurrent(userID, state.token)
		if unbindErr != nil {
			log.Printf("[BangumiSync] 条件解绑失败 user=%d: %v", userID, unbindErr)
			s.recordUserFailure(userID, state.token, maxTaskID)
			return
		}
		if !cleared {
			log.Printf("[BangumiSync] 旧绑定 401 但绑定已变更，停止旧批次 user=%d", userID)
		}
		s.clearUserRetry(userID)
	case errors.Is(err, ErrBangumiRateLimited):
		log.Printf("[BangumiSync] 出站 429，暂停 user=%d 本轮", userID)
		s.recordUserFailure(userID, state.token, maxTaskID)
	default:
		log.Printf("[BangumiSync] 出站同步失败 user=%d: %v", userID, err)
		s.recordUserFailure(userID, state.token, maxTaskID)
	}
}

// drainGroup 同组每页一次 ListSubjectEpisodes、一次 EnsureCollection（无映射不调），
// 去重章节 ID 后每 PATCH 最多 20 个，成功只 ACK 对应行，后续错误保留未成功块。
func (s *BangumiSync) drainGroup(round *fwgRound, state *fwgUserState, group *fwgGroup) {
	key := group.key
	token := state.token
	if skip, ok := round.groups[key]; ok {
		if skip {
			return
		}
	} else {
		skip := s.groupInBackoff(key, token, group.tasks[0].ID)
		round.groups[key] = skip
		if skip {
			return
		}
	}
	groupMax := group.tasks[len(group.tasks)-1].ID

	if key.bangumiID <= 0 {
		// 番剧无 Bangumi 映射：按旧规则条件删除（映射仍为空才删，不调任何上游接口）。
		deleted, err := database.AckSyncTasks(key.userID, token, group.tasks)
		if err != nil {
			log.Printf("[BangumiSync] 清除无映射任务失败: %v", err)
			s.failGroup(round, key, token, groupMax)
			return
		}
		s.handleAckShortfall(round, state, key, group.tasks, deleted)
		return
	}

	if !s.beforeRequest(round) {
		return
	}
	// 节流等待后复核绑定、队列行与集映射，全部失效则不发请求。
	if live, err := database.CurrentSyncTasks(key.userID, token, group.tasks); err != nil {
		log.Printf("[BangumiSync] 复核同步任务失败: %v", err)
		s.failGroup(round, key, token, groupMax)
		return
	} else if s.handleStaleTasks(round, state, key, group.tasks, live) || len(live) == 0 {
		return
	}
	bgmEpisodes, err := s.bangumi.listSubjectEpisodes(token, key.bangumiID, syncTaskGuard(key.userID, token, group.tasks))
	if err != nil {
		if errors.Is(err, errSyncTasksStale) {
			s.handleStaleTasks(round, state, key, group.tasks, nil)
			return
		}
		s.handleGroupError(round, state, key, err, groupMax)
		return
	}

	matched := make([]database.SyncTask, 0, len(group.tasks))
	chapterOf := make(map[int64]int, len(group.tasks))
	unmatched := make([]database.SyncTask, 0)
	for _, task := range group.tasks {
		bgmEpisode, ok := matchBangumiEpisode(models.Episode{EpNumber: task.EpNumber}, bgmEpisodes)
		if !ok || bgmEpisode.ID <= 0 {
			unmatched = append(unmatched, task)
			continue
		}
		matched = append(matched, task)
		chapterOf[task.ID] = bgmEpisode.ID
	}
	if len(unmatched) > 0 {
		// 确认无对应章节：条件删除（绑定、队列行与映射均未变才删）。
		deleted, err := database.AckSyncTasks(key.userID, token, unmatched)
		if err != nil {
			log.Printf("[BangumiSync] 清除无对应章节任务失败: %v", err)
			s.failGroup(round, key, token, groupMax)
			return
		}
		// 章节查询在途期间解绑/换绑、删行或重绑会导致少删，复核剩余任务。
		if s.handleAckShortfall(round, state, key, unmatched, deleted) {
			return
		}
	}
	if len(matched) == 0 {
		s.clearGroupRetryUnlessFailed(round, key)
		return
	}

	if !s.beforeRequest(round) {
		return
	}
	// 复核放在节流等待之后、紧邻 EnsureCollection。
	current, err := database.CurrentSyncTasks(key.userID, token, matched)
	if err != nil {
		log.Printf("[BangumiSync] 复核同步任务失败: %v", err)
		s.failGroup(round, key, token, groupMax)
		return
	}
	if s.handleStaleTasks(round, state, key, matched, current) || len(current) == 0 {
		return
	}
	if err := s.bangumi.ensureCollection(token, key.bangumiID, syncTaskGuard(key.userID, token, current)); err != nil {
		if errors.Is(err, errSyncTasksStale) {
			s.handleStaleTasks(round, state, key, current, nil)
			return
		}
		s.handleGroupError(round, state, key, err, groupMax)
		return
	}

	for _, chunk := range fwgChunkByChapter(current, chapterOf) {
		if round.ctx.Err() != nil {
			return
		}
		if !s.beforeRequest(round) {
			return
		}
		// 节流等待之后、紧邻发送前重读绑定与目标映射并核验队列行仍在；已发出的请求无法撤回，
		// 但 ACK 同样是条件删除，不会作用于新绑定或重建后的队列。
		live, err := database.CurrentSyncTasks(key.userID, token, chunk)
		if err != nil {
			log.Printf("[BangumiSync] 复核同步任务失败: %v", err)
			s.failGroup(round, key, token, groupMax)
			return
		}
		if s.handleStaleTasks(round, state, key, chunk, live) {
			return
		}
		if len(live) == 0 {
			continue
		}
		chapterIDs := fwgChapterIDs(live, chapterOf)
		if err := s.bangumi.PatchEpisodeCollection(token, key.bangumiID, chapterIDs); err != nil {
			s.handleGroupError(round, state, key, err, groupMax)
			return
		}
		deleted, err := database.AckSyncTasks(key.userID, token, live)
		if err != nil {
			log.Printf("[BangumiSync] 确认同步任务失败: %v", err)
			s.failGroup(round, key, token, groupMax)
			return
		}
		// PATCH 在途期间解绑/换绑、删行或重绑会导致少删，复核剩余任务。
		if s.handleAckShortfall(round, state, key, live, deleted) {
			return
		}
	}
	s.clearGroupRetryUnlessFailed(round, key)
}

// failGroup 记录分组失败退避，并标记本轮该组已失败。
func (s *BangumiSync) failGroup(round *fwgRound, key fwgGroupKey, token string, maxTaskID int64) {
	round.failed[key] = true
	s.recordGroupFailure(key, token, maxTaskID)
}

// clearGroupRetryUnlessFailed 分组本轮无任何失败时才清除退避：后续分页成功不清前页失败。
func (s *BangumiSync) clearGroupRetryUnlessFailed(round *fwgRound, key fwgGroupKey) {
	if round.failed[key] {
		return
	}
	s.clearGroupRetry(key)
}

// handleGroupError 组内请求错误：401/429 升级为用户级处理；读取失败不能算无映射，保留任务并退避该组。
func (s *BangumiSync) handleGroupError(round *fwgRound, state *fwgUserState, key fwgGroupKey, err error, maxTaskID int64) {
	switch {
	case errors.Is(err, ErrBangumiUnauthorized), errors.Is(err, ErrBangumiRateLimited):
		s.handleUserError(round, state, key.userID, err, maxTaskID)
	default:
		log.Printf("[BangumiSync] 出站同步失败 bangumi_id=%d: %v", key.bangumiID, err)
		s.failGroup(round, key, state.token, maxTaskID)
	}
}

// stopIfBindingChanged 复核为空时检查绑定：已换绑/解绑则停止旧用户后续批次。
func (s *BangumiSync) stopIfBindingChanged(state *fwgUserState, userID int64) bool {
	current, linked, err := database.GetBangumiToken(userID)
	if err != nil || !linked || current != state.token {
		state.stopped = true
		return true
	}
	return false
}

// handleStaleTasks 复核结果少于待发任务时区分三种情况：
//   - 绑定已变（解绑/换绑）：停止该用户后续批次，不退避、不安排重读，返回 true；
//   - 队列行已删除：静默丢弃；
//   - 队列行仍在、绑定未变但映射已变：标记本轮结束后唤醒下一轮重新读取（每轮至多一次）。
//
// 下一轮按新映射读取任务，只有映射再次变化才会再次触发，不会空转。
func (s *BangumiSync) handleStaleTasks(round *fwgRound, state *fwgUserState, key fwgGroupKey, checked, live []database.SyncTask) bool {
	if len(live) >= len(checked) {
		return false
	}
	if s.stopIfBindingChanged(state, key.userID) {
		return true
	}
	if round.resync {
		return false
	}
	liveIDs := make(map[int64]bool, len(live))
	for _, task := range live {
		liveIDs[task.ID] = true
	}
	stale := make([]database.SyncTask, 0, len(checked)-len(live))
	for _, task := range checked {
		if !liveIDs[task.ID] {
			stale = append(stale, task)
		}
	}
	existing, err := database.ExistingSyncTasks(key.userID, stale)
	if err != nil {
		log.Printf("[BangumiSync] 复核失效任务失败: %v", err)
		s.scheduleGlobalRetry()
		return false
	}
	if len(existing) > 0 {
		round.resync = true
	}
	return false
}

// handleAckShortfall 条件 ACK 实际删除数少于预期时（上游请求在途期间解绑/换绑、删行或映射变化），
// 复核未删除的任务并按 handleStaleTasks 分类：绑定已变停止该用户（返回 true）；行已删除静默丢弃；
// 行仍在、绑定未变但映射已变则轮末唤醒下一轮（每轮至多一次）。
func (s *BangumiSync) handleAckShortfall(round *fwgRound, state *fwgUserState, key fwgGroupKey, acked []database.SyncTask, deleted int) bool {
	if deleted >= len(acked) {
		return false
	}
	// 已删除的行不在队列中，ExistingSyncTasks 只会返回未删除的剩余行。
	return s.handleStaleTasks(round, state, key, acked, nil)
}

// syncTaskGuard 出站多请求函数（剧集分页、收藏 GET→POST）每次实际发请求前复核：
// 绑定、队列行与映射全部失效返回 errSyncTasksStale（按绑定变更/任务失效处理，不计失败退避）。
func syncTaskGuard(userID int64, token string, tasks []database.SyncTask) bangumiRequestGuard {
	return func() error {
		live, err := database.CurrentSyncTasks(userID, token, tasks)
		if err != nil {
			return err
		}
		if len(live) == 0 {
			return errSyncTasksStale
		}
		return nil
	}
}

// fwgChunkByChapter 按去重后的章节 ID 每 20 个切块；同章节的多行任务落在同一块。
func fwgChunkByChapter(tasks []database.SyncTask, chapterOf map[int64]int) [][]database.SyncTask {
	order := make([]int, 0)
	byChapter := make(map[int][]database.SyncTask)
	for _, task := range tasks {
		chapter := chapterOf[task.ID]
		if _, ok := byChapter[chapter]; !ok {
			order = append(order, chapter)
		}
		byChapter[chapter] = append(byChapter[chapter], task)
	}
	chunks := make([][]database.SyncTask, 0, (len(order)+syncPatchChunk-1)/syncPatchChunk)
	for start := 0; start < len(order); start += syncPatchChunk {
		end := start + syncPatchChunk
		if end > len(order) {
			end = len(order)
		}
		chunk := make([]database.SyncTask, 0, end-start)
		for _, chapter := range order[start:end] {
			chunk = append(chunk, byChapter[chapter]...)
		}
		chunks = append(chunks, chunk)
	}
	return chunks
}

func fwgChapterIDs(tasks []database.SyncTask, chapterOf map[int64]int) []int {
	seen := make(map[int]bool, len(tasks))
	ids := make([]int, 0, len(tasks))
	for _, task := range tasks {
		chapter := chapterOf[task.ID]
		if seen[chapter] {
			continue
		}
		seen[chapter] = true
		ids = append(ids, chapter)
	}
	return ids
}

func fwgMinTaskID(batch *fwgUserBatch) int64 {
	var minID int64
	for _, group := range batch.groups {
		if id := group.tasks[0].ID; minID == 0 || id < minID {
			minID = id
		}
	}
	return minID
}

func fwgMaxTaskID(batch *fwgUserBatch) int64 {
	var maxID int64
	for _, group := range batch.groups {
		if id := group.tasks[len(group.tasks)-1].ID; id > maxID {
			maxID = id
		}
	}
	return maxID
}

// beforeRequest 每次上游请求前调用：ctx 已取消则不启动下一请求；非首个请求前维持节流间隔。
func (s *BangumiSync) beforeRequest(round *fwgRound) bool {
	if round.ctx.Err() != nil {
		return false
	}
	if round.requests > 0 && s.interval > 0 {
		if !s.waitThrottle(round.ctx, s.interval) {
			return false
		}
	}
	round.requests++
	return true
}

// waitThrottle 节流等待 d；ctx 取消时立即返回 false。
func (s *BangumiSync) waitThrottle(ctx context.Context, d time.Duration) bool {
	if s.sleep != nil {
		return s.sleep(ctx, d)
	}
	timer := time.NewTimer(d)
	select {
	case <-ctx.Done():
		timer.Stop()
		return false
	case <-timer.C:
		return true
	}
}

func (s *BangumiSync) clock() time.Time {
	if s.now != nil {
		return s.now()
	}
	return time.Now()
}

func fwgRetryDelay(failures int) time.Duration {
	delay := syncRetryBase
	for i := 1; i < failures && delay < syncRetryMax; i++ {
		delay *= 2
	}
	if delay > syncRetryMax {
		delay = syncRetryMax
	}
	return delay
}

func (s *BangumiSync) bumpRetry(entry *fwgRetry, token string, maxTaskID int64) *fwgRetry {
	if entry == nil || (token != "" && entry.token != token) {
		entry = &fwgRetry{}
	}
	entry.failures++
	entry.token = token
	if maxTaskID > entry.maxTaskID {
		entry.maxTaskID = maxTaskID
	}
	entry.next = s.clock().Add(fwgRetryDelay(entry.failures))
	return entry
}

func (s *BangumiSync) recordUserFailure(userID int64, token string, maxTaskID int64) {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	if s.userRetry == nil {
		s.userRetry = make(map[int64]*fwgRetry)
	}
	s.userRetry[userID] = s.bumpRetry(s.userRetry[userID], token, maxTaskID)
}

func (s *BangumiSync) recordGroupFailure(key fwgGroupKey, token string, maxTaskID int64) {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	if s.groupRetry == nil {
		s.groupRetry = make(map[fwgGroupKey]*fwgRetry)
	}
	s.groupRetry[key] = s.bumpRetry(s.groupRetry[key], token, maxTaskID)
}

func (s *BangumiSync) clearUserRetry(userID int64) {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	delete(s.userRetry, userID)
}

func (s *BangumiSync) clearGroupRetry(key fwgGroupKey) {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	delete(s.groupRetry, key)
}

func (s *BangumiSync) scheduleGlobalRetry() {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	s.globalRetry = s.bumpRetry(s.globalRetry, "", 0)
}

func (s *BangumiSync) clearGlobalRetry() {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	s.globalRetry = nil
}

// fwgStillBackingOff 判定退避是否仍生效：换绑（token 变化）或原失败行已全部消失
// （剩余最小任务 ID 大于记录的最大 ID，例如同 PAT 重新绑定重建了队列）即视为已清。
func (s *BangumiSync) fwgStillBackingOff(entry *fwgRetry, token string, minTaskID int64) (active bool, stale bool) {
	if entry == nil {
		return false, false
	}
	if entry.token != token || minTaskID > entry.maxTaskID {
		return false, true
	}
	return s.clock().Before(entry.next), false
}

func (s *BangumiSync) userInBackoff(userID int64, token string, minTaskID int64) bool {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	active, stale := s.fwgStillBackingOff(s.userRetry[userID], token, minTaskID)
	if stale {
		delete(s.userRetry, userID)
	}
	return active
}

func (s *BangumiSync) groupInBackoff(key fwgGroupKey, token string, minTaskID int64) bool {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	active, stale := s.fwgStillBackingOff(s.groupRetry[key], token, minTaskID)
	if stale {
		delete(s.groupRetry, key)
	}
	return active
}

// pruneRetries 轮次结束时清理本轮已到期却未再失败的退避记录（对应任务已消失或已成功），
// 保证无任务时不空转。
func (s *BangumiSync) pruneRetries(roundStart time.Time) {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	for userID, entry := range s.userRetry {
		if !entry.next.After(roundStart) {
			delete(s.userRetry, userID)
		}
	}
	for key, entry := range s.groupRetry {
		if !entry.next.After(roundStart) {
			delete(s.groupRetry, key)
		}
	}
}

// nextRetryDelay 返回最近一次到期重试的等待时长；无待重试返回 ok=false。
func (s *BangumiSync) nextRetryDelay() (time.Duration, bool) {
	s.retryMu.Lock()
	defer s.retryMu.Unlock()
	var earliest time.Time
	found := false
	consider := func(entry *fwgRetry) {
		if entry == nil {
			return
		}
		if !found || entry.next.Before(earliest) {
			earliest = entry.next
			found = true
		}
	}
	consider(s.globalRetry)
	for _, entry := range s.userRetry {
		consider(entry)
	}
	for _, entry := range s.groupRetry {
		consider(entry)
	}
	if !found {
		return 0, false
	}
	delay := earliest.Sub(s.clock())
	if delay < 0 {
		delay = 0
	}
	return delay, true
}

// SyncInbound 用户发起的入站同步：按旧流程分页，429 跳该番，404 跳不可用条目，
// 逐集写前复核用户绑定与集映射（MarkInboundIfCurrent，不入队以免回声）。
// 旧 401 仅在同一绑定命中时解除并清队列；绑定已变返回 ErrBindingChanged。
func (s *BangumiSync) SyncInbound(userID int64) (*SyncResult, error) {
	token, ok, err := database.GetBangumiToken(userID)
	if err != nil {
		return nil, err
	}
	if !ok || token == "" {
		return nil, ErrBangumiUnauthorized
	}
	if err := s.bangumi.GetMe(token); err != nil {
		if errors.Is(err, ErrBangumiUnauthorized) {
			return nil, s.inboundUnauthorized(userID, token)
		}
		return nil, err
	}

	result := &SyncResult{}
	page := 1
	for {
		items, total, err := database.ListAnimes(page, 100, "", userID)
		if err != nil {
			return nil, err
		}
		for _, item := range items {
			if item.BangumiID <= 0 {
				continue
			}
			marked, err := s.syncAnimeInbound(userID, token, item.Anime)
			if err != nil {
				if errors.Is(err, ErrBangumiUnauthorized) {
					return nil, s.inboundUnauthorized(userID, token)
				}
				if errors.Is(err, ErrBangumiRateLimited) {
					log.Printf("[BangumiSync] 入站 429，跳过 bangumi_id=%d", item.BangumiID)
					continue
				}
				return nil, err
			}
			result.Animes++
			result.EpisodesMarked += marked
		}
		if len(items) == 0 || page*100 >= total {
			break
		}
		page++
	}
	return result, nil
}

// inboundUnauthorized 入站 401：同一绑定命中才解除并清队列，返回 ErrBangumiUnauthorized；
// 绑定已变（换绑或已解绑）返回 ErrBindingChanged，绝不清理新绑定。
func (s *BangumiSync) inboundUnauthorized(userID int64, token string) error {
	cleared, err := database.UnbindIfCurrent(userID, token)
	if err != nil {
		return err
	}
	if !cleared {
		return ErrBindingChanged
	}
	return ErrBangumiUnauthorized
}

func (s *BangumiSync) syncAnimeInbound(userID int64, token string, anime models.Anime) (int, error) {
	// 收藏分页每次请求前复核绑定：解绑/换绑后旧 PAT 不再发出后续请求，返回 ErrBindingChanged。
	collections, err := s.bangumi.listEpisodeCollection(token, anime.BangumiID, func() error {
		current, linked, err := database.GetBangumiToken(userID)
		if err != nil {
			return err
		}
		if !linked || current != token {
			return ErrBindingChanged
		}
		return nil
	})
	if err != nil {
		if errors.Is(err, ErrBangumiNotFound) {
			return 0, nil
		}
		return 0, err
	}
	locals, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		return 0, err
	}
	marked := 0
	for _, item := range collections {
		if item.Type != 2 {
			continue
		}
		local, ok := matchLocalEpisode(locals, item.Episode)
		if !ok {
			continue
		}
		written, err := database.MarkInboundIfCurrent(userID, token, local.ID, anime.BangumiID, local.EpNumber)
		if err != nil {
			return marked, err
		}
		if !written {
			current, linked, err := database.GetBangumiToken(userID)
			if err != nil {
				return marked, err
			}
			if !linked || current != token {
				return marked, ErrBindingChanged
			}
			// 绑定未变、集映射已变：跳过该集。
			continue
		}
		marked++
	}
	return marked, nil
}
