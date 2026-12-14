package services

import (
	"encoding/json"
	"net/http"
	"testing"

	"fan-web/database"
)

// ---------------------------------------------------------------------------
// R22C P2_1：上游请求已发出、响应未返回期间重绑番剧（9501→9599），ACK 条件删除少删时
// 须复核剩余任务：绑定有效且映射已变 → 安排下一轮同步；任务已删除 / 用户已解绑 → 不重试不唤醒。
// ---------------------------------------------------------------------------

// TestR22C_P2_1RemapDuringInflightPatchSchedulesResync PATCH 已发出后重绑：
// ACK 因映射变化少删，本轮结束须留下唤醒信号；下一轮发往 9599 并清空队列，之后不再唤醒。
func TestR22C_P2_1RemapDuringInflightPatchSchedulesResync(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	anime, eps := fwgSeedAnime(t, fake, 9501, 1)
	fake.subjects[9599] = 1
	fwgWatchAll(t, user.ID, eps)
	remapped := false
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "patch" && !remapped {
			remapped = true
			r22bRemap(t, anime, 9599)
		}
		return false
	}
	bs.Drain()
	if got := r22bPatchedChapters(fake); len(got) != 1 || got[0] != 9501001 {
		t.Fatalf("in-flight PATCH to old subject expected once, got %v", got)
	}
	if n := fwgOutboxCount(t); n != 1 {
		t.Fatalf("remapped task must stay queued, left %d", n)
	}
	if !r22bWakePending(bs) {
		t.Fatalf("ACK shortfall with valid binding and changed mapping must schedule a resync wake")
	}
	if delay, ok := bs.nextRetryDelay(); ok {
		t.Fatalf("remap is not a failure, must not schedule retry backoff, next in %v", delay)
	}
	bs.Drain()
	if got := r22bPatchedChapters(fake); len(got) != 2 || got[1] != 9599001 {
		t.Fatalf("next round should sync to new subject 9599, patches=%v", got)
	}
	if n := fwgOutboxCount(t); n != 0 {
		t.Fatalf("queue should be drained after resync, left %d", n)
	}
	if r22bWakePending(bs) {
		t.Fatalf("resync round must not schedule another wake")
	}
}

// TestR22C_P2_1RemapDuringInflightEpisodeQuerySchedulesResync 章节查询已发出后重绑，旧条目返回无对应章节：
// 无章节 ACK 因映射变化少删，须安排下一轮；下一轮按 9599 同步并清空队列。
func TestR22C_P2_1RemapDuringInflightEpisodeQuerySchedulesResync(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	anime, eps := fwgSeedAnime(t, fake, 9501, 1)
	fake.subjects[9599] = 1
	fwgWatchAll(t, user.ID, eps)
	remapped := false
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "episodes" && r.URL.Query().Get("subject_id") == "9501" && !remapped {
			remapped = true
			r22bRemap(t, anime, 9599)
			_ = json.NewEncoder(w).Encode(map[string]any{"data": []BangumiEpisode{}})
			return true
		}
		return false
	}
	bs.Drain()
	if got := fake.count("patch"); got != 0 {
		t.Fatalf("no PATCH expected in first round, patches=%v", r22bPatchedChapters(fake))
	}
	if n := fwgOutboxCount(t); n != 1 {
		t.Fatalf("remapped task must stay queued, left %d", n)
	}
	if !r22bWakePending(bs) {
		t.Fatalf("unmatched ACK shortfall with changed mapping must schedule a resync wake")
	}
	if delay, ok := bs.nextRetryDelay(); ok {
		t.Fatalf("remap is not a failure, must not schedule retry backoff, next in %v", delay)
	}
	bs.Drain()
	if got := r22bPatchedChapters(fake); len(got) != 1 || got[0] != 9599001 {
		t.Fatalf("next round should sync to new subject 9599, patches=%v", got)
	}
	if n := fwgOutboxCount(t); n != 0 {
		t.Fatalf("queue should be drained after resync, left %d", n)
	}
	if r22bWakePending(bs) {
		t.Fatalf("resync round must not schedule another wake")
	}
}

// TestR22C_P2_1DeletedOrUnboundDuringInflightRequestDoesNotReschedule 守卫：请求在途期间任务被删除、
// 用户解绑或换绑，ACK 少删也不得唤醒或退避重试。
func TestR22C_P2_1DeletedOrUnboundDuringInflightRequestDoesNotReschedule(t *testing.T) {
	for _, stage := range []string{"patch", "episodes"} {
		for _, mode := range []string{"row-deleted", "unbind", "rebind"} {
			t.Run(stage+"/"+mode, func(t *testing.T) {
				user := setupSyncDB(t)
				fake := &fwgFakeBangumi{}
				bs := newFWGSync(t, fake)
				if err := database.BindAndSeed(user.ID, "tok"); err != nil {
					t.Fatal(err)
				}
				_, eps := fwgSeedAnime(t, fake, 9501, 1)
				fwgWatchAll(t, user.ID, eps)
				fired := false
				fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
					if key != stage || fired {
						return false
					}
					fired = true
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
						if err := database.BindAndSeed(user.ID, "tok-new"); err != nil {
							t.Errorf("rebind: %v", err)
						}
					}
					if stage == "episodes" {
						// 旧条目返回无对应章节，走无章节 ACK。
						_ = json.NewEncoder(w).Encode(map[string]any{"data": []BangumiEpisode{}})
						return true
					}
					return false
				}
				bs.Drain()
				if r22bWakePending(bs) {
					t.Fatalf("%s during in-flight %s must not schedule a resync wake", mode, stage)
				}
				if delay, ok := bs.nextRetryDelay(); ok {
					t.Fatalf("%s during in-flight %s must not schedule retry backoff, next in %v", mode, stage, delay)
				}
			})
		}
	}
}
