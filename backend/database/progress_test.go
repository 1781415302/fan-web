package database

import (
	"database/sql"
	"fmt"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"fan-web/models"
)

func TestProgressDefaultUpsertAndUserIsolation(t *testing.T) {
	databasePath := filepath.Join(t.TempDir(), "progress-test.db")
	if err := Init(databasePath); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if DB != nil {
			_ = DB.Close()
		}
	})

	if _, err := DB.Exec(`INSERT INTO users (username, password, is_admin) VALUES (?, ?, ?)`, "user-one", "x", 0); err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec(`INSERT INTO users (username, password, is_admin) VALUES (?, ?, ?)`, "user-two", "x", 0); err != nil {
		t.Fatal(err)
	}
	userOne, err := GetUserByUsername("user-one")
	if err != nil {
		t.Fatal(err)
	}
	userTwo, err := GetUserByUsername("user-two")
	if err != nil {
		t.Fatal(err)
	}

	anime, err := CreateAnime(&models.Anime{Title: "Progress Anime", EpCount: 2})
	if err != nil {
		t.Fatal(err)
	}
	if err := SyncEpisodes(anime.ID, []models.Episode{
		{EpNumber: 1, FilePath: "episode-01.mp4"},
		{EpNumber: 2, FilePath: "episode-02.mp4"},
	}); err != nil {
		t.Fatal(err)
	}
	episodes, err := ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(episodes) != 2 {
		t.Fatalf("expected two episodes, got %d", len(episodes))
	}

	initial, err := GetProgress(userOne.ID, episodes[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if initial.Position != 0 || initial.Watched || initial.UserID != userOne.ID || initial.EpisodeID != episodes[0].ID {
		t.Fatalf("unexpected initial progress: %#v", initial)
	}

	if err := UpsertProgress(userOne.ID, episodes[0].ID, 120, false); err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(userOne.ID, episodes[0].ID, 300, true); err != nil {
		t.Fatal(err)
	}
	updated, err := GetProgress(userOne.ID, episodes[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if updated.Position != 300 || !updated.Watched {
		t.Fatalf("expected upserted progress, got %#v", updated)
	}

	otherUserProgress, err := GetProgress(userTwo.ID, episodes[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if otherUserProgress.Position != 0 || otherUserProgress.Watched {
		t.Fatalf("progress leaked between users: %#v", otherUserProgress)
	}

	progressList, err := ListProgressByAnime(userOne.ID, anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(progressList) != 1 || progressList[0].EpisodeID != episodes[0].ID {
		t.Fatalf("unexpected anime progress list: %#v", progressList)
	}
	count, err := CountWatchedByAnime(userOne.ID, anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	if count != 1 {
		t.Fatalf("expected one watched episode, got %d", count)
	}

	items, total, err := ListAnimes(1, 20, "", userOne.ID)
	if err != nil {
		t.Fatal(err)
	}
	if total != 1 || len(items) != 1 || items[0].WatchedCount != 1 {
		t.Fatalf("unexpected list progress for first user: total=%d items=%#v", total, items)
	}
	otherItems, _, err := ListAnimes(1, 20, "", userTwo.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(otherItems) != 1 || otherItems[0].WatchedCount != 0 {
		t.Fatalf("unexpected list progress for second user: %#v", otherItems)
	}
}

func TestWatchedIsIrreversible(t *testing.T) {
	databasePath := filepath.Join(t.TempDir(), "progress-irreversible-test.db")
	if err := Init(databasePath); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if DB != nil {
			_ = DB.Close()
		}
	})

	if _, err := DB.Exec(`INSERT INTO users (username, password, is_admin) VALUES (?, ?, ?)`, "irr-user", "x", 0); err != nil {
		t.Fatal(err)
	}
	user, err := GetUserByUsername("irr-user")
	if err != nil {
		t.Fatal(err)
	}
	anime, err := CreateAnime(&models.Anime{Title: "Irreversible Anime", EpCount: 1})
	if err != nil {
		t.Fatal(err)
	}
	if err := SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: "e01.mp4"}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	epID := episodes[0].ID

	// 无记录 -> 未看
	p, err := GetProgress(user.ID, epID)
	if err != nil {
		t.Fatal(err)
	}
	if p.Watched {
		t.Fatalf("expected unwatched for no record, got watched")
	}

	// 未看 -> 观看中
	if err := UpsertProgress(user.ID, epID, 60, false); err != nil {
		t.Fatal(err)
	}
	p, err = GetProgress(user.ID, epID)
	if err != nil {
		t.Fatal(err)
	}
	if p.Watched || p.Position != 60 {
		t.Fatalf("expected in-progress (pos=60, watched=false), got pos=%d watched=%v", p.Position, p.Watched)
	}

	// 观看中 -> 看完
	if err := UpsertProgress(user.ID, epID, 590, true); err != nil {
		t.Fatal(err)
	}
	p, err = GetProgress(user.ID, epID)
	if err != nil {
		t.Fatal(err)
	}
	if !p.Watched {
		t.Fatalf("expected watched after reporting true, got unwatched")
	}

	// 看完 -> position=0, watched=false 仍为看完，且不得用 0 覆盖已有正进度
	if err := UpsertProgress(user.ID, epID, 0, false); err != nil {
		t.Fatal(err)
	}
	p, err = GetProgress(user.ID, epID)
	if err != nil {
		t.Fatal(err)
	}
	if !p.Watched {
		t.Fatalf("watched should be irreversible after position=0 watched=false, got unwatched")
	}
	if p.Position != 590 {
		t.Fatalf("position=0 must not overwrite existing >0, got %d", p.Position)
	}

	// 看完 -> position>0, watched=false 仍为看完
	if err := UpsertProgress(user.ID, epID, 100, false); err != nil {
		t.Fatal(err)
	}
	p, err = GetProgress(user.ID, epID)
	if err != nil {
		t.Fatal(err)
	}
	if !p.Watched {
		t.Fatalf("watched should be irreversible after position=100 watched=false, got unwatched")
	}
	if p.Position != 100 {
		t.Fatalf("position should update to 100, got %d", p.Position)
	}

	// 看完 -> watched=true 仍为看完
	if err := UpsertProgress(user.ID, epID, 200, true); err != nil {
		t.Fatal(err)
	}
	p, err = GetProgress(user.ID, epID)
	if err != nil {
		t.Fatal(err)
	}
	if !p.Watched || p.Position != 200 {
		t.Fatalf("expected watched=true pos=200, got watched=%v pos=%d", p.Watched, p.Position)
	}
}

func TestUpsertProgressFirstInsertZero(t *testing.T) {
	databasePath := filepath.Join(t.TempDir(), "progress-insert-zero.db")
	if err := Init(databasePath); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if DB != nil {
			_ = DB.Close()
		}
	})
	if _, err := DB.Exec(`INSERT INTO users (username, password, is_admin) VALUES (?, ?, ?)`, "zero-user", "x", 0); err != nil {
		t.Fatal(err)
	}
	user, err := GetUserByUsername("zero-user")
	if err != nil {
		t.Fatal(err)
	}
	anime, err := CreateAnime(&models.Anime{Title: "Zero Insert", EpCount: 1})
	if err != nil {
		t.Fatal(err)
	}
	if err := SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: "e01.mp4"}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(user.ID, episodes[0].ID, 0, false); err != nil {
		t.Fatal(err)
	}
	p, err := GetProgress(user.ID, episodes[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if p.Position != 0 || p.Watched {
		t.Fatalf("first INSERT of 0 must persist, got %#v", p)
	}
}

func TestPickContinueEpisodeInProgressBeforeUnwatched(t *testing.T) {
	episodes := []models.Episode{
		{ID: 1, EpNumber: 1},
		{ID: 2, EpNumber: 2},
		{ID: 3, EpNumber: 3},
	}
	progress := []models.WatchProgress{
		{EpisodeID: 1, Watched: false, Position: 0},
		{EpisodeID: 2, Watched: false, Position: 50},
	}
	got := PickContinueEpisode(episodes, progress)
	if got == nil || got.ID != 2 {
		t.Fatalf("进行中应优先于未看，got %#v", got)
	}
}

func TestPickContinueEpisodeAllWatchedReturnsNil(t *testing.T) {
	episodes := []models.Episode{{ID: 1, EpNumber: 1}, {ID: 2, EpNumber: 2}}
	progress := []models.WatchProgress{
		{EpisodeID: 1, Watched: true, Position: 100},
		{EpisodeID: 2, Watched: true, Position: 200},
	}
	if got := PickContinueEpisode(episodes, progress); got != nil {
		t.Fatalf("全 watched 应返回 nil，got %#v", got)
	}
}

func TestListContinueWatchingOrdersByRecentActivityAndHonorsLimit(t *testing.T) {
	databasePath := filepath.Join(t.TempDir(), "continue-test.db")
	if err := Init(databasePath); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if DB != nil {
			_ = DB.Close()
			DB = nil
		}
	})
	if _, err := DB.Exec(`INSERT INTO users (username, password, is_admin) VALUES (?, ?, ?)`, "cw-user", "x", 0); err != nil {
		t.Fatal(err)
	}
	user, err := GetUserByUsername("cw-user")
	if err != nil {
		t.Fatal(err)
	}

	mustAnime := func(title, dir string) (int64, []models.Episode) {
		t.Helper()
		anime, err := CreateAnime(&models.Anime{Title: title, EpCount: 2, FilePath: dir})
		if err != nil {
			t.Fatal(err)
		}
		if err := SyncEpisodes(anime.ID, []models.Episode{
			{EpNumber: 1, FilePath: dir + "/01.mp4"},
			{EpNumber: 2, FilePath: dir + "/02.mp4"},
		}); err != nil {
			t.Fatal(err)
		}
		eps, err := ListEpisodesByAnimeID(anime.ID)
		if err != nil {
			t.Fatal(err)
		}
		return anime.ID, eps
	}
	oldID, oldEps := mustAnime("Old", "old")
	newID, newEps := mustAnime("New", "new")
	doneID, doneEps := mustAnime("Done", "done")
	_, extraEps := mustAnime("Extra", "extra")

	if err := UpsertProgress(user.ID, oldEps[1].ID, 30, false); err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(user.ID, newEps[0].ID, 10, false); err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(user.ID, doneEps[0].ID, 100, true); err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(user.ID, doneEps[1].ID, 100, true); err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(user.ID, extraEps[0].ID, 5, false); err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec(`UPDATE watch_progress SET updated_at = ? WHERE episode_id = ?`, "2026-01-01 00:00:00", oldEps[1].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec(`UPDATE watch_progress SET updated_at = ? WHERE episode_id = ?`, "2026-03-01 00:00:00", newEps[0].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec(`UPDATE watch_progress SET updated_at = ? WHERE episode_id IN (?, ?)`, "2026-02-01 00:00:00", doneEps[0].ID, doneEps[1].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec(`UPDATE watch_progress SET updated_at = ? WHERE episode_id = ?`, "2026-04-01 00:00:00", extraEps[0].ID); err != nil {
		t.Fatal(err)
	}

	items, err := ListContinueWatching(user.ID, 2)
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != 2 {
		t.Fatalf("limit=2 应截断为 2，got %d items=%#v", len(items), items)
	}
	if items[0].Anime.ID != extraEps[0].AnimeID || items[1].Anime.ID != newID {
		t.Fatalf("应按最近活动排序且跳过全看完，got anime IDs %d,%d want extra=%d new=%d (old=%d done=%d)",
			items[0].Anime.ID, items[1].Anime.ID, extraEps[0].AnimeID, newID, oldID, doneID)
	}
	if items[1].Episode.ID != newEps[0].ID || items[1].Position != 10 || items[1].Watched {
		t.Fatalf("New 番应续看 ep1 pos=10: %#v", items[1])
	}

	all, err := ListContinueWatching(user.ID, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(all) != 3 {
		t.Fatalf("全看完应跳过，期望 3 条（extra/new/old），got %d", len(all))
	}
	if all[2].Anime.ID != oldID || all[2].Episode.ID != oldEps[1].ID {
		t.Fatalf("最旧活动应为 Old 的进行中集，got %#v", all[2])
	}
}

// ---- FWC 继续观看单次聚合（§5.3 T3）：以原选择器 PickContinueEpisode 为对照 ----

// fwcLegacyListContinueWatching 是改造前 ListContinueWatching 的原样逐番算法，
// 只作对照基准：按活跃度取全部候选番，再逐番 ListEpisodesByAnimeID + ListProgressByAnime +
// PickContinueEpisode 选集，全看完跳过，凑满 limit 停止。
func fwcLegacyListContinueWatching(userID int64, limit int) ([]models.ContinueItem, error) {
	if limit < 1 {
		limit = 20
	} else if limit > 50 {
		limit = 50
	}
	rows, err := DB.Query(`
		SELECT a.id, a.title, a.title_cn, a.bangumi_id, a.cover, a.summary, a.ep_count, a.file_path, a.created_at,
			MAX(wp.updated_at)
		FROM animes a
		JOIN episodes e ON e.anime_id = a.id
		JOIN watch_progress wp ON wp.episode_id = e.id
		WHERE wp.user_id = ?
		GROUP BY a.id
		ORDER BY MAX(wp.updated_at) DESC, a.id DESC
	`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	type animeActivity struct {
		anime     models.Anime
		updatedAt time.Time
	}
	activities := make([]animeActivity, 0)
	for rows.Next() {
		var item animeActivity
		var raw sql.NullString
		if err := rows.Scan(
			&item.anime.ID, &item.anime.Title, &item.anime.TitleCn, &item.anime.BangumiID,
			&item.anime.Cover, &item.anime.Summary, &item.anime.EpCount, &item.anime.FilePath, &item.anime.CreatedAt,
			&raw,
		); err != nil {
			return nil, err
		}
		if raw.Valid {
			parsed, err := parseSQLiteDateTime(raw.String)
			if err != nil {
				return nil, err
			}
			item.updatedAt = parsed
		}
		activities = append(activities, item)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}

	items := make([]models.ContinueItem, 0)
	for _, activity := range activities {
		if len(items) >= limit {
			break
		}
		episodes, err := ListEpisodesByAnimeID(activity.anime.ID)
		if err != nil {
			return nil, err
		}
		progressList, err := ListProgressByAnime(userID, activity.anime.ID)
		if err != nil {
			return nil, err
		}
		picked := PickContinueEpisode(episodes, progressList)
		if picked == nil {
			continue
		}
		position := 0
		watched := false
		for _, progress := range progressList {
			if progress.EpisodeID == picked.ID {
				position = progress.Position
				watched = progress.Watched
				break
			}
		}
		items = append(items, models.ContinueItem{
			Anime:     activity.anime,
			Episode:   *picked,
			Position:  position,
			Watched:   watched,
			UpdatedAt: activity.updatedAt,
		})
	}
	return items, nil
}

func fwcOpenDB(tb testing.TB, name string) {
	tb.Helper()
	if err := Init(filepath.Join(tb.TempDir(), name)); err != nil {
		tb.Fatal(err)
	}
	tb.Cleanup(func() {
		if DB != nil {
			_ = DB.Close()
			DB = nil
		}
	})
}

func fwcUser(tb testing.TB, username string) int64 {
	tb.Helper()
	result, err := DB.Exec(`INSERT INTO users (username, password, is_admin) VALUES (?, ?, ?)`, username, "x", 0)
	if err != nil {
		tb.Fatal(err)
	}
	id, err := result.LastInsertId()
	if err != nil {
		tb.Fatal(err)
	}
	return id
}

// fwcAnime 建一部番并按给定集号同步剧集，返回番 ID 与 集号→剧集 ID。
func fwcAnime(tb testing.TB, title string, epCount int, epNumbers ...int) (int64, map[int]int64) {
	tb.Helper()
	anime, err := CreateAnime(&models.Anime{Title: title, EpCount: epCount, FilePath: title})
	if err != nil {
		tb.Fatal(err)
	}
	episodes := make([]models.Episode, 0, len(epNumbers))
	for _, number := range epNumbers {
		episodes = append(episodes, models.Episode{EpNumber: number, FilePath: fmt.Sprintf("%s/%02d.mp4", title, number)})
	}
	if err := SyncEpisodes(anime.ID, episodes); err != nil {
		tb.Fatal(err)
	}
	stored, err := ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		tb.Fatal(err)
	}
	ids := make(map[int]int64, len(stored))
	for _, episode := range stored {
		ids[episode.EpNumber] = episode.ID
	}
	return anime.ID, ids
}

// fwcProgress 直接写一条进度（updatedAt 为空串表示 NULL），便于精确控制时间与平局。
func fwcProgress(tb testing.TB, userID, episodeID int64, position int, watched bool, updatedAt string) {
	tb.Helper()
	watchedValue := 0
	if watched {
		watchedValue = 1
	}
	var at any
	if updatedAt != "" {
		at = updatedAt
	}
	if _, err := DB.Exec(
		`INSERT INTO watch_progress (user_id, episode_id, position, watched, updated_at) VALUES (?, ?, ?, ?, ?)`,
		userID, episodeID, position, watchedValue, at,
	); err != nil {
		tb.Fatal(err)
	}
}

func fwcIDs(items []models.ContinueItem) []string {
	out := make([]string, 0, len(items))
	for _, item := range items {
		out = append(out, fmt.Sprintf("a%d/e%d/p%d/w%v", item.Anime.ID, item.Episode.ID, item.Position, item.Watched))
	}
	return out
}

// fwcAssertMatchesLegacy 新聚合与原选择器算法逐项（番、集、进度、时间、整条 DTO）一致。
func fwcAssertMatchesLegacy(tb testing.TB, userID int64, limit int) []models.ContinueItem {
	tb.Helper()
	got, err := ListContinueWatching(userID, limit)
	if err != nil {
		tb.Fatal(err)
	}
	want, err := fwcLegacyListContinueWatching(userID, limit)
	if err != nil {
		tb.Fatal(err)
	}
	if got == nil {
		tb.Fatalf("limit=%d 结果不得为 nil，空结果应为 []", limit)
	}
	if !reflect.DeepEqual(got, want) {
		tb.Fatalf("limit=%d 聚合结果与原选择器不一致\n got=%v\nwant=%v", limit, fwcIDs(got), fwcIDs(want))
	}
	return got
}

// 契约 4.3 例：1 未开始、2 在 40 秒、3 已看 → 选 2；2 也已看 → 选 1。
func TestFWCContractExample(t *testing.T) {
	fwcOpenDB(t, "fwc-example.db")
	userID := fwcUser(t, "fwc-example")
	noRecordID, noRecord := fwcAnime(t, "NoRecordFirst", 3, 1, 2, 3)
	zeroRecordID, zeroRecord := fwcAnime(t, "ZeroRecordFirst", 3, 1, 2, 3)

	// 1 未开始（无记录）
	fwcProgress(t, userID, noRecord[2], 40, false, "2026-01-02 00:00:00")
	fwcProgress(t, userID, noRecord[3], 100, true, "2026-01-02 00:00:00")
	// 1 未开始（零秒记录）
	fwcProgress(t, userID, zeroRecord[1], 0, false, "2026-01-01 00:00:00")
	fwcProgress(t, userID, zeroRecord[2], 40, false, "2026-01-01 00:00:00")
	fwcProgress(t, userID, zeroRecord[3], 100, true, "2026-01-01 00:00:00")

	items := fwcAssertMatchesLegacy(t, userID, 20)
	if len(items) != 2 || items[0].Anime.ID != noRecordID || items[1].Anime.ID != zeroRecordID {
		t.Fatalf("期望 NoRecordFirst、ZeroRecordFirst 两条，got %v", fwcIDs(items))
	}
	if items[0].Episode.ID != noRecord[2] || items[0].Position != 40 || items[0].Watched {
		t.Fatalf("1 未开始、2 在 40 秒、3 已看应选 2：%#v", items[0])
	}
	if items[1].Episode.ID != zeroRecord[2] || items[1].Position != 40 || items[1].Watched {
		t.Fatalf("1 零秒、2 在 40 秒、3 已看应选 2：%#v", items[1])
	}

	// 2 也已看（更新时间同步刷新，NoRecordFirst 先写所以排在后面）。
	if err := UpsertProgress(userID, noRecord[2], 50, true); err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(userID, zeroRecord[2], 50, true); err != nil {
		t.Fatal(err)
	}
	items = fwcAssertMatchesLegacy(t, userID, 20)
	if len(items) != 2 {
		t.Fatalf("期望 2 条，got %v", fwcIDs(items))
	}
	wantEpisode := map[int64]int64{noRecordID: noRecord[1], zeroRecordID: zeroRecord[1]}
	for _, item := range items {
		if item.Episode.ID != wantEpisode[item.Anime.ID] || item.Episode.EpNumber != 1 || item.Position != 0 || item.Watched {
			t.Fatalf("2 也已看应回到 1，且位置 0、未看：%#v", item)
		}
	}
}

// 缺行、零秒、全看完、跨用户、平局、未知话数逐一与原选择器对照。
func TestFWCContinueMatchesPicker(t *testing.T) {
	fwcOpenDB(t, "fwc-picker.db")
	userID := fwcUser(t, "fwc-picker")
	otherID := fwcUser(t, "fwc-other")

	// 缺行：只有第 3 集有记录（在看），1、2 无记录 → 选在看的 3。
	gapID, gap := fwcAnime(t, "Gap", 4, 1, 2, 3, 4)
	fwcProgress(t, userID, gap[3], 75, false, "2026-02-01 00:00:00")
	// 缺行 + 已看：1 已看，2 无记录，3 零秒 → 选含无记录在内未看的最小集 2，位置 0。
	holeID, hole := fwcAnime(t, "Hole", 3, 1, 2, 3)
	fwcProgress(t, userID, hole[1], 100, true, "2026-02-02 00:00:00")
	fwcProgress(t, userID, hole[3], 0, false, "2026-02-02 00:00:00")
	// 零秒：只有零秒记录 → 选最小未看集 1，位置 0 且 Watched=false。
	zeroID, zero := fwcAnime(t, "Zero", 2, 1, 2)
	fwcProgress(t, userID, zero[1], 0, false, "2026-02-03 00:00:00")
	// 全看完：最新活跃但跳过。
	doneID, done := fwcAnime(t, "Done", 2, 1, 2)
	fwcProgress(t, userID, done[1], 100, true, "2026-12-01 00:00:00")
	fwcProgress(t, userID, done[2], 100, true, "2026-12-01 00:00:00")
	// 已看集更新时间更晚：MAX(updated_at) 取全部集含已看。
	recentWatchedID, recentWatched := fwcAnime(t, "RecentWatched", 3, 1, 2, 3)
	fwcProgress(t, userID, recentWatched[1], 100, true, "2026-06-01 00:00:00")
	fwcProgress(t, userID, recentWatched[2], 20, false, "2026-01-15 00:00:00")
	// 跨用户：只有他人进度的番不出现；他人在本用户目标集上的进度不泄漏。
	otherOnlyID, otherOnly := fwcAnime(t, "OtherOnly", 2, 1, 2)
	fwcProgress(t, otherID, otherOnly[1], 30, false, "2026-11-01 00:00:00")
	sharedID, shared := fwcAnime(t, "Shared", 2, 1, 2)
	fwcProgress(t, userID, shared[1], 100, true, "2026-02-04 00:00:00")
	fwcProgress(t, otherID, shared[2], 999, false, "2026-11-02 00:00:00")
	fwcProgress(t, otherID, shared[1], 0, false, "2026-11-02 00:00:00")
	// 平局：两部番活跃时间相同 → anime_id 降序。
	tieAID, tieA := fwcAnime(t, "TieA", 1, 1)
	tieBID, tieB := fwcAnime(t, "TieB", 1, 1)
	fwcProgress(t, userID, tieA[1], 10, false, "2026-03-01 00:00:00")
	fwcProgress(t, userID, tieB[1], 10, false, "2026-03-01 00:00:00")
	// 未知话数：ep_count=0、集号不连续且乱序入库 → 按集号数值顺序选。
	unknownID, unknown := fwcAnime(t, "Unknown", 0, 12, 3, 100)
	fwcProgress(t, userID, unknown[100], 5, false, "2026-01-10 00:00:00")
	fwcProgress(t, userID, unknown[12], 8, false, "2026-01-10 00:00:00")
	unknownFreshID, unknownFresh := fwcAnime(t, "UnknownFresh", 0, 12, 3, 100)
	fwcProgress(t, userID, unknownFresh[100], 0, false, "2026-01-09 00:00:00")
	fwcProgress(t, userID, unknownFresh[3], 100, true, "2026-01-09 00:00:00")
	items := fwcAssertMatchesLegacy(t, userID, 50)
	type expect struct {
		animeID   int64
		episodeID int64
		position  int
	}
	want := []expect{
		{recentWatchedID, recentWatched[2], 20},
		{tieBID, tieB[1], 10},
		{tieAID, tieA[1], 10},
		{sharedID, shared[2], 0},
		{zeroID, zero[1], 0},
		{holeID, hole[2], 0},
		{gapID, gap[3], 75},
		{unknownID, unknown[12], 8},
		{unknownFreshID, unknownFresh[12], 0},
	}
	if len(items) != len(want) {
		t.Fatalf("期望 %d 条，got %v", len(want), fwcIDs(items))
	}
	for i, w := range want {
		item := items[i]
		if item.Anime.ID != w.animeID || item.Episode.ID != w.episodeID || item.Position != w.position || item.Watched {
			t.Fatalf("第 %d 条期望 a%d/e%d/p%d，got %v", i, w.animeID, w.episodeID, w.position, fwcIDs(items))
		}
		if item.Episode.AnimeID != item.Anime.ID {
			t.Fatalf("目标集必须属于该番：%#v", item)
		}
	}
	for _, item := range items {
		if item.Anime.ID == doneID || item.Anime.ID == otherOnlyID {
			t.Fatalf("全看完/仅他人进度的番不应出现：%v", fwcIDs(items))
		}
	}
	if got := items[0].UpdatedAt; !got.Equal(time.Date(2026, 6, 1, 0, 0, 0, 0, time.UTC)) {
		t.Fatalf("MAX(updated_at) 应含已看集，got %v", got)
	}

	// 另一用户视角：只看到自己的进度。
	otherItems := fwcAssertMatchesLegacy(t, otherID, 50)
	if len(otherItems) != 2 || otherItems[0].Anime.ID != sharedID || otherItems[0].Episode.ID != shared[2] ||
		otherItems[0].Position != 999 || otherItems[1].Anime.ID != otherOnlyID || otherItems[1].Position != 30 {
		t.Fatalf("他人视角应为 Shared ep2 pos999、OtherOnly ep1 pos30，got %v", fwcIDs(otherItems))
	}

	// 无本用户进度：返回空切片而非 nil。
	strangerID := fwcUser(t, "fwc-stranger")
	empty := fwcAssertMatchesLegacy(t, strangerID, 20)
	if len(empty) != 0 {
		t.Fatalf("无进度用户应返回 []，got %v", fwcIDs(empty))
	}
}

// 空时间：updated_at 为 NULL 的进度沿用 NullString，UpdatedAt 取零值并排在最后。
// 原逐番算法在 ListProgressByAnime 扫描 NULL 时间会报错，此场景只断言新聚合。
func TestFWCContinueNullUpdatedAt(t *testing.T) {
	fwcOpenDB(t, "fwc-null-time.db")
	userID := fwcUser(t, "fwc-null-time")
	datedID, dated := fwcAnime(t, "Dated", 2, 1, 2)
	fwcProgress(t, userID, dated[1], 30, false, "2026-01-01 00:00:00")
	nullTimeID, nullTime := fwcAnime(t, "NullTime", 2, 1, 2)
	fwcProgress(t, userID, nullTime[1], 100, true, "")
	fwcProgress(t, userID, nullTime[2], 12, false, "")

	items, err := ListContinueWatching(userID, 20)
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != 2 || items[0].Anime.ID != datedID || items[1].Anime.ID != nullTimeID {
		t.Fatalf("期望 Dated、NullTime 两条，got %v", fwcIDs(items))
	}
	if !items[1].UpdatedAt.IsZero() || items[1].Episode.ID != nullTime[2] || items[1].Position != 12 || items[1].Watched {
		t.Fatalf("空时间应取零值且续看第 2 集 pos=12：%#v", items[1])
	}
	if !items[0].UpdatedAt.Equal(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)) {
		t.Fatalf("Dated 时间解析错误：%v", items[0].UpdatedAt)
	}
}

// limit 边界：<1 取 20，>50 取 50；全看完的番即使更新更晚也不占配额。
func TestFWCContinueLimitBounds(t *testing.T) {
	fwcOpenDB(t, "fwc-limit.db")
	userID := fwcUser(t, "fwc-limit")
	base := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	for i := 0; i < 60; i++ {
		_, eps := fwcAnime(t, fmt.Sprintf("InProgress%02d", i), 2, 1, 2)
		fwcProgress(t, userID, eps[1], 10+i, false, base.Add(time.Duration(i)*time.Hour).Format("2006-01-02 15:04:05"))
	}
	// 最近活跃的 5 部全看完：SQL 若先截断再过滤，limit=1 会得到空。
	for i := 0; i < 5; i++ {
		_, eps := fwcAnime(t, fmt.Sprintf("Done%02d", i), 1, 1)
		fwcProgress(t, userID, eps[1], 100, true, base.AddDate(0, 6, i).Format("2006-01-02 15:04:05"))
	}
	cases := []struct {
		limit int
		want  int
	}{{-5, 20}, {0, 20}, {1, 1}, {20, 20}, {50, 50}, {51, 50}, {1000, 50}}
	for _, tc := range cases {
		items := fwcAssertMatchesLegacy(t, userID, tc.limit)
		if len(items) != tc.want {
			t.Fatalf("limit=%d 期望 %d 条，got %d", tc.limit, tc.want, len(items))
		}
		if items[0].Position != 69 {
			t.Fatalf("limit=%d 首条应为最近在看的番（pos=69），got %#v", tc.limit, items[0])
		}
	}
}

// fwcSeedBenchmark 按 §5.3 固定规模建库：1000 部×12 集，980 部已看完，其余 20 部第 2 集在看（第 1 集已看）。
func fwcSeedBenchmark(tb testing.TB) int64 {
	tb.Helper()
	fwcOpenDB(tb, "fwc-bench.db")
	userID := fwcUser(tb, "fwc-bench")
	tx, err := DB.Begin()
	if err != nil {
		tb.Fatal(err)
	}
	defer func() { _ = tx.Rollback() }()
	base := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	for i := 0; i < 1000; i++ {
		result, err := tx.Exec(
			`INSERT INTO animes (title, title_cn, bangumi_id, cover, summary, ep_count, file_path) VALUES (?, '', 0, '', '', 12, ?)`,
			fmt.Sprintf("Bench%04d", i), fmt.Sprintf("bench/%04d", i),
		)
		if err != nil {
			tb.Fatal(err)
		}
		animeID, err := result.LastInsertId()
		if err != nil {
			tb.Fatal(err)
		}
		inProgress := i%50 == 0 // 0,50,...,950 共 20 部在看，均匀散布在活跃时间里
		for ep := 1; ep <= 12; ep++ {
			result, err := tx.Exec(
				`INSERT INTO episodes (anime_id, ep_number, title, file_path, duration) VALUES (?, ?, '', ?, 0)`,
				animeID, ep, fmt.Sprintf("bench/%04d/%02d.mp4", i, ep),
			)
			if err != nil {
				tb.Fatal(err)
			}
			episodeID, err := result.LastInsertId()
			if err != nil {
				tb.Fatal(err)
			}
			at := base.Add(time.Duration(i*12+ep) * time.Minute).Format("2006-01-02 15:04:05")
			switch {
			case !inProgress || ep == 1:
				_, err = tx.Exec(`INSERT INTO watch_progress (user_id, episode_id, position, watched, updated_at) VALUES (?, ?, 1400, 1, ?)`, userID, episodeID, at)
			case ep == 2:
				_, err = tx.Exec(`INSERT INTO watch_progress (user_id, episode_id, position, watched, updated_at) VALUES (?, ?, 300, 0, ?)`, userID, episodeID, at)
			}
			if err != nil {
				tb.Fatal(err)
			}
		}
	}
	if err := tx.Commit(); err != nil {
		tb.Fatal(err)
	}
	return userID
}

func fwcAssertBenchmarkResult(tb testing.TB, items []models.ContinueItem) {
	tb.Helper()
	if len(items) != 20 {
		tb.Fatalf("基准数据应恰好 20 部在看，got %d", len(items))
	}
	for _, item := range items {
		if item.Episode.EpNumber != 2 || item.Position != 300 || item.Watched {
			tb.Fatalf("在看番应续看第 2 集 pos=300：%#v", item)
		}
	}
}

// 基准规模下新聚合与原选择器逐 ID 一致。
func TestFWCContinueBenchmarkFixtureParity(t *testing.T) {
	userID := fwcSeedBenchmark(t)
	fwcAssertBenchmarkResult(t, fwcAssertMatchesLegacy(t, userID, 50))
}

// BenchmarkFWContinue 分别报告原逐番算法（legacy）与单次聚合（aggregate），计时前逐 ID 校验一致。
// 只报告耗时，不按固定毫秒判定通过。
func BenchmarkFWContinue(b *testing.B) {
	userID := fwcSeedBenchmark(b)
	fwcAssertBenchmarkResult(b, fwcAssertMatchesLegacy(b, userID, 50))

	b.Run("legacy", func(b *testing.B) {
		b.ReportAllocs()
		for i := 0; i < b.N; i++ {
			items, err := fwcLegacyListContinueWatching(userID, 50)
			if err != nil {
				b.Fatal(err)
			}
			if len(items) != 20 {
				b.Fatalf("legacy got %d", len(items))
			}
		}
	})
	b.Run("aggregate", func(b *testing.B) {
		b.ReportAllocs()
		for i := 0; i < b.N; i++ {
			items, err := ListContinueWatching(userID, 50)
			if err != nil {
				b.Fatal(err)
			}
			if len(items) != 20 {
				b.Fatalf("aggregate got %d", len(items))
			}
		}
	})
}
