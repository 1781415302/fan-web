package database

import (
	"database/sql"
	"time"

	"fan-web/models"
)

const progressSelect = `
	SELECT id, user_id, episode_id, position, watched, updated_at
	FROM watch_progress
`

func GetProgress(userID, episodeID int64) (*models.WatchProgress, error) {
	progress := &models.WatchProgress{}
	if err := scanProgress(DB.QueryRow(
		progressSelect+" WHERE user_id = ? AND episode_id = ?",
		userID, episodeID,
	), progress); err != nil {
		if err == sql.ErrNoRows {
			return &models.WatchProgress{UserID: userID, EpisodeID: episodeID}, nil
		}
		return nil, err
	}
	return progress, nil
}

// progressUpsertSQL 观看进度写入的唯一 SQL（契约 4.4）：UpsertProgress 与事务版写入共用，
// 禁止另写第二份进度规则。参数依次为 user_id、episode_id、position、watched(0/1)。
const progressUpsertSQL = `
		INSERT INTO watch_progress (user_id, episode_id, position, watched, updated_at)
		VALUES (?, ?, ?, ?, CURRENT_TIMESTAMP)
		ON CONFLICT(user_id, episode_id) DO UPDATE SET
			position = CASE
				WHEN excluded.position = 0 AND watch_progress.position > 0
				THEN watch_progress.position
				ELSE excluded.position
			END,
			watched = MAX(watch_progress.watched, excluded.watched),
			updated_at = excluded.updated_at
	`

// UpsertProgress 写入观看进度。watched 字段不可逆：一旦为 true，
// 后续上报 watched=false 不会降级。position=0 且已有正进度时保留原值，
// 避免播放器销毁瞬间的 0 哨兵覆盖断点；首次 INSERT 的 0 仍会写入。
func UpsertProgress(userID, episodeID int64, position int, watched bool) error {
	watchedValue := 0
	if watched {
		watchedValue = 1
	}
	_, err := DB.Exec(progressUpsertSQL, userID, episodeID, position, watchedValue)
	return err
}

func ListProgressByAnime(userID, animeID int64) ([]models.WatchProgress, error) {
	rows, err := DB.Query(`
		SELECT wp.id, wp.user_id, wp.episode_id, wp.position, wp.watched, wp.updated_at
		FROM watch_progress wp
		JOIN episodes e ON wp.episode_id = e.id
		WHERE wp.user_id = ? AND e.anime_id = ?
		ORDER BY e.ep_number ASC, e.id ASC
	`, userID, animeID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	progressList := make([]models.WatchProgress, 0)
	for rows.Next() {
		var progress models.WatchProgress
		if err := scanProgress(rows, &progress); err != nil {
			return nil, err
		}
		progressList = append(progressList, progress)
	}
	return progressList, rows.Err()
}

func CountWatchedByAnime(userID, animeID int64) (int, error) {
	var count int
	err := DB.QueryRow(`
		SELECT COUNT(*)
		FROM watch_progress wp
		JOIN episodes e ON wp.episode_id = e.id
		WHERE wp.user_id = ? AND e.anime_id = ? AND wp.watched = 1
	`, userID, animeID).Scan(&count)
	return count, err
}

func scanProgress(row scanner, progress *models.WatchProgress) error {
	var watched int
	if err := row.Scan(
		&progress.ID,
		&progress.UserID,
		&progress.EpisodeID,
		&progress.Position,
		&watched,
		&progress.UpdatedAt,
	); err != nil {
		return err
	}
	progress.Watched = watched != 0
	return nil
}

// continueWatchingSQL 继续观看单次聚合查询（契约 4.3 / §5.3），与 PickContinueEpisode 同规则：
//   - 对 episodes 按当前用户 LEFT JOIN watch_progress，用户条件放 ON，保留无记录的集；
//   - 按 anime_id 分组，HAVING 本用户至少一条记录；MAX(updated_at) 取全部集（含已看）；
//   - 先取未看且 position>0 的最小集号，缺省取含无记录在内未看的最小集号，无候选（全看完）的番过滤掉；
//   - 过滤后再按活跃时间降序、anime_id 降序截断 LIMIT，所以全看完的番不占配额；
//   - 回连目标集（episodes(anime_id, ep_number) 唯一）、番剧及当前用户在目标集上的进度，外层同序。
//
// 参数依次为 user_id（聚合）、limit、user_id（回连目标集进度）。
const continueWatchingSQL = `
	WITH activity AS (
		SELECT e.anime_id AS anime_id,
			MAX(wp.updated_at) AS last_updated,
			MIN(CASE WHEN wp.id IS NOT NULL AND wp.watched = 0 AND wp.position > 0 THEN e.ep_number END) AS resume_ep,
			MIN(CASE WHEN wp.id IS NULL OR wp.watched = 0 THEN e.ep_number END) AS unwatched_ep
		FROM episodes e
		LEFT JOIN watch_progress wp ON wp.episode_id = e.id AND wp.user_id = ?
		GROUP BY e.anime_id
		HAVING COUNT(wp.id) > 0
	),
	picked AS (
		SELECT anime_id, last_updated, COALESCE(resume_ep, unwatched_ep) AS target_ep
		FROM activity
		WHERE COALESCE(resume_ep, unwatched_ep) IS NOT NULL
		ORDER BY last_updated DESC, anime_id DESC
		LIMIT ?
	)
	SELECT a.id, a.title, a.title_cn, a.bangumi_id, a.cover, a.summary, a.ep_count, a.file_path, a.created_at,
		e.id, e.anime_id, e.ep_number, e.title, e.file_path, e.duration,
		COALESCE(wp.position, 0), COALESCE(wp.watched, 0),
		p.last_updated
	FROM picked p
	JOIN animes a ON a.id = p.anime_id
	JOIN episodes e ON e.anime_id = p.anime_id AND e.ep_number = p.target_ep
	LEFT JOIN watch_progress wp ON wp.episode_id = e.id AND wp.user_id = ?
	ORDER BY p.last_updated DESC, p.anime_id DESC
`

// ListContinueWatching 返回有进度的番剧，按该番 max(wp.updated_at) 降序（平局 anime_id 降序）。
// 每番按 PickContinueEpisode 同规则选继续播放的集；全看完或无本用户进度的番跳过。
// limit 夹紧为 1..50，非法默认 20；无结果返回空切片。
//
// 由 SQLite 一次聚合选完（continueWatchingSQL），不再逐番查询剧集与进度。
// LIMIT 在过滤掉全看完的番之后才截断，最近 N 部都看完、更早还有在看的仍能返回。
func ListContinueWatching(userID int64, limit int) ([]models.ContinueItem, error) {
	if limit < 1 {
		limit = 20
	} else if limit > 50 {
		limit = 50
	}

	rows, err := DB.Query(continueWatchingSQL, userID, limit, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	items := make([]models.ContinueItem, 0)
	for rows.Next() {
		var item models.ContinueItem
		var watched int
		var raw sql.NullString
		if err := rows.Scan(
			&item.Anime.ID, &item.Anime.Title, &item.Anime.TitleCn, &item.Anime.BangumiID,
			&item.Anime.Cover, &item.Anime.Summary, &item.Anime.EpCount, &item.Anime.FilePath, &item.Anime.CreatedAt,
			&item.Episode.ID, &item.Episode.AnimeID, &item.Episode.EpNumber, &item.Episode.Title,
			&item.Episode.FilePath, &item.Episode.Duration,
			&item.Position, &watched,
			&raw,
		); err != nil {
			return nil, err
		}
		item.Watched = watched != 0
		if raw.Valid {
			parsed, err := parseSQLiteDateTime(raw.String)
			if err != nil {
				return nil, err
			}
			item.UpdatedAt = parsed
		}
		items = append(items, item)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return items, nil
}

// PickContinueEpisode 与 Dart pickContinueEpisode 同序：先第一个
// !watched && position>0，再第一个 !watched，全看完返回 nil。
// episodes 必须已是 ListEpisodesByAnimeID 顺序，本函数不再排序。
func PickContinueEpisode(episodes []models.Episode, progress []models.WatchProgress) *models.Episode {
	byEpisode := make(map[int64]models.WatchProgress, len(progress))
	for _, item := range progress {
		byEpisode[item.EpisodeID] = item
	}
	for i := range episodes {
		item, ok := byEpisode[episodes[i].ID]
		if ok && !item.Watched && item.Position > 0 {
			episode := episodes[i]
			return &episode
		}
	}
	for i := range episodes {
		item, ok := byEpisode[episodes[i].ID]
		if !ok || !item.Watched {
			episode := episodes[i]
			return &episode
		}
	}
	return nil
}

func parseSQLiteDateTime(value string) (time.Time, error) {
	layouts := []string{
		"2006-01-02 15:04:05",
		time.RFC3339,
		"2006-01-02T15:04:05Z",
		"2006-01-02T15:04:05",
	}
	var lastErr error
	for _, layout := range layouts {
		parsed, err := time.ParseInLocation(layout, value, time.UTC)
		if err == nil {
			return parsed, nil
		}
		lastErr = err
	}
	return time.Time{}, lastErr
}
