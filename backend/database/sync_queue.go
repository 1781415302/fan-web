package database

import (
	"database/sql"
	"encoding/json"
	"errors"
)

// SyncTask Bangumi 出站同步任务；ID 为 bangumi_sync_outbox 自增主键（契约 4.4）。
type SyncTask struct {
	ID        int64
	UserID    int64
	EpisodeID int64
	AnimeID   int64
	BangumiID int
	EpNumber  int
}

// maxSyncTaskPage 单页任务上限（契约 4.4：limit 1..500）。
const maxSyncTaskPage = 500

// fwgSeedWatchedSQL 按用户已有已看记录、正 Bangumi 条目重建同步任务；与
// EnqueueWatchedForUser 同一语义，在事务内用 tx 执行。
const fwgSeedWatchedSQL = `
	INSERT INTO bangumi_sync_outbox (user_id, episode_id)
	SELECT wp.user_id, wp.episode_id
	FROM watch_progress wp
	JOIN episodes e ON e.id = wp.episode_id
	JOIN animes a ON a.id = e.anime_id
	WHERE wp.user_id = ? AND wp.watched = 1 AND a.bangumi_id > 0
	ORDER BY wp.episode_id ASC
	ON CONFLICT(user_id, episode_id) DO NOTHING
`

// upsertProgressTx 在事务内写观看进度，与 UpsertProgress 执行同一条 progressUpsertSQL（契约 4.4）。
func upsertProgressTx(tx *sql.Tx, userID, episodeID int64, position int, watched bool) error {
	watchedValue := 0
	if watched {
		watchedValue = 1
	}
	_, err := tx.Exec(progressUpsertSQL, userID, episodeID, position, watchedValue)
	return err
}

// fwgCurrentTokenTx 在事务内读取用户当前绑定；无绑定返回 ok=false。
func fwgCurrentTokenTx(tx *sql.Tx, userID int64) (string, bool, error) {
	var token string
	err := tx.QueryRow(
		"SELECT access_token FROM user_bangumi_tokens WHERE user_id = ?", userID,
	).Scan(&token)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return token, true, nil
}

// BindAndSeed 原子换绑 PAT 并按已有已看记录重建该用户同步任务（契约 4.4）。
// 相同 PAT 视作同一凭据，但仍先清后插以重建队列 ID，使旧批次的确认无法作用于新队列。
// 任一步失败整体回滚，不留下半套数据。
func BindAndSeed(userID int64, token string) (err error) {
	tx, err := DB.Begin()
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			_ = tx.Rollback()
		}
	}()

	if _, err = tx.Exec(`
		INSERT INTO user_bangumi_tokens (user_id, access_token, updated_at)
		VALUES (?, ?, CURRENT_TIMESTAMP)
		ON CONFLICT(user_id) DO UPDATE SET
			access_token = excluded.access_token,
			updated_at = excluded.updated_at
	`, userID, token); err != nil {
		return err
	}
	if _, err = tx.Exec("DELETE FROM bangumi_sync_outbox WHERE user_id = ?", userID); err != nil {
		return err
	}
	if _, err = tx.Exec(fwgSeedWatchedSQL, userID); err != nil {
		return err
	}
	return tx.Commit()
}

// UnbindIfCurrent 仅当前 token 命中时清除绑定和队列；空串专指清无绑定遗留（契约 4.4）。
// 返回 true 表示本次条件命中并已清理：
//   - expectedToken 非空：仅当绑定仍是该 token 时删除绑定与该用户全部队列行；绑定已消失或
//     已换为其他 PAT 均返回 false，由调用方区分；
//   - expectedToken 为空：用户无绑定时清除其无主队列行并返回 true；已绑定用户一律不匹配。
func UnbindIfCurrent(userID int64, expectedToken string) (cleared bool, err error) {
	tx, err := DB.Begin()
	if err != nil {
		return false, err
	}
	defer func() {
		if err != nil || !cleared {
			_ = tx.Rollback()
		}
	}()

	current, linked, err := fwgCurrentTokenTx(tx, userID)
	if err != nil {
		return false, err
	}
	if expectedToken == "" {
		if linked {
			return false, nil
		}
	} else {
		if !linked || current != expectedToken {
			return false, nil
		}
		result, execErr := tx.Exec(
			"DELETE FROM user_bangumi_tokens WHERE user_id = ? AND access_token = ?",
			userID, expectedToken,
		)
		if execErr != nil {
			return false, execErr
		}
		affected, affErr := result.RowsAffected()
		if affErr != nil {
			return false, affErr
		}
		if affected == 0 {
			return false, nil
		}
	}
	if _, err = tx.Exec("DELETE FROM bangumi_sync_outbox WHERE user_id = ?", userID); err != nil {
		return false, err
	}
	if err = tx.Commit(); err != nil {
		return false, err
	}
	return true, nil
}

// SaveReportedProgress 写观看进度，同事务将 watched=true 且有绑定的正 Bangumi 条目去重入队；
// bool 表示需唤醒同步（契约 4.4）。入站禁止调用，以免回声。
// 进度与入队同成同败；剧集被并发删除时返回外键错误，由调用方复核转 1002。
func SaveReportedProgress(userID, episodeID int64, position int, watched bool) (wake bool, err error) {
	tx, err := DB.Begin()
	if err != nil {
		return false, err
	}
	defer func() {
		if err != nil {
			_ = tx.Rollback()
		}
	}()

	if err = upsertProgressTx(tx, userID, episodeID, position, watched); err != nil {
		return false, err
	}
	if watched {
		result, execErr := tx.Exec(`
			INSERT INTO bangumi_sync_outbox (user_id, episode_id)
			SELECT ?, e.id
			FROM episodes e
			JOIN animes a ON a.id = e.anime_id
			WHERE e.id = ? AND a.bangumi_id > 0
				AND EXISTS (SELECT 1 FROM user_bangumi_tokens t WHERE t.user_id = ?)
			ON CONFLICT(user_id, episode_id) DO NOTHING
		`, userID, episodeID, userID)
		if execErr != nil {
			err = execErr
			return false, err
		}
		affected, affErr := result.RowsAffected()
		if affErr != nil {
			err = affErr
			return false, err
		}
		wake = affected > 0
	}
	if err = tx.Commit(); err != nil {
		return false, err
	}
	return wake, nil
}

// SyncHighWater 返回同步队列当前最大 ID，空表 0（契约 4.4）。
func SyncHighWater() (int64, error) {
	var high int64
	err := DB.QueryRow("SELECT COALESCE(MAX(id), 0) FROM bangumi_sync_outbox").Scan(&high)
	return high, err
}

const fwgSyncTaskSelect = `
	SELECT o.id, o.user_id, o.episode_id, e.anime_id, a.bangumi_id, e.ep_number
	FROM bangumi_sync_outbox o
	JOIN episodes e ON e.id = o.episode_id
	JOIN animes a ON a.id = e.anime_id
`

func fwgScanSyncTasks(rows *sql.Rows) ([]SyncTask, error) {
	defer rows.Close()
	items := make([]SyncTask, 0)
	for rows.Next() {
		var task SyncTask
		if err := rows.Scan(&task.ID, &task.UserID, &task.EpisodeID, &task.AnimeID, &task.BangumiID, &task.EpNumber); err != nil {
			return nil, err
		}
		items = append(items, task)
	}
	return items, rows.Err()
}

// ListSyncTasks 取 (after, through] 区间按 ID 升序的任务，limit 1..500（契约 4.4）。
// limit 越界时夹紧到 1..500，避免误用导致全表扫描。
func ListSyncTasks(after, through int64, limit int) ([]SyncTask, error) {
	if limit < 1 {
		limit = 1
	} else if limit > maxSyncTaskPage {
		limit = maxSyncTaskPage
	}
	if through <= after {
		return make([]SyncTask, 0), nil
	}
	rows, err := DB.Query(fwgSyncTaskSelect+`
		WHERE o.id > ? AND o.id <= ?
		ORDER BY o.id ASC
		LIMIT ?
	`, after, through, limit)
	if err != nil {
		return nil, err
	}
	return fwgScanSyncTasks(rows)
}

// fwgTaskIDsJSON 把任务 ID 编成 JSON 数组，供 json_each 单参数批量查询，避免变量数上限。
func fwgTaskIDsJSON(tasks []SyncTask) (string, error) {
	ids := make([]int64, 0, len(tasks))
	for _, task := range tasks {
		ids = append(ids, task.ID)
	}
	raw, err := json.Marshal(ids)
	if err != nil {
		return "", err
	}
	return string(raw), nil
}

// CurrentSyncTasks 单个批量查询过滤掉用户、绑定、队列 ID 或映射已变的行，保持输入顺序（契约 4.4）。
// 空输入返回空切片；expectedToken 为空不匹配任何绑定。
func CurrentSyncTasks(userID int64, expectedToken string, tasks []SyncTask) ([]SyncTask, error) {
	result := make([]SyncTask, 0, len(tasks))
	if len(tasks) == 0 || expectedToken == "" {
		return result, nil
	}
	idsJSON, err := fwgTaskIDsJSON(tasks)
	if err != nil {
		return nil, err
	}
	rows, err := DB.Query(fwgSyncTaskSelect+`
		JOIN user_bangumi_tokens t ON t.user_id = o.user_id
		WHERE o.user_id = ? AND t.access_token = ?
			AND o.id IN (SELECT value FROM json_each(?))
	`, userID, expectedToken, idsJSON)
	if err != nil {
		return nil, err
	}
	current, err := fwgScanSyncTasks(rows)
	if err != nil {
		return nil, err
	}
	byID := make(map[int64]SyncTask, len(current))
	for _, task := range current {
		byID[task.ID] = task
	}
	for _, task := range tasks {
		if task.UserID != userID {
			continue
		}
		if stored, ok := byID[task.ID]; ok && stored == task {
			result = append(result, task)
		}
	}
	return result, nil
}

// ExistingSyncTasks 返回仍在队列中的任务（只按 id、user_id、episode_id 匹配，不校验绑定与集映射），
// 保持输入顺序；供同步层区分“任务已删除”与“任务仍在但映射已变化”。
func ExistingSyncTasks(userID int64, tasks []SyncTask) ([]SyncTask, error) {
	result := make([]SyncTask, 0, len(tasks))
	if len(tasks) == 0 {
		return result, nil
	}
	idsJSON, err := fwgTaskIDsJSON(tasks)
	if err != nil {
		return nil, err
	}
	rows, err := DB.Query(`
		SELECT id, episode_id FROM bangumi_sync_outbox
		WHERE user_id = ? AND id IN (SELECT value FROM json_each(?))
	`, userID, idsJSON)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	episodeOf := make(map[int64]int64, len(tasks))
	for rows.Next() {
		var id, episodeID int64
		if err := rows.Scan(&id, &episodeID); err != nil {
			return nil, err
		}
		episodeOf[id] = episodeID
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for _, task := range tasks {
		if episodeID, ok := episodeOf[task.ID]; ok && task.UserID == userID && episodeID == task.EpisodeID {
			result = append(result, task)
		}
	}
	return result, nil
}

// AckSyncTasks 只删除归属、绑定、队列行及当前集映射仍匹配的任务，返回实际删除数（契约 4.4）。
// 少删不报错：被换绑、重建或映射变化的行保留给后续轮次。
func AckSyncTasks(userID int64, expectedToken string, tasks []SyncTask) (deleted int, err error) {
	if len(tasks) == 0 || expectedToken == "" {
		return 0, nil
	}
	tx, err := DB.Begin()
	if err != nil {
		return 0, err
	}
	defer func() {
		if err != nil {
			_ = tx.Rollback()
		}
	}()

	stmt, err := tx.Prepare(`
		DELETE FROM bangumi_sync_outbox
		WHERE id = ? AND user_id = ? AND episode_id = ?
			AND EXISTS (
				SELECT 1 FROM user_bangumi_tokens t
				WHERE t.user_id = bangumi_sync_outbox.user_id AND t.access_token = ?
			)
			AND EXISTS (
				SELECT 1 FROM episodes e
				JOIN animes a ON a.id = e.anime_id
				WHERE e.id = bangumi_sync_outbox.episode_id
					AND e.anime_id = ? AND e.ep_number = ? AND a.bangumi_id = ?
			)
	`)
	if err != nil {
		return 0, err
	}
	defer stmt.Close()

	for _, task := range tasks {
		if task.UserID != userID {
			continue
		}
		result, execErr := stmt.Exec(task.ID, userID, task.EpisodeID, expectedToken, task.AnimeID, task.EpNumber, task.BangumiID)
		if execErr != nil {
			err = execErr
			return 0, err
		}
		affected, affErr := result.RowsAffected()
		if affErr != nil {
			err = affErr
			return 0, err
		}
		deleted += int(affected)
	}
	if err = tx.Commit(); err != nil {
		return 0, err
	}
	return deleted, nil
}

// MarkInboundIfCurrent 校验归属与集映射后同事务置已看、保留正断点；过期返回 false（契约 4.4）。
// 入站写入不入队，避免把 Bangumi 上的已看回声发回 Bangumi。
func MarkInboundIfCurrent(userID int64, expectedToken string, episodeID int64, bangumiID, epNumber int) (marked bool, err error) {
	if expectedToken == "" {
		return false, nil
	}
	tx, err := DB.Begin()
	if err != nil {
		return false, err
	}
	defer func() {
		if err != nil || !marked {
			_ = tx.Rollback()
		}
	}()

	current, linked, err := fwgCurrentTokenTx(tx, userID)
	if err != nil {
		return false, err
	}
	if !linked || current != expectedToken {
		return false, nil
	}
	var matched int
	err = tx.QueryRow(`
		SELECT COUNT(*)
		FROM episodes e
		JOIN animes a ON a.id = e.anime_id
		WHERE e.id = ? AND e.ep_number = ? AND a.bangumi_id = ?
	`, episodeID, epNumber, bangumiID).Scan(&matched)
	if err != nil {
		return false, err
	}
	if matched == 0 {
		return false, nil
	}
	if err = upsertProgressTx(tx, userID, episodeID, 0, true); err != nil {
		return false, err
	}
	if err = tx.Commit(); err != nil {
		return false, err
	}
	return true, nil
}
