package database

import (
	"fmt"
	"path/filepath"
	"sync"
	"testing"

	"fan-web/models"
)

// fwgSetupDB 初始化临时库并建两个普通用户。
func fwgSetupDB(t *testing.T) (int64, int64) {
	t.Helper()
	if err := Init(filepath.Join(t.TempDir(), "sync-queue-test.db")); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if DB != nil {
			_ = DB.Close()
		}
	})
	ids := make([]int64, 0, 2)
	for _, name := range []string{"fwg-one", "fwg-two"} {
		if _, err := DB.Exec(`INSERT INTO users (username, password, is_admin) VALUES (?, ?, ?)`, name, "x", 0); err != nil {
			t.Fatal(err)
		}
		user, err := GetUserByUsername(name)
		if err != nil {
			t.Fatal(err)
		}
		ids = append(ids, user.ID)
	}
	return ids[0], ids[1]
}

func fwgSeedAnime(t *testing.T, bangumiID, count int) (*models.Anime, []models.Episode) {
	t.Helper()
	anime, err := CreateAnime(&models.Anime{Title: fmt.Sprintf("FWG %d", bangumiID), BangumiID: bangumiID, EpCount: count})
	if err != nil {
		t.Fatal(err)
	}
	episodes := make([]models.Episode, count)
	for i := range episodes {
		episodes[i] = models.Episode{EpNumber: i + 1, FilePath: fmt.Sprintf("fwg-%d-%03d.mp4", bangumiID, i+1)}
	}
	if err := SyncEpisodes(anime.ID, episodes); err != nil {
		t.Fatal(err)
	}
	listed, err := ListEpisodesByAnimeID(anime.ID)
	if err != nil || len(listed) != count {
		t.Fatalf("seed episodes: %v len=%d", err, len(listed))
	}
	return anime, listed
}

func fwgQueueIDs(t *testing.T, userID int64) []int64 {
	t.Helper()
	rows, err := DB.Query("SELECT id FROM bangumi_sync_outbox WHERE user_id = ? ORDER BY id", userID)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	ids := make([]int64, 0)
	for rows.Next() {
		var id int64
		if err := rows.Scan(&id); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
	}
	return ids
}

func fwgUserTasks(t *testing.T, userID int64) []SyncTask {
	t.Helper()
	high, err := SyncHighWater()
	if err != nil {
		t.Fatal(err)
	}
	all, err := ListSyncTasks(0, high, 500)
	if err != nil {
		t.Fatal(err)
	}
	out := make([]SyncTask, 0)
	for _, task := range all {
		if task.UserID == userID {
			out = append(out, task)
		}
	}
	return out
}

func TestFWGSaveReportedProgressEnqueuesInSameTransaction(t *testing.T) {
	userID, otherID := fwgSetupDB(t)
	_, eps := fwgSeedAnime(t, 501, 3)
	noMap, err := CreateAnime(&models.Anime{Title: "FWG no map", EpCount: 1})
	if err != nil {
		t.Fatal(err)
	}
	if err := SyncEpisodes(noMap.ID, []models.Episode{{EpNumber: 1, FilePath: "nomap.mp4"}}); err != nil {
		t.Fatal(err)
	}
	noMapEps, _ := ListEpisodesByAnimeID(noMap.ID)

	// 无绑定：只写进度，不入队、不唤醒。
	wake, err := SaveReportedProgress(otherID, eps[0].ID, 40, true)
	if err != nil || wake {
		t.Fatalf("unbound report wake=%v err=%v", wake, err)
	}
	if p, _ := GetProgress(otherID, eps[0].ID); !p.Watched || p.Position != 40 {
		t.Fatalf("unbound progress not saved: %#v", p)
	}
	if ids := fwgQueueIDs(t, otherID); len(ids) != 0 {
		t.Fatalf("unbound user must not enqueue, got %v", ids)
	}

	if err := BindAndSeed(userID, "pat"); err != nil {
		t.Fatal(err)
	}
	// watched=false 不入队。
	if wake, err := SaveReportedProgress(userID, eps[0].ID, 12, false); err != nil || wake {
		t.Fatalf("unwatched report wake=%v err=%v", wake, err)
	}
	// watched=true 且有绑定、正条目：入队并唤醒；重复上报去重且不再唤醒。
	if wake, err := SaveReportedProgress(userID, eps[0].ID, 0, true); err != nil || !wake {
		t.Fatalf("watched report wake=%v err=%v", wake, err)
	}
	if wake, err := SaveReportedProgress(userID, eps[0].ID, 0, true); err != nil || wake {
		t.Fatalf("duplicate report wake=%v err=%v", wake, err)
	}
	// 0 哨兵保正断点（与 UpsertProgress 共用 progressUpsertSQL）。
	if p, _ := GetProgress(userID, eps[0].ID); !p.Watched || p.Position != 12 {
		t.Fatalf("sentinel must keep breakpoint: %#v", p)
	}
	// 无映射番剧不入队。
	if wake, err := SaveReportedProgress(userID, noMapEps[0].ID, 5, true); err != nil || wake {
		t.Fatalf("unmapped report wake=%v err=%v", wake, err)
	}
	tasks := fwgUserTasks(t, userID)
	if len(tasks) != 1 || tasks[0].EpisodeID != eps[0].ID || tasks[0].BangumiID != 501 || tasks[0].EpNumber != 1 || tasks[0].AnimeID != eps[0].AnimeID {
		t.Fatalf("queue = %#v", tasks)
	}
}

func TestFWGSaveReportedProgressRollsBackWhenEnqueueFails(t *testing.T) {
	userID, _ := fwgSetupDB(t)
	_, eps := fwgSeedAnime(t, 502, 1)
	if err := BindAndSeed(userID, "pat"); err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec(`CREATE TRIGGER fwg_fail_outbox BEFORE INSERT ON bangumi_sync_outbox BEGIN SELECT RAISE(ABORT, 'fwg injected'); END`); err != nil {
		t.Fatal(err)
	}
	if _, err := SaveReportedProgress(userID, eps[0].ID, 33, true); err == nil {
		t.Fatal("enqueue failure must fail the whole save")
	}
	p, err := GetProgress(userID, eps[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if p.Watched || p.Position != 0 || p.ID != 0 {
		t.Fatalf("progress must roll back with the queue, got %#v", p)
	}
}

func TestFWGSaveReportedProgressMissingEpisodeFails(t *testing.T) {
	userID, _ := fwgSetupDB(t)
	if _, err := SaveReportedProgress(userID, 987654, 1, true); err == nil {
		t.Fatal("FK violation must surface as error")
	}
}

func TestFWGBindAndSeedRebuildsQueueAtomically(t *testing.T) {
	userID, otherID := fwgSetupDB(t)
	_, eps := fwgSeedAnime(t, 503, 3)
	for _, ep := range eps[:2] {
		if err := UpsertProgress(userID, ep.ID, 10, true); err != nil {
			t.Fatal(err)
		}
	}
	if err := UpsertProgress(userID, eps[2].ID, 10, false); err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(otherID, eps[0].ID, 10, true); err != nil {
		t.Fatal(err)
	}
	if err := BindAndSeed(otherID, "other"); err != nil {
		t.Fatal(err)
	}
	if err := BindAndSeed(userID, "pat"); err != nil {
		t.Fatal(err)
	}
	first := fwgQueueIDs(t, userID)
	if len(first) != 2 {
		t.Fatalf("seed should enqueue the 2 watched episodes, got %v", first)
	}
	// 相同 PAT 重新绑定仍重建队列 ID。
	if err := BindAndSeed(userID, "pat"); err != nil {
		t.Fatal(err)
	}
	second := fwgQueueIDs(t, userID)
	if len(second) != 2 || second[0] <= first[1] {
		t.Fatalf("same PAT rebind must rebuild IDs: first=%v second=%v", first, second)
	}
	if ids := fwgQueueIDs(t, otherID); len(ids) != 1 {
		t.Fatalf("other user's queue must be untouched, got %v", ids)
	}

	// 事务中途失败：绑定与旧队列都保持原样，不留半套。
	if _, err := DB.Exec(`CREATE TRIGGER fwg_fail_seed BEFORE INSERT ON bangumi_sync_outbox BEGIN SELECT RAISE(ABORT, 'fwg injected'); END`); err != nil {
		t.Fatal(err)
	}
	if err := BindAndSeed(userID, "next-pat"); err == nil {
		t.Fatal("injected failure must surface")
	}
	token, ok, err := GetBangumiToken(userID)
	if err != nil || !ok || token != "pat" {
		t.Fatalf("binding must roll back, token=%q ok=%v err=%v", token, ok, err)
	}
	if after := fwgQueueIDs(t, userID); len(after) != 2 || after[0] != second[0] || after[1] != second[1] {
		t.Fatalf("queue must roll back, before=%v after=%v", second, after)
	}
}

func TestFWGUnbindIfCurrentOnlyMatchesCurrentBinding(t *testing.T) {
	userID, otherID := fwgSetupDB(t)
	_, eps := fwgSeedAnime(t, 504, 1)
	if err := UpsertProgress(userID, eps[0].ID, 1, true); err != nil {
		t.Fatal(err)
	}
	if err := BindAndSeed(userID, "pat"); err != nil {
		t.Fatal(err)
	}
	// 失配 PAT 与空串都不能匹配已绑定用户。
	for _, expected := range []string{"other-pat", ""} {
		cleared, err := UnbindIfCurrent(userID, expected)
		if err != nil || cleared {
			t.Fatalf("expected=%q must not match bound user, cleared=%v err=%v", expected, cleared, err)
		}
	}
	if token, ok, _ := GetBangumiToken(userID); !ok || token != "pat" {
		t.Fatal("mismatch must keep binding")
	}
	if ids := fwgQueueIDs(t, userID); len(ids) != 1 {
		t.Fatalf("mismatch must keep queue, got %v", ids)
	}
	cleared, err := UnbindIfCurrent(userID, "pat")
	if err != nil || !cleared {
		t.Fatalf("current PAT should unbind, cleared=%v err=%v", cleared, err)
	}
	if _, ok, _ := GetBangumiToken(userID); ok {
		t.Fatal("binding should be cleared")
	}
	if ids := fwgQueueIDs(t, userID); len(ids) != 0 {
		t.Fatalf("queue should be cleared, got %v", ids)
	}
	// 行已消失：非空 PAT 不命中（由调用方判定幂等）。
	if cleared, err := UnbindIfCurrent(userID, "pat"); err != nil || cleared {
		t.Fatalf("vanished binding must not report cleared, cleared=%v err=%v", cleared, err)
	}
	// 空串专指清无绑定遗留。
	if err := EnqueueBangumiOutbox(otherID, eps[0].ID); err != nil {
		t.Fatal(err)
	}
	if cleared, err := UnbindIfCurrent(otherID, ""); err != nil || !cleared {
		t.Fatalf("empty token should clear orphan rows, cleared=%v err=%v", cleared, err)
	}
	if ids := fwgQueueIDs(t, otherID); len(ids) != 0 {
		t.Fatalf("orphan rows should be cleared, got %v", ids)
	}
}

func TestFWGListSyncTasksPagingBoundaries(t *testing.T) {
	userID, _ := fwgSetupDB(t)
	if high, err := SyncHighWater(); err != nil || high != 0 {
		t.Fatalf("empty table high water = %d err=%v", high, err)
	}
	_, eps := fwgSeedAnime(t, 505, 501)
	if err := BindAndSeed(userID, "pat"); err != nil {
		t.Fatal(err)
	}
	for _, ep := range eps {
		if _, err := SaveReportedProgress(userID, ep.ID, 1, true); err != nil {
			t.Fatal(err)
		}
	}
	high, err := SyncHighWater()
	if err != nil {
		t.Fatal(err)
	}
	page1, err := ListSyncTasks(0, high, 500)
	if err != nil || len(page1) != 500 {
		t.Fatalf("page1 len=%d err=%v", len(page1), err)
	}
	for i := 1; i < len(page1); i++ {
		if page1[i].ID <= page1[i-1].ID {
			t.Fatal("tasks must be ascending by ID")
		}
	}
	page2, err := ListSyncTasks(page1[499].ID, high, 500)
	if err != nil || len(page2) != 1 || page2[0].ID != high || page2[0].EpNumber != 501 {
		t.Fatalf("page2 = %#v err=%v", page2, err)
	}
	if empty, err := ListSyncTasks(high, high, 500); err != nil || empty == nil || len(empty) != 0 {
		t.Fatalf("(high, high] should be empty slice, got %#v err=%v", empty, err)
	}
	// (after, through]：through 是闭区间上界。
	window, err := ListSyncTasks(page1[9].ID, page1[11].ID, 500)
	if err != nil || len(window) != 2 || window[0].ID != page1[10].ID || window[1].ID != page1[11].ID {
		t.Fatalf("window = %#v err=%v", window, err)
	}
	// limit 夹紧到 1..500。
	if got, _ := ListSyncTasks(0, high, 0); len(got) != 1 {
		t.Fatalf("limit<1 clamps to 1, got %d", len(got))
	}
	if got, _ := ListSyncTasks(0, high, 10000); len(got) != 500 {
		t.Fatalf("limit>500 clamps to 500, got %d", len(got))
	}
}

func TestFWGCurrentAndAckSyncTasksAreConditional(t *testing.T) {
	userID, otherID := fwgSetupDB(t)
	anime, eps := fwgSeedAnime(t, 506, 3)
	if err := BindAndSeed(userID, "pat"); err != nil {
		t.Fatal(err)
	}
	if err := BindAndSeed(otherID, "other"); err != nil {
		t.Fatal(err)
	}
	for _, ep := range eps {
		if _, err := SaveReportedProgress(userID, ep.ID, 1, true); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := SaveReportedProgress(otherID, eps[0].ID, 1, true); err != nil {
		t.Fatal(err)
	}
	tasks := fwgUserTasks(t, userID)
	foreign := fwgUserTasks(t, otherID)
	if len(tasks) != 3 || len(foreign) != 1 {
		t.Fatalf("tasks=%#v foreign=%#v", tasks, foreign)
	}

	if got, err := CurrentSyncTasks(userID, "pat", nil); err != nil || got == nil || len(got) != 0 {
		t.Fatalf("empty input should return empty slice, got %#v err=%v", got, err)
	}
	// 保持输入顺序；混入他人任务被过滤。
	input := []SyncTask{tasks[2], foreign[0], tasks[0]}
	got, err := CurrentSyncTasks(userID, "pat", input)
	if err != nil || len(got) != 2 || got[0] != tasks[2] || got[1] != tasks[0] {
		t.Fatalf("order/ownership filter got %#v err=%v", got, err)
	}
	if got, _ := CurrentSyncTasks(userID, "stale", tasks); len(got) != 0 {
		t.Fatalf("stale token must filter all, got %#v", got)
	}

	// 映射变化：集号被改、条目被改都过滤，ACK 不删。
	if _, err := DB.Exec("UPDATE episodes SET ep_number = 9 WHERE id = ?", eps[1].ID); err != nil {
		t.Fatal(err)
	}
	if got, _ := CurrentSyncTasks(userID, "pat", tasks); len(got) != 2 || got[0] != tasks[0] || got[1] != tasks[2] {
		t.Fatalf("ep_number change should filter task, got %#v", got)
	}
	if n, err := AckSyncTasks(userID, "pat", []SyncTask{tasks[1]}); err != nil || n != 0 {
		t.Fatalf("changed mapping must not ACK, n=%d err=%v", n, err)
	}
	if _, err := DB.Exec("UPDATE animes SET bangumi_id = 777 WHERE id = ?", anime.ID); err != nil {
		t.Fatal(err)
	}
	if got, _ := CurrentSyncTasks(userID, "pat", tasks); len(got) != 0 {
		t.Fatalf("bangumi_id change should filter all, got %#v", got)
	}
	if _, err := DB.Exec("UPDATE animes SET bangumi_id = 506 WHERE id = ?", anime.ID); err != nil {
		t.Fatal(err)
	}

	// 旧 token / 他人 ACK 少删不报错。
	if n, err := AckSyncTasks(userID, "stale", tasks); err != nil || n != 0 {
		t.Fatalf("stale ACK n=%d err=%v", n, err)
	}
	if n, err := AckSyncTasks(userID, "pat", foreign); err != nil || n != 0 {
		t.Fatalf("foreign ACK n=%d err=%v", n, err)
	}
	if n, err := AckSyncTasks(userID, "pat", []SyncTask{tasks[0], tasks[1]}); err != nil || n != 1 {
		t.Fatalf("partial ACK should delete only the matching row, n=%d err=%v", n, err)
	}
	// 重建队列后旧 ID 全部失效。
	if err := BindAndSeed(userID, "pat"); err != nil {
		t.Fatal(err)
	}
	if got, _ := CurrentSyncTasks(userID, "pat", tasks); len(got) != 0 {
		t.Fatalf("rebuilt queue must invalidate old IDs, got %#v", got)
	}
	if n, _ := AckSyncTasks(userID, "pat", tasks); n != 0 {
		t.Fatalf("old IDs must not ACK rebuilt queue, n=%d", n)
	}
}

func TestFWGMarkInboundIfCurrentChecksBindingAndMapping(t *testing.T) {
	userID, _ := fwgSetupDB(t)
	_, eps := fwgSeedAnime(t, 507, 2)
	if err := BindAndSeed(userID, "pat"); err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(userID, eps[0].ID, 55, false); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name      string
		token     string
		bangumiID int
		epNumber  int
	}{
		{"stale token", "old", 507, 1},
		{"empty token", "", 507, 1},
		{"subject changed", "pat", 999, 1},
		{"episode number changed", "pat", 507, 2},
	}
	for _, tc := range cases {
		ok, err := MarkInboundIfCurrent(userID, tc.token, eps[0].ID, tc.bangumiID, tc.epNumber)
		if err != nil || ok {
			t.Fatalf("%s: ok=%v err=%v", tc.name, ok, err)
		}
	}
	if p, _ := GetProgress(userID, eps[0].ID); p.Watched {
		t.Fatal("stale inbound must not write")
	}
	ok, err := MarkInboundIfCurrent(userID, "pat", eps[0].ID, 507, 1)
	if err != nil || !ok {
		t.Fatalf("current inbound ok=%v err=%v", ok, err)
	}
	if p, _ := GetProgress(userID, eps[0].ID); !p.Watched || p.Position != 55 {
		t.Fatalf("inbound should set watched and keep breakpoint, got %#v", p)
	}
	if ids := fwgQueueIDs(t, userID); len(ids) != 0 {
		t.Fatalf("inbound must not enqueue (no echo), got %v", ids)
	}
}

func TestFWGBindingRaceWithReportsKeepsQueueConsistent(t *testing.T) {
	userID, _ := fwgSetupDB(t)
	_, eps := fwgSeedAnime(t, 508, 30)
	if err := BindAndSeed(userID, "pat-0"); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for i := range eps {
		wg.Add(1)
		go func(ep models.Episode) {
			defer wg.Done()
			if _, err := SaveReportedProgress(userID, ep.ID, 5, true); err != nil {
				t.Error(err)
			}
		}(eps[i])
	}
	for i := 1; i <= 5; i++ {
		wg.Add(1)
		go func(n int) {
			defer wg.Done()
			if err := BindAndSeed(userID, fmt.Sprintf("pat-%d", n)); err != nil {
				t.Error(err)
			}
		}(i)
	}
	wg.Wait()
	// 无论交错如何：每个已看条目恰有一行任务——上报在换绑前提交则被重建收录，
	// 在换绑后提交则同事务入队；去重保证无重复，原子换绑保证无遗漏。
	tasks := fwgUserTasks(t, userID)
	if len(tasks) != 30 {
		t.Fatalf("expected 30 tasks after race, got %d", len(tasks))
	}
	seen := map[int64]bool{}
	for _, task := range tasks {
		if seen[task.EpisodeID] {
			t.Fatalf("duplicate task for episode %d", task.EpisodeID)
		}
		seen[task.EpisodeID] = true
	}
}
