package services

import (
	"net/http"
	"testing"
	"time"

	"fan-web/database"
	"fan-web/models"
)

// ---------------------------------------------------------------------------
// R22B P2_2：同步中重绑番剧（映射变化）后，仍有效的任务须安排重新读取与同步；
// 任务已删除 / 用户已解绑则不安排；不得无限重试或空转。
// ---------------------------------------------------------------------------

func r22bWakePending(bs *BangumiSync) bool {
	select {
	case <-bs.wake:
		return true
	default:
		return false
	}
}

func r22bRemap(t *testing.T, anime models.Anime, bangumiID int) {
	t.Helper()
	meta := anime
	meta.BangumiID = bangumiID
	if err := database.UpdateAnimeBangumi(anime.ID, &meta); err != nil {
		t.Errorf("remap: %v", err)
	}
}

func r22bPatchedChapters(fake *fwgFakeBangumi) []int {
	fake.mu.Lock()
	defer fake.mu.Unlock()
	out := make([]int, 0)
	for _, p := range fake.patches {
		out = append(out, p...)
	}
	return out
}

// TestR22B_P2_2RemapMidSyncSchedulesResync 同步过程中把番剧从 9501 重绑至 9599：
// 旧条目不得收到 PATCH；本轮结束后留下唤醒信号；下一轮读取新映射发往 9599 并清空队列。
func TestR22B_P2_2RemapMidSyncSchedulesResync(t *testing.T) {
	for _, tc := range []struct {
		name string
		wait int32
	}{
		{"before-episodes", 1},
		{"before-collection-get", 2},
		{"before-patch", 3},
	} {
		t.Run(tc.name, func(t *testing.T) {
			user := setupSyncDB(t)
			fake := &fwgFakeBangumi{}
			bs := newFWGSync(t, fake)
			if err := database.BindAndSeed(user.ID, "tok"); err != nil {
				t.Fatal(err)
			}
			anime, eps := fwgSeedAnime(t, fake, 9501, 1)
			fake.subjects[9599] = 1
			fwgWatchAll(t, user.ID, eps)
			r22ThrottleHook(bs, tc.wait, func() { r22bRemap(t, anime, 9599) })
			bs.Drain()
			if got := fake.count("patch"); got != 0 {
				t.Fatalf("old subject must not be patched, patches=%v", r22bPatchedChapters(fake))
			}
			if got := fwgOutboxCount(t); got != 1 {
				t.Fatalf("valid task must stay queued, left %d", got)
			}
			if !r22bWakePending(bs) {
				t.Fatalf("remapped valid task must schedule a re-read round (wake pending)")
			}
			bs.Drain()
			got := r22bPatchedChapters(fake)
			if len(got) != 1 || got[0] != 9599001 {
				t.Fatalf("next round should sync to new subject 9599, patches=%v", got)
			}
			if n := fwgOutboxCount(t); n != 0 {
				t.Fatalf("queue should be drained after resync, left %d", n)
			}
			if r22bWakePending(bs) {
				t.Fatalf("resync round must not schedule another wake")
			}
		})
	}
}

// TestR22B_P2_2RemapDuringEpisodePagingSchedulesResync 第一页剧集在途期间重绑：
// 第二页由请求间复核中止，同样安排重新读取。
func TestR22B_P2_2RemapDuringEpisodePagingSchedulesResync(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	anime, eps := fwgSeedAnime(t, fake, 9501, 250)
	fake.subjects[9599] = 250
	fwgWatchAll(t, user.ID, eps[:1])
	remapped := false
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "episodes" && !remapped {
			remapped = true
			r22bRemap(t, anime, 9599)
		}
		return false
	}
	bs.Drain()
	if fake.count("episodes") != 1 || fake.count("patch") != 0 {
		t.Fatalf("paging must stop after remap, counts=%v", fake.counts)
	}
	if !r22bWakePending(bs) {
		t.Fatalf("remap detected by request guard must schedule a re-read round")
	}
	bs.Drain()
	if got := r22bPatchedChapters(fake); len(got) != 1 || got[0] != 9599001 {
		t.Fatalf("resync should patch new subject, got %v", got)
	}
	if n := fwgOutboxCount(t); n != 0 {
		t.Fatalf("queue should be drained, left %d", n)
	}
}

// TestR22B_P2_2PartialEpisodeRemapSchedulesResync 同组两集，PATCH 前其中一集集号改变：
// 未变的一集照常同步，映射变化的一集留库并安排重新读取；下一轮按新集号处理后不再空转。
func TestR22B_P2_2PartialEpisodeRemapSchedulesResync(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 9501, 3)
	fwgWatchAll(t, user.ID, eps[:2])
	r22ThrottleHook(bs, 3, func() {
		if _, err := database.DB.Exec("UPDATE episodes SET ep_number = 99 WHERE id = ?", eps[1].ID); err != nil {
			t.Errorf("renumber: %v", err)
		}
	})
	bs.Drain()
	if got := r22bPatchedChapters(fake); len(got) != 1 || got[0] != 9501001 {
		t.Fatalf("unchanged episode should still sync, got %v", got)
	}
	if n := fwgOutboxCount(t); n != 1 {
		t.Fatalf("remapped task must stay queued, left %d", n)
	}
	if !r22bWakePending(bs) {
		t.Fatalf("partially remapped group must schedule a re-read round")
	}
	bs.Drain()
	if n := fwgOutboxCount(t); n != 0 {
		t.Fatalf("re-read round should resolve the remapped task (no chapter 99 upstream), left %d", n)
	}
	if r22bWakePending(bs) {
		t.Fatalf("no further wake expected")
	}
}

// TestR22B_P2_2DeletedOrUnboundMidSyncDoesNotReschedule 任务已删除、用户已解绑：不唤醒、不退避。
func TestR22B_P2_2DeletedOrUnboundMidSyncDoesNotReschedule(t *testing.T) {
	for _, mode := range []string{"row-deleted", "unbind", "rebind"} {
		t.Run(mode, func(t *testing.T) {
			user := setupSyncDB(t)
			fake := &fwgFakeBangumi{}
			bs := newFWGSync(t, fake)
			if err := database.BindAndSeed(user.ID, "tok"); err != nil {
				t.Fatal(err)
			}
			_, eps := fwgSeedAnime(t, fake, 9501, 1)
			fwgWatchAll(t, user.ID, eps)
			r22ThrottleHook(bs, 3, func() {
				switch mode {
				case "row-deleted":
					if _, err := database.DB.Exec("DELETE FROM bangumi_sync_outbox WHERE user_id = ?", user.ID); err != nil {
						t.Errorf("delete: %v", err)
					}
				case "unbind":
					if cleared, err := database.UnbindIfCurrent(user.ID, "tok"); err != nil || !cleared {
						t.Errorf("unbind: cleared=%v err=%v", cleared, err)
					}
				case "rebind":
					// 换绑会重建队列（新 ID）；旧批次停止，新任务由绑定入口唤醒，不在此处安排。
					if err := database.BindAndSeed(user.ID, "tok-new"); err != nil {
						t.Errorf("rebind: %v", err)
					}
				}
			})
			bs.Drain()
			if got := fake.count("patch"); got != 0 {
				t.Fatalf("no PATCH after %s, counts=%v", mode, fake.counts)
			}
			if r22bWakePending(bs) {
				t.Fatalf("%s must not schedule a resync wake", mode)
			}
			if delay, ok := bs.nextRetryDelay(); ok {
				t.Fatalf("%s must not schedule retry backoff, next in %v", mode, delay)
			}
		})
	}
}

// TestR22B_P2_2RunLoopResyncsRemappedTaskWithoutSpinning Run 循环：同步中重绑后自动进入下一轮，
// 发往新条目并清空队列；之后无请求空转、无待重试。
func TestR22B_P2_2RunLoopResyncsRemappedTaskWithoutSpinning(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	anime, eps := fwgSeedAnime(t, fake, 9501, 1)
	fake.subjects[9599] = 1
	fwgWatchAll(t, user.ID, eps)
	r22ThrottleHook(bs, 3, func() { r22bRemap(t, anime, 9599) })
	fwgStartRun(t, bs)
	fwgWaitFor(t, "queue drained after resync", func() bool {
		var n int
		_ = database.DB.QueryRow("SELECT COUNT(*) FROM bangumi_sync_outbox").Scan(&n)
		return n == 0
	})
	settled := fake.total()
	time.Sleep(300 * time.Millisecond)
	if got := fake.total(); got != settled {
		t.Fatalf("Run loop must not spin after resync: requests %d -> %d", settled, got)
	}
	if got := r22bPatchedChapters(fake); len(got) != 1 || got[0] != 9599001 {
		t.Fatalf("expected exactly one PATCH to the new subject, got %v", got)
	}
	if fake.count("episodes") != 2 {
		t.Fatalf("expected two rounds of episode reads (old then new), counts=%v", fake.counts)
	}
}
