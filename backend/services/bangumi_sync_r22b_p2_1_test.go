package services

import (
	"errors"
	"net/http"
	"testing"

	"fan-web/database"
	"fan-web/models"
)

// ---------------------------------------------------------------------------
// R22B P2_1：多请求的上游函数（EnsureCollection GET→POST、剧集分页、入站收藏分页）
// 在实际发出每个请求前复核绑定归属；解绑/换绑后旧身份未发出的请求不得再发。
// ---------------------------------------------------------------------------

func r22bAssertNoRetry(t *testing.T, bs *BangumiSync) {
	t.Helper()
	if delay, ok := bs.nextRetryDelay(); ok {
		t.Fatalf("binding change must not schedule retry backoff, next in %v", delay)
	}
}

// TestR22B_P2_1UnbindOrRebindDuringCollectionGetStopsPost 收藏 GET 在途期间解绑/换绑，GET 随后 404：
// 旧 PAT 不得再发新增收藏 POST，也不得 PATCH，且不按失败退避。
func TestR22B_P2_1UnbindOrRebindDuringCollectionGetStopsPost(t *testing.T) {
	for _, mode := range []string{"unbind", "rebind"} {
		t.Run(mode, func(t *testing.T) {
			user := setupSyncDB(t)
			fake := &fwgFakeBangumi{}
			bs := newFWGSync(t, fake)
			if err := database.BindAndSeed(user.ID, "tok"); err != nil {
				t.Fatal(err)
			}
			_, eps := fwgSeedAnime(t, fake, 9501, 1)
			fwgWatchAll(t, user.ID, eps)
			fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
				switch key {
				case "collection-get":
					if mode == "unbind" {
						if cleared, err := database.UnbindIfCurrent(user.ID, "tok"); err != nil || !cleared {
							t.Errorf("unbind: cleared=%v err=%v", cleared, err)
						}
					} else if err := database.BindAndSeed(user.ID, "tok-new"); err != nil {
						t.Errorf("rebind: %v", err)
					}
					w.WriteHeader(http.StatusNotFound)
					return true
				case "collection-post":
					w.WriteHeader(http.StatusCreated)
					return true
				}
				return false
			}
			bs.Drain()
			if got := fake.count("collection-post"); got != 0 {
				t.Fatalf("old identity must not POST collection after %s, counts=%v", mode, fake.counts)
			}
			if got := fake.count("patch"); got != 0 {
				t.Fatalf("no PATCH after %s, counts=%v", mode, fake.counts)
			}
			fake.mu.Lock()
			newTok := fake.tokens["tok-new"]
			fake.mu.Unlock()
			if newTok != 0 {
				t.Fatalf("new binding is not part of this round, got %d requests", newTok)
			}
			r22bAssertNoRetry(t, bs)
		})
	}
}

// TestR22B_P2_1UnbindOrRebindDuringFirstEpisodePageStopsPaging 第一页剧集在途期间解绑/换绑：
// 不得继续请求第二页，也不得发收藏/PATCH，且不按失败退避。
func TestR22B_P2_1UnbindOrRebindDuringFirstEpisodePageStopsPaging(t *testing.T) {
	for _, mode := range []string{"unbind", "rebind"} {
		t.Run(mode, func(t *testing.T) {
			user := setupSyncDB(t)
			fake := &fwgFakeBangumi{}
			bs := newFWGSync(t, fake)
			if err := database.BindAndSeed(user.ID, "tok"); err != nil {
				t.Fatal(err)
			}
			_, eps := fwgSeedAnime(t, fake, 9501, 250)
			fwgWatchAll(t, user.ID, eps[:1])
			fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
				if key == "episodes" && r.URL.Query().Get("offset") == "0" {
					if mode == "unbind" {
						if cleared, err := database.UnbindIfCurrent(user.ID, "tok"); err != nil || !cleared {
							t.Errorf("unbind: cleared=%v err=%v", cleared, err)
						}
					} else if err := database.BindAndSeed(user.ID, "tok-new"); err != nil {
						t.Errorf("rebind: %v", err)
					}
				}
				return false
			}
			bs.Drain()
			if got := fake.count("episodes"); got != 1 {
				t.Fatalf("second episode page must not be requested after %s, episodes=%d counts=%v", mode, got, fake.counts)
			}
			if fake.count("collection-get") != 0 || fake.count("patch") != 0 {
				t.Fatalf("no collection/PATCH after %s, counts=%v", mode, fake.counts)
			}
			r22bAssertNoRetry(t, bs)
		})
	}
}

// TestR22B_P2_1NormalMultiRequestFlowsUnaffected 绑定不变时：剧集分页取尽、GET 404→POST→PATCH 照常。
func TestR22B_P2_1NormalMultiRequestFlowsUnaffected(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 9501, 250)
	fwgWatchAll(t, user.ID, []models.Episode{eps[0], eps[229]})
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		switch key {
		case "collection-get":
			w.WriteHeader(http.StatusNotFound)
			return true
		case "collection-post":
			w.WriteHeader(http.StatusCreated)
			return true
		}
		return false
	}
	bs.Drain()
	if got := fake.count("episodes"); got != 2 {
		t.Fatalf("both episode pages expected, got %d", got)
	}
	if fake.count("collection-get") != 1 || fake.count("collection-post") != 1 || fake.count("patch") != 1 {
		t.Fatalf("GET 404 -> POST -> PATCH expected, counts=%v", fake.counts)
	}
	fake.mu.Lock()
	patched := append([]int(nil), fake.patches[0]...)
	fake.mu.Unlock()
	if len(patched) != 2 || patched[0] != 9501001 || patched[1] != 9501230 {
		t.Fatalf("unexpected patch chapters %v", patched)
	}
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("queue should be drained, left %d", got)
	}
}

// TestR22B_P2_1InboundStopsOldIdentityAfterUnbind 入站逐番拉取收藏期间解绑：
// 旧 PAT 不得再请求后续番剧/分页，入站返回 ErrBindingChanged。
func TestR22B_P2_1InboundStopsOldIdentityAfterUnbind(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	fwgSeedAnime(t, fake, 9601, 1)
	fwgSeedAnime(t, fake, 9602, 1)
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "collection-episodes" {
			if _, err := database.UnbindIfCurrent(user.ID, "tok"); err != nil {
				t.Errorf("unbind: %v", err)
			}
			_, _ = w.Write([]byte(`{"data":[]}`))
			return true
		}
		return false
	}
	_, err := bs.SyncInbound(user.ID)
	if !errors.Is(err, ErrBindingChanged) {
		t.Fatalf("inbound after unbind should return ErrBindingChanged, got %v", err)
	}
	if got := fake.count("collection-episodes"); got != 1 {
		t.Fatalf("old identity must not fetch further collections after unbind, got %d", got)
	}
}

// TestR22B_P2_1NonSyncCallersUnchanged 非同步调用方（无复核钩子）的公开方法行为不变。
func TestR22B_P2_1NonSyncCallersUnchanged(t *testing.T) {
	setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	fake.subjects[9701] = 250
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		switch key {
		case "collection-get":
			w.WriteHeader(http.StatusNotFound)
			return true
		case "collection-post":
			w.WriteHeader(http.StatusCreated)
			return true
		}
		return false
	}
	episodes, err := bs.bangumi.ListSubjectEpisodes("tok", 9701)
	if err != nil || len(episodes) != 250 {
		t.Fatalf("ListSubjectEpisodes: err=%v len=%d", err, len(episodes))
	}
	if err := bs.bangumi.EnsureCollection("tok", 9701); err != nil {
		t.Fatalf("EnsureCollection: %v", err)
	}
	if fake.count("episodes") != 2 || fake.count("collection-post") != 1 {
		t.Fatalf("unexpected counts %v", fake.counts)
	}
}
