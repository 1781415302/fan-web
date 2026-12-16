package services

import (
	"net/http"
	"sync/atomic"
	"testing"
	"time"

	"fan-web/database"
)

// ---------------------------------------------------------------------------
// R22 #4：跨页失败不得被后续分页成功清除，失败任务须自动重试。
// ---------------------------------------------------------------------------

// TestR22_4CrossPageSuccessKeepsEarlierPageRetry 同一番剧 501 集：第一页首个 PATCH 503，
// 第二页成功不得清除第一页失败记录；剩余 500 条须自动重试并最终清空。
func TestR22_4CrossPageSuccessKeepsEarlierPageRetry(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	clock := fwgFakeClock(bs)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 9401, 501)
	fwgWatchAll(t, user.ID, eps)
	var patchN atomic.Int32
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "patch" && patchN.Add(1) == 1 {
			w.WriteHeader(http.StatusServiceUnavailable)
			return true
		}
		return false
	}

	bs.Drain()
	if got := fwgOutboxCount(t); got != 500 {
		t.Fatalf("page-1 failure keeps 500 rows, page 2 drains 1; left %d", got)
	}
	delay, ok := bs.nextRetryDelay()
	if !ok || delay != 30*time.Second {
		t.Fatalf("page-1 failure must stay scheduled for retry in 30s after page-2 success, got %v ok=%v", delay, ok)
	}

	// 未到期：失败组被退避跳过。
	before := fake.count("episodes")
	bs.Drain()
	if got := fake.count("episodes"); got != before {
		t.Fatalf("group must be backing off before due, episodes %d -> %d", before, got)
	}

	// 到期后自动重试成功，退避清除。
	fake.hook = nil
	clock.Add(int64(31 * time.Second))
	bs.Drain()
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("due retry should drain remaining tasks, left %d", got)
	}
	if _, ok := bs.nextRetryDelay(); ok {
		t.Fatal("success after retry must clear backoff")
	}
}

// TestR22_4CrossPageRetryViaRun 经 Run 验证：无需用户再次触发，失败任务按退避自动重试。
func TestR22_4CrossPageRetryViaRun(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 9402, 501)
	fwgWatchAll(t, user.ID, eps)
	// 退避时钟：第一页失败按 base 记录（30s 后到期）；第二页 PATCH 到达后时钟跳到 base+31s，
	// 本轮结束时失败记录仍保留（到期时刻晚于轮次开始），Run 的到期定时器随即触发重试。
	var shifted atomic.Bool
	base := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	bs.now = func() time.Time {
		if shifted.Load() {
			return base.Add(31 * time.Second)
		}
		return base
	}
	var patchN atomic.Int32
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key != "patch" {
			return false
		}
		switch patchN.Add(1) {
		case 1:
			w.WriteHeader(http.StatusServiceUnavailable)
			return true
		case 2:
			shifted.Store(true)
		}
		return false
	}
	fwgStartRun(t, bs)
	fwgWaitFor(t, "automatic retry drains remaining tasks without a new trigger", func() bool { return fwgOutboxCount(t) == 0 })
}
