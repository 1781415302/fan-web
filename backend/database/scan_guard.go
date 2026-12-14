package database

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"time"

	"fan-web/models"
)

// MissingItem 清理预览中的单个缺失剧集及其影响（契约 4.1 显式清理）。
type MissingItem struct {
	EpisodeID     int64  `json:"episode_id"`
	EpNumber      int    `json:"ep_number"`
	FileName      string `json:"file_name"`
	ProgressCount int    `json:"progress_count"`
	PendingCount  int    `json:"pending_count"`
}

// MissingPreview 清理预览：Revision 为固定字段顺序 JSON 的 SHA-256 小写十六进制，只作预期版本比较。
type MissingPreview struct {
	AnimeID  int64         `json:"anime_id"`
	Revision string        `json:"revision"`
	Items    []MissingItem `json:"items"`
}

// missingDeleteHook 仅供测试注入故障：若非 nil，在 DeleteMissing 写完、提交前调用；
// 返回错误则整批回滚。
var missingDeleteHook func() error

// ValidateEpisodePlan 只读预检既有目标的认领计划：与 ReconcileEpisodes 共用校验，
// 跳过写入和提交钩子。ErrEpisodeSnapshotChanged/ErrEpisodeIdentityConflict 视作 conflict（契约 4.1）。
func ValidateEpisodePlan(animeID int64, input EpisodeReconcileInput) error {
	if err := validateReconcileInput(animeID, input); err != nil {
		return err
	}

	tx, err := DB.Begin()
	if err != nil {
		return fmt.Errorf("开启预检事务失败: %w", err)
	}
	// 预检只读：无论结果如何都回滚，绝不提交。
	defer tx.Rollback()

	if _, err := checkReconcileTx(tx, animeID, input); err != nil {
		return err
	}
	return nil
}

// PreviewMissing 读事务复核缺失剧集并计算影响计数与 revision（契约 4.1）。
func PreviewMissing(anime models.Anime, expected []models.Episode, missing []int64) (MissingPreview, error) {
	tx, err := DB.Begin()
	if err != nil {
		return MissingPreview{}, fmt.Errorf("开启预览事务失败: %w", err)
	}
	// 预览只读：读完即回滚。
	defer tx.Rollback()

	preview, err := missingPreviewTx(tx, anime, expected, missing)
	if err != nil {
		return MissingPreview{}, err
	}
	return preview, nil
}

// DeleteMissing 写事务重算摘要，与 revision 相同才删除缺失剧集，返回删除数；
// 不一致返回 ErrEpisodeSnapshotChanged（契约 4.1）。
func DeleteMissing(anime models.Anime, expected []models.Episode, missing []int64, revision string) (int, error) {
	if len(missing) == 0 {
		return 0, fmt.Errorf("缺失剧集列表不能为空")
	}
	if revision == "" {
		return 0, fmt.Errorf("revision 不能为空")
	}

	tx, err := DB.Begin()
	if err != nil {
		return 0, fmt.Errorf("开启清理事务失败: %w", err)
	}
	defer tx.Rollback()

	preview, err := missingPreviewTx(tx, anime, expected, missing)
	if err != nil {
		return 0, err
	}
	if preview.Revision != revision {
		return 0, ErrEpisodeSnapshotChanged
	}

	deleted := 0
	for _, item := range preview.Items {
		// 每行同时限定 anime_id 与 id；进度与同步队列由外键 ON DELETE CASCADE 级联。
		res, err := tx.Exec(`DELETE FROM episodes WHERE anime_id = ? AND id = ?`, anime.ID, item.EpisodeID)
		if err != nil {
			return 0, fmt.Errorf("删除失效剧集 id=%d 失败: %w", item.EpisodeID, err)
		}
		n, err := res.RowsAffected()
		if err != nil {
			return 0, fmt.Errorf("读取删除结果失败: %w", err)
		}
		deleted += int(n)
	}
	if deleted != len(preview.Items) {
		// 数量不等整批回滚。
		return 0, ErrEpisodeSnapshotChanged
	}

	if missingDeleteHook != nil {
		if err := missingDeleteHook(); err != nil {
			return 0, err
		}
	}

	if err := tx.Commit(); err != nil {
		return 0, fmt.Errorf("提交清理事务失败: %w", err)
	}
	return deleted, nil
}

// missingRevisionAnime 等 revision 摘要输入：结构体字段顺序即 JSON 固定字段顺序，不得调整。
type missingRevisionAnime struct {
	ID        int64  `json:"id"`
	FilePath  string `json:"file_path"`
	BangumiID int    `json:"bangumi_id"`
	EpCount   int    `json:"ep_count"`
}

type missingRevisionEpisode struct {
	ID       int64  `json:"id"`
	AnimeID  int64  `json:"anime_id"`
	EpNumber int    `json:"ep_number"`
	Title    string `json:"title"`
	FilePath string `json:"file_path"`
	Duration int    `json:"duration"`
}

type missingRevisionProgress struct {
	ID        int64  `json:"id"`
	UserID    int64  `json:"user_id"`
	EpisodeID int64  `json:"episode_id"`
	Position  int    `json:"position"`
	Watched   bool   `json:"watched"`
	UpdatedAt string `json:"updated_at"`
}

type missingRevisionQueue struct {
	ID        int64 `json:"id"`
	UserID    int64 `json:"user_id"`
	EpisodeID int64 `json:"episode_id"`
}

type missingRevisionPayload struct {
	Anime    missingRevisionAnime      `json:"anime"`
	Episodes []missingRevisionEpisode  `json:"episodes"`
	Missing  []int64                   `json:"missing"`
	Progress []missingRevisionProgress `json:"progress"`
	Queue    []missingRevisionQueue    `json:"queue"`
}

// missingPreviewTx 在事务内复核快照（番剧 CAS + 剧集全量 CAS），校验缺失 ID 并计算影响与 revision。
// PreviewMissing 与 DeleteMissing 共用，保证两次摘要口径完全一致。
func missingPreviewTx(tx *sql.Tx, anime models.Anime, expected []models.Episode, missing []int64) (MissingPreview, error) {
	if anime.ID <= 0 {
		return MissingPreview{}, fmt.Errorf("无效的番剧 ID")
	}
	current, err := scanAnime(tx.QueryRow(animeSelect+" WHERE id = ?", anime.ID))
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return MissingPreview{}, ErrEpisodeSnapshotChanged
		}
		return MissingPreview{}, fmt.Errorf("读取番剧失败: %w", err)
	}
	if !animeCASEqual(*current, anime) {
		return MissingPreview{}, ErrEpisodeSnapshotChanged
	}

	episodes, err := listEpisodesTx(tx, anime.ID)
	if err != nil {
		return MissingPreview{}, err
	}
	if !episodeCASEqual(episodes, expected) {
		return MissingPreview{}, ErrEpisodeSnapshotChanged
	}

	byID := make(map[int64]models.Episode, len(episodes))
	for _, ep := range episodes {
		byID[ep.ID] = ep
	}
	sortedMissing := append([]int64(nil), missing...)
	sort.Slice(sortedMissing, func(i, j int) bool { return sortedMissing[i] < sortedMissing[j] })
	missingSet := make(map[int64]struct{}, len(sortedMissing))
	for _, id := range sortedMissing {
		if id <= 0 {
			return MissingPreview{}, fmt.Errorf("无效的剧集 ID: %d", id)
		}
		if _, dup := missingSet[id]; dup {
			return MissingPreview{}, fmt.Errorf("缺失剧集 ID 重复: %d", id)
		}
		if _, ok := byID[id]; !ok {
			return MissingPreview{}, fmt.Errorf("剧集 %d 不属于该番剧", id)
		}
		missingSet[id] = struct{}{}
	}

	progress, err := listMissingProgressTx(tx, anime.ID, missingSet)
	if err != nil {
		return MissingPreview{}, err
	}
	queue, err := listMissingQueueTx(tx, anime.ID, missingSet)
	if err != nil {
		return MissingPreview{}, err
	}

	payload := missingRevisionPayload{
		Anime: missingRevisionAnime{
			ID: current.ID, FilePath: current.FilePath, BangumiID: current.BangumiID, EpCount: current.EpCount,
		},
		Episodes: make([]missingRevisionEpisode, 0, len(episodes)),
		Missing:  sortedMissing,
		Progress: progress,
		Queue:    queue,
	}
	if payload.Missing == nil {
		payload.Missing = []int64{}
	}
	byOrder := append([]models.Episode(nil), episodes...)
	sort.Slice(byOrder, func(i, j int) bool { return byOrder[i].ID < byOrder[j].ID })
	for _, ep := range byOrder {
		payload.Episodes = append(payload.Episodes, missingRevisionEpisode{
			ID: ep.ID, AnimeID: ep.AnimeID, EpNumber: ep.EpNumber,
			Title: ep.Title, FilePath: ep.FilePath, Duration: ep.Duration,
		})
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return MissingPreview{}, fmt.Errorf("计算清理摘要失败: %w", err)
	}
	sum := sha256.Sum256(raw)

	progressCount := make(map[int64]int, len(sortedMissing))
	for _, p := range progress {
		progressCount[p.EpisodeID]++
	}
	pendingCount := make(map[int64]int, len(sortedMissing))
	for _, q := range queue {
		pendingCount[q.EpisodeID]++
	}
	items := make([]MissingItem, 0, len(sortedMissing))
	for _, id := range sortedMissing {
		ep := byID[id]
		items = append(items, MissingItem{
			EpisodeID:     id,
			EpNumber:      ep.EpNumber,
			FileName:      ep.FilePath,
			ProgressCount: progressCount[id],
			PendingCount:  pendingCount[id],
		})
	}
	return MissingPreview{AnimeID: current.ID, Revision: hex.EncodeToString(sum[:]), Items: items}, nil
}

// listMissingProgressTx 读出缺失剧集关联的全用户进度（按 id 升序，时间归一为 UTC）；先读完关闭 rows 再返回。
func listMissingProgressTx(tx *sql.Tx, animeID int64, missing map[int64]struct{}) ([]missingRevisionProgress, error) {
	rows, err := tx.Query(`
		SELECT wp.id, wp.user_id, wp.episode_id, COALESCE(wp.position, 0), COALESCE(wp.watched, 0),
			COALESCE(CAST(wp.updated_at AS TEXT), '')
		FROM watch_progress wp
		JOIN episodes e ON wp.episode_id = e.id
		WHERE e.anime_id = ?
		ORDER BY wp.id ASC
	`, animeID)
	if err != nil {
		return nil, fmt.Errorf("查询关联进度失败: %w", err)
	}
	defer rows.Close()

	out := make([]missingRevisionProgress, 0)
	for rows.Next() {
		var p missingRevisionProgress
		var watched int
		var updatedAt string
		if err := rows.Scan(&p.ID, &p.UserID, &p.EpisodeID, &p.Position, &watched, &updatedAt); err != nil {
			return nil, fmt.Errorf("读取关联进度失败: %w", err)
		}
		if _, ok := missing[p.EpisodeID]; !ok {
			continue
		}
		p.Watched = watched != 0
		p.UpdatedAt = normalizeRevisionTime(updatedAt)
		out = append(out, p)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("遍历关联进度失败: %w", err)
	}
	return out, nil
}

// listMissingQueueTx 读出缺失剧集关联的 Bangumi 待同步队列（按 id 升序）；先读完关闭 rows 再返回。
func listMissingQueueTx(tx *sql.Tx, animeID int64, missing map[int64]struct{}) ([]missingRevisionQueue, error) {
	rows, err := tx.Query(`
		SELECT o.id, o.user_id, o.episode_id
		FROM bangumi_sync_outbox o
		JOIN episodes e ON o.episode_id = e.id
		WHERE e.anime_id = ?
		ORDER BY o.id ASC
	`, animeID)
	if err != nil {
		return nil, fmt.Errorf("查询待同步队列失败: %w", err)
	}
	defer rows.Close()

	out := make([]missingRevisionQueue, 0)
	for rows.Next() {
		var q missingRevisionQueue
		if err := rows.Scan(&q.ID, &q.UserID, &q.EpisodeID); err != nil {
			return nil, fmt.Errorf("读取待同步队列失败: %w", err)
		}
		if _, ok := missing[q.EpisodeID]; !ok {
			continue
		}
		out = append(out, q)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("遍历待同步队列失败: %w", err)
	}
	return out, nil
}

// normalizeRevisionTime 把 SQLite 时间文本统一为 UTC RFC3339；无法解析时原样保留（仍参与摘要比较）。
func normalizeRevisionTime(value string) string {
	if value == "" {
		return ""
	}
	parsed, err := parseSQLiteDateTime(value)
	if err != nil {
		return value
	}
	return parsed.UTC().Format(time.RFC3339)
}
