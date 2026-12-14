package services

import (
	"context"
	"sync/atomic"
	"testing"
	"time"

	"fan-web/database"
	"fan-web/models"
)

// ---------------------------------------------------------------------------
// R22 #5：节流等待之后、紧邻上游请求复核绑定、队列行与集映射。
// ---------------------------------------------------------------------------

// r22ThrottleHook 打开节流并在第 n 次节流等待中执行 mutate（模拟等待期间用户操作）。
func r22ThrottleHook(bs *BangumiSync, n int32, mutate func()) *atomic.Int32 {
	var waits atomic.Int32
	bs.interval = time.Millisecond
	bs.sleep = func(ctx context.Context, d time.Duration) bool {
		if waits.Add(1) == n {
			mutate()
		}
		return ctx.Err() == nil
	}
	return &waits
}

// TestR22_5RecheckAfterThrottleBeforeEachUpstreamRequest 单用户单集请求序列：
// me（首个，无等待）→ episodes（等待 1）→ collection-get（等待 2）→ patch（等待 3）。
// 等待期间解绑 / 改映射 / 重建队列后，紧随其后的请求不得发出。
func TestR22_5RecheckAfterThrottleBeforeEachUpstreamRequest(t *testing.T) {
	type mutation struct {
		name   string
		mutate func(t *testing.T, userID int64, anime models.Anime)
	}
	unbind := mutation{"unbind", func(t *testing.T, userID int64, _ models.Anime) {
		if cleared, err := database.UnbindIfCurrent(userID, "tok"); err != nil || !cleared {
			t.Errorf("unbind: cleared=%v err=%v", cleared, err)
		}
	}}
	remap := mutation{"remap", func(t *testing.T, _ int64, anime models.Anime) {
		meta := anime
		meta.BangumiID = 9599
		if err := database.UpdateAnimeBangumi(anime.ID, &meta); err != nil {
			t.Errorf("remap: %v", err)
		}
	}}
	rebuild := mutation{"rebuild-queue", func(t *testing.T, userID int64, _ models.Anime) {
		if err := database.BindAndSeed(userID, "tok"); err != nil {
			t.Errorf("rebuild: %v", err)
		}
	}}
	cases := []struct {
		request string
		wait    int32
		muts    []mutation
	}{
		{"episodes", 1, []mutation{unbind, remap, rebuild}},
		{"collection-get", 2, []mutation{unbind, remap, rebuild}},
		{"patch", 3, []mutation{unbind, remap, rebuild}},
	}
	for _, tc := range cases {
		for _, m := range tc.muts {
			t.Run(tc.request+"/"+m.name, func(t *testing.T) {
				user := setupSyncDB(t)
				fake := &fwgFakeBangumi{}
				bs := newFWGSync(t, fake)
				if err := database.BindAndSeed(user.ID, "tok"); err != nil {
					t.Fatal(err)
				}
				anime, eps := fwgSeedAnime(t, fake, 9501, 1)
				fwgWatchAll(t, user.ID, eps)
				r22ThrottleHook(bs, tc.wait, func() { m.mutate(t, user.ID, anime) })
				bs.Drain()
				if got := fake.count(tc.request); got != 0 {
					t.Fatalf("%s must not be sent after %s during throttle wait, counts=%v", tc.request, m.name, fake.counts)
				}
				if got := fake.count("patch"); got != 0 {
					t.Fatalf("no PATCH after %s, counts=%v", m.name, fake.counts)
				}
			})
		}
	}
}

// TestR22_5RecheckBindingAfterThrottleBeforeGetMe 第二个用户的 GetMe 在节流等待之后发出：
// 等待期间该用户解绑，旧 PAT 的 GetMe 不得发出。
func TestR22_5RecheckBindingAfterThrottleBeforeGetMe(t *testing.T) {
	userA := setupSyncDB(t)
	userB, err := database.CreateUser("r22-b", "password", false)
	if err != nil {
		t.Fatal(err)
	}
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(userA.ID, "tok-a"); err != nil {
		t.Fatal(err)
	}
	if err := database.BindAndSeed(userB.ID, "tok-b"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 9502, 1)
	fwgWatchAll(t, userA.ID, eps)
	fwgWatchAll(t, userB.ID, eps)
	// A：me、episodes(1)、collection-get(2)、patch(3)；B：me(4)。
	r22ThrottleHook(bs, 4, func() {
		if cleared, err := database.UnbindIfCurrent(userB.ID, "tok-b"); err != nil || !cleared {
			t.Errorf("unbind B: cleared=%v err=%v", cleared, err)
		}
	})
	bs.Drain()
	fake.mu.Lock()
	sentB := fake.tokens["tok-b"]
	fake.mu.Unlock()
	if sentB != 0 {
		t.Fatalf("unbound user's PAT must not be sent after throttle wait, got %d requests, counts=%v", sentB, fake.counts)
	}
	if got := fake.count("patch"); got != 1 {
		t.Fatalf("user A should still sync once, patches=%d", got)
	}
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("A acked and B cleared by unbind, left %d", got)
	}
}
