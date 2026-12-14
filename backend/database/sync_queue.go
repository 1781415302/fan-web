package database

import "errors"

// SyncTask Bangumi 出站同步任务；ID 为 bangumi_sync_outbox 自增主键（契约 4.4）。
type SyncTask struct {
	ID        int64
	UserID    int64
	EpisodeID int64
	AnimeID   int64
	BangumiID int
	EpNumber  int
}

// BindAndSeed 原子换绑 PAT 并按已有已看记录重建该用户同步任务（契约 4.4）。
// FW_STAGE0：契约骨架，尚未实现，由 FG1 接管。
func BindAndSeed(userID int64, token string) error {
	_ = userID
	_ = token
	return errors.New("FW_STAGE0: BindAndSeed 尚未实现")
}

// UnbindIfCurrent 仅当前 token 命中时清除绑定和队列；空串专指清无绑定遗留（契约 4.4）。
// FW_STAGE0：契约骨架，尚未实现，由 FG1 接管。
func UnbindIfCurrent(userID int64, expectedToken string) (bool, error) {
	_ = userID
	_ = expectedToken
	return false, errors.New("FW_STAGE0: UnbindIfCurrent 尚未实现")
}

// SaveReportedProgress 写观看进度，同事务将 watched=true 且有绑定的正 Bangumi 条目去重入队；
// bool 表示需唤醒同步（契约 4.4）。入站禁止调用。
// FW_STAGE0：契约骨架，尚未实现，由 FG1 接管。
func SaveReportedProgress(userID, episodeID int64, position int, watched bool) (bool, error) {
	_ = userID
	_ = episodeID
	_ = position
	_ = watched
	return false, errors.New("FW_STAGE0: SaveReportedProgress 尚未实现")
}

// SyncHighWater 返回同步队列当前最大 ID，空表 0（契约 4.4）。
// FW_STAGE0：契约骨架，尚未实现，由 FG1 接管。
func SyncHighWater() (int64, error) {
	return 0, errors.New("FW_STAGE0: SyncHighWater 尚未实现")
}

// ListSyncTasks 取 (after, through] 区间按 ID 升序的任务，limit 1..500（契约 4.4）。
// FW_STAGE0：契约骨架，尚未实现，由 FG1 接管。
func ListSyncTasks(after, through int64, limit int) ([]SyncTask, error) {
	_ = after
	_ = through
	_ = limit
	return nil, errors.New("FW_STAGE0: ListSyncTasks 尚未实现")
}

// CurrentSyncTasks 单个批量查询过滤掉用户、绑定、队列 ID 或映射已变的行，保持输入顺序（契约 4.4）。
// FW_STAGE0：契约骨架，尚未实现，由 FG1 接管。
func CurrentSyncTasks(userID int64, expectedToken string, tasks []SyncTask) ([]SyncTask, error) {
	_ = userID
	_ = expectedToken
	_ = tasks
	return nil, errors.New("FW_STAGE0: CurrentSyncTasks 尚未实现")
}

// AckSyncTasks 只删除归属、绑定、队列行及当前集映射仍匹配的任务，返回实际删除数（契约 4.4）。
// FW_STAGE0：契约骨架，尚未实现，由 FG1 接管。
func AckSyncTasks(userID int64, expectedToken string, tasks []SyncTask) (int, error) {
	_ = userID
	_ = expectedToken
	_ = tasks
	return 0, errors.New("FW_STAGE0: AckSyncTasks 尚未实现")
}

// MarkInboundIfCurrent 校验归属与集映射后同事务置已看、保留正断点；过期返回 false（契约 4.4）。
// FW_STAGE0：契约骨架，尚未实现，由 FG1 接管。
func MarkInboundIfCurrent(userID int64, expectedToken string, episodeID int64, bangumiID, epNumber int) (bool, error) {
	_ = userID
	_ = expectedToken
	_ = episodeID
	_ = bangumiID
	_ = epNumber
	return false, errors.New("FW_STAGE0: MarkInboundIfCurrent 尚未实现")
}
