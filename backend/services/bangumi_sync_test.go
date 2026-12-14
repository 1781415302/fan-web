package services

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"fan-web/database"
	"fan-web/models"
)

func TestBangumiEpisodeNumberMapping(t *testing.T) {
	if got := bangumiEpisodeNumber(BangumiEpisode{Ep: 3, Sort: 99}); got != 3 {
		t.Fatalf("ep=3 mapped to %d, want 3", got)
	}
	if got := bangumiEpisodeNumber(BangumiEpisode{Ep: 0, Sort: 3}); got != 3 {
		t.Fatalf("ep=0,sort=3 mapped to %d, want 3", got)
	}
	local := models.Episode{EpNumber: 3}
	matched, ok := matchBangumiEpisode(local, []BangumiEpisode{
		{ID: 11, Ep: 1, Sort: 1},
		{ID: 33, Ep: 0, Sort: 3},
	})
	if !ok || matched.ID != 33 {
		t.Fatalf("expected sort fallback match id=33, got ok=%v %#v", ok, matched)
	}
}

func TestListSubjectEpisodesMergesSecondPage(t *testing.T) {
	var sawOffset200 atomic.Bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v0/episodes" {
			t.Errorf("unexpected path %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if r.Header.Get("Authorization") != "Bearer tok" {
			t.Errorf("missing bearer")
		}
		if r.URL.Query().Get("type") != "0" || r.URL.Query().Get("limit") != "200" {
			t.Errorf("unexpected query %s", r.URL.RawQuery)
		}
		offset := r.URL.Query().Get("offset")
		var items []BangumiEpisode
		switch offset {
		case "0", "":
			for i := 1; i <= 200; i++ {
				items = append(items, BangumiEpisode{ID: i, Ep: float64(i), Sort: float64(i)})
			}
		case "200":
			sawOffset200.Store(true)
			items = []BangumiEpisode{{ID: 201, Ep: 201, Sort: 201}, {ID: 202, Ep: 202, Sort: 202}}
		default:
			t.Errorf("unexpected offset %q", offset)
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"data": items})
	}))
	t.Cleanup(server.Close)

	svc := NewBangumiService()
	svc.SetBaseURL(server.URL)
	got, err := svc.ListSubjectEpisodes("tok", 99)
	if err != nil {
		t.Fatal(err)
	}
	if !sawOffset200.Load() {
		t.Fatal("second page offset=200 was not requested")
	}
	if len(got) != 202 {
		t.Fatalf("merged %d episodes, want 202", len(got))
	}
	if got[0].ID != 1 || got[199].ID != 200 || got[200].ID != 201 || got[201].ID != 202 {
		t.Fatalf("unexpected merge order: first=%d mid=%d page2=%d last=%d", got[0].ID, got[199].ID, got[200].ID, got[201].ID)
	}
}

func TestEnsureCollectionGet200DoesNotPost(t *testing.T) {
	var posts atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v0/users/-/collections/7" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if r.Method == http.MethodPost {
			posts.Add(1)
			w.WriteHeader(http.StatusCreated)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"subject_id":7}`))
	}))
	t.Cleanup(server.Close)
	svc := NewBangumiService()
	svc.SetBaseURL(server.URL)
	if err := svc.EnsureCollection("tok", 7); err != nil {
		t.Fatal(err)
	}
	if posts.Load() != 0 {
		t.Fatalf("GET 200 should not POST, got %d posts", posts.Load())
	}
}

func TestEnsureCollectionGet404PostsType3(t *testing.T) {
	var posts atomic.Int32
	var body string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if r.Method == http.MethodPost {
			posts.Add(1)
			raw, _ := io.ReadAll(r.Body)
			body = string(raw)
			w.WriteHeader(http.StatusNoContent)
			return
		}
		w.WriteHeader(http.StatusMethodNotAllowed)
	}))
	t.Cleanup(server.Close)
	svc := NewBangumiService()
	svc.SetBaseURL(server.URL)
	if err := svc.EnsureCollection("tok", 8); err != nil {
		t.Fatal(err)
	}
	if posts.Load() != 1 {
		t.Fatalf("GET 404 should POST once, got %d", posts.Load())
	}
	if !strings.Contains(body, `"type":3`) {
		t.Fatalf("POST body = %q, want type=3", body)
	}
}

func TestEnsureCollectionPost400IsSuccess(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write([]byte(`{"title":"already collected"}`))
	}))
	t.Cleanup(server.Close)
	svc := NewBangumiService()
	svc.SetBaseURL(server.URL)
	if err := svc.EnsureCollection("tok", 9); err != nil {
		t.Fatalf("POST 400 should be treated as already collected, got %v", err)
	}
}

func setupSyncDB(t *testing.T) *models.User {
	t.Helper()
	if err := database.Init(filepath.Join(t.TempDir(), "bangumi-sync.db")); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if database.DB != nil {
			_ = database.DB.Close()
		}
	})
	if err := database.InitAdmin("admin", "password"); err != nil {
		t.Fatal(err)
	}
	user, err := database.GetUserByUsername("admin")
	if err != nil {
		t.Fatal(err)
	}
	return user
}

func mustBoundAnime(t *testing.T, bangumiID, epNumber int) (models.Anime, models.Episode) {
	t.Helper()
	anime, err := database.CreateAnime(&models.Anime{
		Title:     "Bound",
		BangumiID: bangumiID,
		EpCount:   1,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{
		EpNumber: epNumber,
		FilePath: "e.mp4",
	}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil || len(episodes) != 1 {
		t.Fatalf("episodes: %v %#v", err, episodes)
	}
	return *anime, episodes[0]
}

func newTestSync(t *testing.T, handler http.HandlerFunc) *BangumiSync {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	svc := NewBangumiService()
	svc.SetBaseURL(server.URL)
	sync := NewBangumiSync(svc)
	sync.interval = 0
	return sync
}

func TestDrainUnauthorizedClearsTokenAndOutbox(t *testing.T) {
	user := setupSyncDB(t)
	_, episode := mustBoundAnime(t, 101, 1)
	if err := database.SaveBangumiToken(user.ID, "dead-token"); err != nil {
		t.Fatal(err)
	}
	if err := database.EnqueueBangumiOutbox(user.ID, episode.ID); err != nil {
		t.Fatal(err)
	}
	if err := database.UpsertProgress(user.ID, episode.ID, 12, true); err != nil {
		t.Fatal(err)
	}

	var patched atomic.Int32
	sync := newTestSync(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPatch {
			patched.Add(1)
		}
		w.WriteHeader(http.StatusUnauthorized)
	})
	sync.Drain()

	if patched.Load() != 0 {
		t.Fatalf("401 must not PATCH, got %d", patched.Load())
	}
	if _, ok, err := database.GetBangumiToken(user.ID); err != nil || ok {
		t.Fatalf("token should be cleared, ok=%v err=%v", ok, err)
	}
	rows, err := database.ListBangumiOutbox(10)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 0 {
		t.Fatalf("outbox should be empty after 401, got %#v", rows)
	}
}

func TestDrainUnmappedDeletesRow(t *testing.T) {
	user := setupSyncDB(t)
	_, episode := mustBoundAnime(t, 102, 9)
	if err := database.SaveBangumiToken(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	if err := database.EnqueueBangumiOutbox(user.ID, episode.ID); err != nil {
		t.Fatal(err)
	}

	sync := newTestSync(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/v0/me":
			_, _ = w.Write([]byte(`{"id":1}`))
		case r.URL.Path == "/v0/episodes":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": []BangumiEpisode{{ID: 1, Ep: 1, Sort: 1}},
			})
		default:
			t.Errorf("unexpected path %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	sync.Drain()

	rows, err := database.ListBangumiOutbox(10)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 0 {
		t.Fatalf("unmapped row should be deleted, got %#v", rows)
	}
	if _, ok, err := database.GetBangumiToken(user.ID); err != nil || !ok {
		t.Fatalf("unmapped should not clear token, ok=%v err=%v", ok, err)
	}
}

func TestEnqueueDrainEmptiesOutbox(t *testing.T) {
	user := setupSyncDB(t)
	_, episode := mustBoundAnime(t, 103, 3)
	if err := database.SaveBangumiToken(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}

	var patched atomic.Int32
	sync := newTestSync(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/v0/me":
			_, _ = w.Write([]byte(`{"id":1}`))
		case r.URL.Path == "/v0/episodes":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": []BangumiEpisode{{ID: 333, Ep: 3, Sort: 3}},
			})
		case r.URL.Path == "/v0/users/-/collections/103" && r.Method == http.MethodGet:
			_, _ = w.Write([]byte(`{"subject_id":103}`))
		case r.URL.Path == "/v0/users/-/collections/103/episodes" && r.Method == http.MethodPatch:
			patched.Add(1)
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	sync.EnqueueWatched(user.ID, episode.ID)

	if patched.Load() != 1 {
		t.Fatalf("expected one PATCH, got %d", patched.Load())
	}
	rows, err := database.ListBangumiOutbox(10)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 0 {
		t.Fatalf("Enqueue+Drain should empty outbox, got %#v", rows)
	}
}

// TestDrainDoesNotDropRowsEnqueuedDuringDrain 覆盖第二轮 review 的 Drain TryLock
// 丢唤醒问题。真实时序：
//  1. 第一趟 Drain 持锁取走快照（只有 episode1）；
//  2. Drain 处理 episode1 的 HTTP 期间，用户看完 episode2 → 入队，EnqueueWatched
//     触发的第二趟 Drain 并发到达。TryLock 语义下第二趟直接返回 = 丢唤醒；
//     阻塞 Lock 语义下第二趟会等第一趟结束、重新取队列并消费 episode2。
//
// 测试确定性：第一趟 PATCH 处理中阻塞 handler，确保 episode2 入队与第二趟 Drain
// 都发生在第一趟持锁期间（此时第一趟的快照已固定、不会再包含 episode2）。
func TestDrainDoesNotDropRowsEnqueuedDuringDrain(t *testing.T) {
	user := setupSyncDB(t)
	_, episode1 := mustBoundAnime(t, 105, 1)
	_, episode2 := mustBoundAnime(t, 106, 2)
	if err := database.SaveBangumiToken(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	if err := database.EnqueueBangumiOutbox(user.ID, episode1.ID); err != nil {
		t.Fatal(err)
	}

	var patched atomic.Int32
	inFirstPatch := make(chan struct{})
	releaseFirstPatch := make(chan struct{})
	sync := newTestSync(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/v0/me":
			_, _ = w.Write([]byte(`{"id":1}`))
		case r.URL.Path == "/v0/episodes":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": []BangumiEpisode{{ID: 1, Ep: 1, Sort: 1}, {ID: 2, Ep: 2, Sort: 2}},
			})
		case strings.HasPrefix(r.URL.Path, "/v0/users/-/collections/") && r.Method == http.MethodGet:
			_, _ = w.Write([]byte(`{"subject_id":1}`))
		case strings.HasSuffix(r.URL.Path, "/episodes") && r.Method == http.MethodPatch:
			if patched.Add(1) == 1 {
				// 第一集 PATCH 处理中：阻塞 handler，等待主 goroutine 完成
				// "episode2 入队 + 第二趟 Drain 发起" 后再返回。
				close(inFirstPatch)
				<-releaseFirstPatch
			}
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	})

	firstDone := make(chan struct{})
	go func() {
		sync.Drain()
		close(firstDone)
	}()
	<-inFirstPatch // 第一趟 Drain 已持锁并进入 episode1 的 HTTP 处理。

	// 第一趟快照已固定：此时入队 episode2 并并发触发第二趟 Drain。
	if err := database.EnqueueBangumiOutbox(user.ID, episode2.ID); err != nil {
		t.Fatal(err)
	}
	secondDone := make(chan struct{})
	go func() {
		sync.Drain()
		close(secondDone)
	}()
	// 给第二趟 Drain 留出到达锁的时间（TryLock 会立即失败返回 / Lock 会排队）。
	time.Sleep(200 * time.Millisecond)
	close(releaseFirstPatch)

	select {
	case <-firstDone:
	case <-time.After(10 * time.Second):
		t.Fatal("first drain did not finish")
	}
	select {
	case <-secondDone:
	case <-time.After(10 * time.Second):
		t.Fatal("second drain did not finish (TryLock dropped wakeup?)")
	}

	rows, err := database.ListBangumiOutbox(10)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 0 {
		t.Fatalf("outbox not drained: %#v", rows)
	}
	if patched.Load() != 2 {
		t.Fatalf("expected both episodes PATCHed, got %d", patched.Load())
	}
}

func TestSyncInboundType2KeepsPosition(t *testing.T) {
	user := setupSyncDB(t)
	_, episode := mustBoundAnime(t, 104, 3)
	if err := database.UpsertProgress(user.ID, episode.ID, 12, false); err != nil {
		t.Fatal(err)
	}
	if err := database.SaveBangumiToken(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}

	sync := newTestSync(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/v0/me":
			_, _ = w.Write([]byte(`{"id":1}`))
		case r.URL.Path == "/v0/users/-/collections/104/episodes":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": []BangumiEpisodeCollection{
					{Episode: BangumiEpisode{ID: 1, Ep: 3, Sort: 3}, Type: 2},
					{Episode: BangumiEpisode{ID: 2, Ep: 4, Sort: 4}, Type: 0},
				},
			})
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	result, err := sync.SyncInbound(user.ID)
	if err != nil {
		t.Fatal(err)
	}
	if result.Animes != 1 || result.EpisodesMarked != 1 {
		t.Fatalf("sync result = %#v", result)
	}
	progress, err := database.GetProgress(user.ID, episode.ID)
	if err != nil {
		t.Fatal(err)
	}
	if !progress.Watched {
		t.Fatal("type=2 should set watched true")
	}
	if progress.Position != 12 {
		t.Fatalf("position = %d, want 12", progress.Position)
	}
}

func TestEnqueueWatchedSkipsWithoutToken(t *testing.T) {
	user := setupSyncDB(t)
	_, episode := mustBoundAnime(t, 201, 1)
	sync := newTestSync(t, func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("no Bangumi HTTP expected, got %s %s", r.Method, r.URL.Path)
		w.WriteHeader(http.StatusInternalServerError)
	})
	sync.EnqueueWatched(user.ID, episode.ID)
	rows, err := database.ListBangumiOutbox(10)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 0 {
		t.Fatalf("unbound user must not enqueue, got %#v", rows)
	}
}

func TestDrainDeletesRowsWithoutToken(t *testing.T) {
	bound := setupSyncDB(t)
	user, err := database.CreateUser("viewer", "password12", false)
	if err != nil {
		t.Fatal(err)
	}
	_, episode := mustBoundAnime(t, 202, 1)
	if err := database.EnqueueBangumiOutbox(user.ID, episode.ID); err != nil {
		t.Fatal(err)
	}
	if err := database.SaveBangumiToken(bound.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	if err := database.EnqueueBangumiOutbox(bound.ID, episode.ID); err != nil {
		t.Fatal(err)
	}

	var patched atomic.Int32
	sync := newTestSync(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/v0/me":
			_, _ = w.Write([]byte(`{"id":1}`))
		case r.URL.Path == "/v0/episodes":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"data": []BangumiEpisode{{ID: 1, Ep: 1, Sort: 1}},
			})
		case strings.HasPrefix(r.URL.Path, "/v0/users/-/collections/") && r.Method == http.MethodGet:
			_, _ = w.Write([]byte(`{"subject_id":202}`))
		case strings.HasSuffix(r.URL.Path, "/episodes") && r.Method == http.MethodPatch:
			patched.Add(1)
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	sync.Drain()

	rows, err := database.ListBangumiOutbox(10)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 0 {
		t.Fatalf("no-token rows should be deleted and bound row drained, got %#v", rows)
	}
	if patched.Load() != 1 {
		t.Fatalf("bound user should still PATCH, got %d", patched.Load())
	}
}

// ---------------------------------------------------------------------------
// FWG：出站队列单消费者、分组、退避与条件绑定（第 5.4 节 T4）。
// ---------------------------------------------------------------------------

// fwgFakeBangumi 可编程的 Bangumi mock：统计每类请求次数、记录 PATCH 章节，
// 章节 ID = subject*1000 + 集号；hook 返回 true 表示已自行响应。
type fwgFakeBangumi struct {
	mu       sync.Mutex
	counts   map[string]int
	tokens   map[string]int
	patches  [][]int
	subjects map[int]int // subject -> 本篇集数
	hook     func(w http.ResponseWriter, r *http.Request, key string) bool
}

func (f *fwgFakeBangumi) count(key string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.counts[key]
}

func (f *fwgFakeBangumi) total() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := 0
	for _, v := range f.counts {
		n += v
	}
	return n
}

func (f *fwgFakeBangumi) patchSizes() []int {
	f.mu.Lock()
	defer f.mu.Unlock()
	sizes := make([]int, 0, len(f.patches))
	for _, p := range f.patches {
		sizes = append(sizes, len(p))
	}
	return sizes
}

func fwgKey(r *http.Request) string {
	path := r.URL.Path
	switch {
	case path == "/v0/me":
		return "me"
	case path == "/v0/episodes":
		return "episodes"
	case strings.HasSuffix(path, "/episodes") && r.Method == http.MethodPatch:
		return "patch"
	case strings.HasSuffix(path, "/episodes"):
		return "collection-episodes"
	case strings.HasPrefix(path, "/v0/users/-/collections/"):
		return "collection-" + strings.ToLower(r.Method)
	}
	return r.Method + " " + path
}

func newFWGSync(t *testing.T, fake *fwgFakeBangumi) *BangumiSync {
	t.Helper()
	if fake.counts == nil {
		fake.counts = make(map[string]int)
	}
	if fake.tokens == nil {
		fake.tokens = make(map[string]int)
	}
	if fake.subjects == nil {
		fake.subjects = make(map[int]int)
	}
	return newTestSync(t, func(w http.ResponseWriter, r *http.Request) {
		key := fwgKey(r)
		fake.mu.Lock()
		fake.counts[key]++
		fake.tokens[strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")]++
		hook := fake.hook
		fake.mu.Unlock()
		if hook != nil && hook(w, r, key) {
			return
		}
		switch key {
		case "me":
			_, _ = w.Write([]byte(`{"id":1}`))
		case "episodes":
			subject, _ := strconv.Atoi(r.URL.Query().Get("subject_id"))
			offset, _ := strconv.Atoi(r.URL.Query().Get("offset"))
			fake.mu.Lock()
			n := fake.subjects[subject]
			fake.mu.Unlock()
			items := make([]BangumiEpisode, 0)
			for ep := offset + 1; ep <= n && ep <= offset+200; ep++ {
				items = append(items, BangumiEpisode{ID: subject*1000 + ep, Ep: float64(ep), Sort: float64(ep)})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"data": items})
		case "collection-get":
			_, _ = w.Write([]byte(`{"type":3}`))
		case "patch":
			var body struct {
				EpisodeID []int `json:"episode_id"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			fake.mu.Lock()
			fake.patches = append(fake.patches, body.EpisodeID)
			fake.mu.Unlock()
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	})
}

// fwgSeedAnime 建一部带 count 集的番剧并登记到 fake 的章节表。
func fwgSeedAnime(t *testing.T, fake *fwgFakeBangumi, bangumiID, count int) (models.Anime, []models.Episode) {
	t.Helper()
	anime, err := database.CreateAnime(&models.Anime{
		Title:     fmt.Sprintf("FWG-%d", bangumiID),
		BangumiID: bangumiID,
		EpCount:   count,
	})
	if err != nil {
		t.Fatal(err)
	}
	episodes := make([]models.Episode, count)
	for i := range episodes {
		episodes[i] = models.Episode{EpNumber: i + 1, FilePath: fmt.Sprintf("fwg-%d-%03d.mp4", bangumiID, i+1)}
	}
	if err := database.SyncEpisodes(anime.ID, episodes); err != nil {
		t.Fatal(err)
	}
	listed, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil || len(listed) != count {
		t.Fatalf("seed episodes: %v len=%d", err, len(listed))
	}
	if fake != nil {
		if fake.subjects == nil {
			fake.subjects = make(map[int]int)
		}
		fake.subjects[bangumiID] = count
	}
	return *anime, listed
}

// fwgWatchAll 以本地上报路径标记已看（同事务入队）。
func fwgWatchAll(t *testing.T, userID int64, episodes []models.Episode) {
	t.Helper()
	for _, episode := range episodes {
		if _, err := database.SaveReportedProgress(userID, episode.ID, 30, true); err != nil {
			t.Fatal(err)
		}
	}
}

func fwgOutboxCount(t *testing.T) int {
	t.Helper()
	var n int
	if err := database.DB.QueryRow("SELECT COUNT(*) FROM bangumi_sync_outbox").Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func fwgOutboxIDs(t *testing.T) []int64 {
	t.Helper()
	rows, err := database.DB.Query("SELECT id FROM bangumi_sync_outbox ORDER BY id")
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

func fwgWaitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timeout waiting for %s", what)
}

// fwgFakeClock 把退避时钟换成可推进的假时钟。
func fwgFakeClock(bs *BangumiSync) *atomic.Int64 {
	var now atomic.Int64
	now.Store(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC).UnixNano())
	bs.now = func() time.Time { return time.Unix(0, now.Load()).UTC() }
	return &now
}

func fwgStartRun(t *testing.T, bs *BangumiSync) (context.CancelFunc, chan struct{}) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		bs.Run(ctx)
		close(done)
	}()
	t.Cleanup(func() {
		cancel()
		select {
		case <-done:
		case <-time.After(15 * time.Second):
			t.Error("Run did not exit after cancel")
		}
	})
	return cancel, done
}

func TestFWGWakeDrains501HealthyTasks(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	fwgStartRun(t, bs)
	// 等启动轮（空队列）结束：空队列不发任何请求。
	time.Sleep(100 * time.Millisecond)
	if fake.total() != 0 {
		t.Fatalf("empty queue must not hit upstream, got %d", fake.total())
	}

	// 501 条：21 部 × 24 集取前 501 集（最后一部 21 集），全部经本地上报同事务入队。
	remaining := 501
	for i := 0; remaining > 0; i++ {
		n := 24
		if remaining < n {
			n = remaining
		}
		_, eps := fwgSeedAnime(t, fake, 7100+i, n)
		fwgWatchAll(t, user.ID, eps)
		remaining -= n
	}
	if got := fwgOutboxCount(t); got != 501 {
		t.Fatalf("seeded %d tasks, want 501", got)
	}
	bs.Wake()
	fwgWaitFor(t, "501 tasks drained by one Wake", func() bool { return fwgOutboxCount(t) == 0 })
	if got := fake.count("me"); got != 1 {
		t.Fatalf("GetMe once per user per round, got %d", got)
	}
	// 同组每页一次：第 21 部跨第 1、2 页（前 500 条 = 20×24 + 20），故 21 组共 22 次。
	if got := fake.count("episodes"); got != 22 {
		t.Fatalf("chapter list once per group per page, got %d", got)
	}
	patched := 0
	for _, n := range fake.patchSizes() {
		if n > 20 {
			t.Fatalf("PATCH carried %d chapters, max 20", n)
		}
		patched += n
	}
	if patched != 501 {
		t.Fatalf("patched %d chapters, want 501", patched)
	}
}

func TestFWGDrain1001TasksAcrossPagesInOneRound(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 7201, 1001)
	fwgWatchAll(t, user.ID, eps)
	bs.Drain()
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("1001 tasks should drain in one Drain, left %d", got)
	}
	if got := fake.count("me"); got != 1 {
		t.Fatalf("GetMe once per round across 3 pages, got %d", got)
	}
	// 3 页（500/500/1）各取一次章节表。
	if got := fake.count("episodes"); got < 3 {
		t.Fatalf("expected chapter list per page, got %d requests", got)
	}
}

func TestFWGFirstPageFailuresDoNotStarveLaterPage(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	clock := fwgFakeClock(bs)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, bad := fwgSeedAnime(t, fake, 7301, 500)
	_, good := fwgSeedAnime(t, fake, 7302, 1)
	fwgWatchAll(t, user.ID, bad)
	fwgWatchAll(t, user.ID, good)
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "episodes" && r.URL.Query().Get("subject_id") == "7301" {
			w.WriteHeader(http.StatusInternalServerError)
			return true
		}
		return false
	}

	bs.Drain()
	if got := fwgOutboxCount(t); got != 500 {
		t.Fatalf("failed group must stay (500), later page must drain; left %d", got)
	}
	if sizes := fake.patchSizes(); len(sizes) != 1 || sizes[0] != 1 {
		t.Fatalf("page 2 healthy task should PATCH once, got %v", sizes)
	}
	if delay, ok := bs.nextRetryDelay(); !ok || delay != 30*time.Second {
		t.Fatalf("failed group should retry in 30s, got %v ok=%v", delay, ok)
	}

	// 未到期：重复唤醒跳过失败组，不再请求章节表。
	before := fake.count("episodes")
	bs.Drain()
	if got := fake.count("episodes"); got != before {
		t.Fatalf("backoff group must be skipped before due, episodes %d -> %d", before, got)
	}
	// 到期后重试，并按 60s 递增退避。
	clock.Add(int64(31 * time.Second))
	bs.Drain()
	if got := fake.count("episodes"); got != before+1 {
		t.Fatalf("due group should retry once, episodes %d -> %d", before, got)
	}
	if delay, ok := bs.nextRetryDelay(); !ok || delay != 60*time.Second {
		t.Fatalf("second failure should back off 60s, got %v ok=%v", delay, ok)
	}
	// 恢复后成功并清退避。
	fake.hook = nil
	clock.Add(int64(61 * time.Second))
	bs.Drain()
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("recovered group should drain, left %d", got)
	}
	if _, ok := bs.nextRetryDelay(); ok {
		t.Fatal("success must clear backoff (no idle spin)")
	}
}

func TestFWGRetryDelaySchedule(t *testing.T) {
	want := []time.Duration{30 * time.Second, 60 * time.Second, 120 * time.Second, 240 * time.Second, 300 * time.Second, 300 * time.Second}
	for i, expected := range want {
		if got := fwgRetryDelay(i + 1); got != expected {
			t.Fatalf("failure %d delay=%v want %v", i+1, got, expected)
		}
	}
}

func TestFWGSameAnime24EpisodesOneChapterListTwoPatches(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 7401, 24)
	fwgWatchAll(t, user.ID, eps)
	bs.Drain()
	if got := fake.count("episodes"); got != 1 {
		t.Fatalf("same anime should list chapters once, got %d", got)
	}
	if got := fake.count("collection-get"); got != 1 {
		t.Fatalf("EnsureCollection once per group, got %d", got)
	}
	if sizes := fake.patchSizes(); len(sizes) != 2 || sizes[0] != 20 || sizes[1] != 4 {
		t.Fatalf("24 chapters should PATCH as 20+4, got %v", sizes)
	}
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("all acked, left %d", got)
	}
}

func TestFWGSecondChunkFailureKeepsUnsentChunk(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 7501, 24)
	fwgWatchAll(t, user.ID, eps)
	var patchN atomic.Int32
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "patch" && patchN.Add(1) == 2 {
			w.WriteHeader(http.StatusBadGateway)
			return true
		}
		return false
	}
	bs.Drain()
	rows, err := database.ListBangumiOutbox(50)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 4 {
		t.Fatalf("first chunk acked, failed chunk (4) kept; got %d rows", len(rows))
	}
	kept := map[int64]bool{}
	for _, row := range rows {
		kept[row.EpisodeID] = true
	}
	for _, ep := range eps[20:] {
		if !kept[ep.ID] {
			t.Fatalf("episode %d (ep %d) of failed chunk should be kept", ep.ID, ep.EpNumber)
		}
	}
}

func TestFWGRateLimitPausesUserAndBacksOff(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	clock := fwgFakeClock(bs)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, a := fwgSeedAnime(t, fake, 7601, 2)
	_, b := fwgSeedAnime(t, fake, 7602, 2)
	fwgWatchAll(t, user.ID, a)
	fwgWatchAll(t, user.ID, b)
	var limited atomic.Bool
	limited.Store(true)
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "episodes" && limited.Load() {
			w.WriteHeader(http.StatusTooManyRequests)
			return true
		}
		return false
	}
	bs.Drain()
	// 429 暂停该用户本轮：第二组不再请求。
	if got := fake.count("episodes"); got != 1 {
		t.Fatalf("429 should pause the user for this round, episodes=%d", got)
	}
	if got := fwgOutboxCount(t); got != 4 {
		t.Fatalf("429 keeps tasks, left %d", got)
	}
	if _, ok, _ := database.GetBangumiToken(user.ID); !ok {
		t.Fatal("429 must not unbind")
	}
	total := fake.total()
	bs.Wake()
	bs.Drain()
	if fake.total() != total {
		t.Fatalf("user in backoff must be skipped by new Wake/Drain, requests %d -> %d", total, fake.total())
	}
	limited.Store(false)
	clock.Add(int64(31 * time.Second))
	bs.Drain()
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("after backoff the user should drain, left %d", got)
	}
}

func TestFWGOldUnauthorizedAfterRebindKeepsNewBinding(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "old-pat"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 7701, 3)
	fwgWatchAll(t, user.ID, eps)
	oldIDs := fwgOutboxIDs(t)
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "me" && r.Header.Get("Authorization") == "Bearer old-pat" {
			// 旧 token 请求在途时用户换绑新 PAT，随后旧请求返回 401。
			if err := database.BindAndSeed(user.ID, "new-pat"); err != nil {
				t.Errorf("rebind: %v", err)
			}
			w.WriteHeader(http.StatusUnauthorized)
			return true
		}
		return false
	}
	bs.Drain()
	token, ok, err := database.GetBangumiToken(user.ID)
	if err != nil || !ok || token != "new-pat" {
		t.Fatalf("new binding must survive old 401, token=%q ok=%v err=%v", token, ok, err)
	}
	newIDs := fwgOutboxIDs(t)
	if len(newIDs) != 3 {
		t.Fatalf("new queue must be kept, got %v", newIDs)
	}
	if newIDs[0] <= oldIDs[len(oldIDs)-1] {
		t.Fatalf("rebind should rebuild queue IDs, old=%v new=%v", oldIDs, newIDs)
	}
	if fake.count("patch") != 0 || fake.tokens["new-pat"] != 0 {
		t.Fatalf("old batch must stop after mismatch, patches=%d newTokenRequests=%d", fake.count("patch"), fake.tokens["new-pat"])
	}
	// 新绑定由下一轮处理。
	fake.hook = nil
	bs.Drain()
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("next round should drain with new binding, left %d", got)
	}
}

func TestFWGSameBindingUnauthorizedClearsBindingAndQueue(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "dead"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 7702, 2)
	fwgWatchAll(t, user.ID, eps)
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "patch" {
			w.WriteHeader(http.StatusUnauthorized)
			return true
		}
		return false
	}
	bs.Drain()
	if _, ok, _ := database.GetBangumiToken(user.ID); ok {
		t.Fatal("same-binding 401 should unbind")
	}
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("same-binding 401 should clear queue, left %d", got)
	}
}

func TestFWGLateOldSuccessDoesNotAckRebuiltQueue(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "old-pat"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 7801, 2)
	fwgWatchAll(t, user.ID, eps)
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "patch" && r.Header.Get("Authorization") == "Bearer old-pat" {
			// 旧 PATCH 在途时换绑（同 PAT 也重建队列 ID），旧成功迟到。
			if err := database.BindAndSeed(user.ID, "old-pat"); err != nil {
				t.Errorf("rebind: %v", err)
			}
			w.WriteHeader(http.StatusNoContent)
			return true
		}
		return false
	}
	bs.Drain()
	if got := fwgOutboxCount(t); got != 2 {
		t.Fatalf("late old success must not ACK rebuilt queue, left %d", got)
	}
}

func TestFWGNoPATClearsOnlyOrphanRowsWithoutHTTP(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	_, eps := fwgSeedAnime(t, fake, 7901, 1)
	if err := database.EnqueueBangumiOutbox(user.ID, eps[0].ID); err != nil {
		t.Fatal(err)
	}
	bs.Drain()
	if fake.total() != 0 {
		t.Fatalf("no PAT must not hit upstream, got %d", fake.total())
	}
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("orphan rows should be cleared, left %d", got)
	}
}

func TestFWGUnmappedAnimeDeletesWithoutChapterCalls(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	anime, err := database.CreateAnime(&models.Anime{Title: "NoMap", EpCount: 1})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: "n.mp4"}}); err != nil {
		t.Fatal(err)
	}
	eps, _ := database.ListEpisodesByAnimeID(anime.ID)
	if err := database.EnqueueBangumiOutbox(user.ID, eps[0].ID); err != nil {
		t.Fatal(err)
	}
	bs.Drain()
	if fake.count("episodes") != 0 || fake.count("collection-get") != 0 || fake.count("patch") != 0 {
		t.Fatalf("no mapping must not list chapters/ensure/patch: %v", fake.counts)
	}
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("unmapped task should be conditionally deleted, left %d", got)
	}
}

func TestFWGChapterListFailureIsNotUnmapped(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 7951, 1)
	fwgWatchAll(t, user.ID, eps)
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "episodes" {
			w.WriteHeader(http.StatusNotFound)
			return true
		}
		return false
	}
	bs.Drain()
	if got := fwgOutboxCount(t); got != 1 {
		t.Fatalf("chapter read failure must keep the task, left %d", got)
	}
	if fake.count("collection-get") != 0 {
		t.Fatal("failed chapter read must not EnsureCollection")
	}
}

func TestFWGRunConsumesPersistedTasksAfterRestart(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 8001, 3)
	fwgWatchAll(t, user.ID, eps)
	// 模拟上个进程入队后退出：新实例无 Wake，仅凭启动立即扫描消费持久记录。
	bs := newFWGSync(t, fake)
	fwgStartRun(t, bs)
	fwgWaitFor(t, "restart drains persisted tasks", func() bool { return fwgOutboxCount(t) == 0 })
}

func TestFWGRunCancelStopsBeforeNextRequest(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 8101, 1)
	fwgWatchAll(t, user.ID, eps)
	inMe := make(chan struct{})
	release := make(chan struct{})
	var once atomic.Bool
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "me" && once.CompareAndSwap(false, true) {
			close(inMe)
			<-release
		}
		return false
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		bs.Run(ctx)
		close(done)
	}()
	<-inMe
	cancel()
	close(release)
	select {
	case <-done:
	case <-time.After(15 * time.Second):
		t.Fatal("Run should exit after cancel")
	}
	if fake.count("episodes") != 0 || fake.count("patch") != 0 {
		t.Fatalf("no request should start after cancel: %v", fake.counts)
	}
	if got := fwgOutboxCount(t); got != 1 {
		t.Fatalf("task must stay after shutdown, left %d", got)
	}
}

func TestFWGWakeCoalescesAndNeverBlocks(t *testing.T) {
	bs := NewBangumiSync(NewBangumiService())
	done := make(chan struct{})
	go func() {
		for i := 0; i < 1000; i++ {
			bs.Wake()
		}
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Wake must never block")
	}
	if len(bs.wake) != 1 || cap(bs.wake) != 1 {
		t.Fatalf("wake should coalesce into capacity 1, len=%d cap=%d", len(bs.wake), cap(bs.wake))
	}
	var nilSync *BangumiSync
	nilSync.Wake()
}

func TestFWGRoundPanicRecoversAndSchedulesRetry(t *testing.T) {
	user := setupSyncDB(t)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, nil, 8201, 1)
	fwgWatchAll(t, user.ID, eps)
	// bangumi 为 nil：GetMe 解引用 panic。
	bs := NewBangumiSync(nil)
	bs.interval = 0
	bs.Drain()
	if delay, ok := bs.nextRetryDelay(); !ok || delay <= 0 {
		t.Fatalf("panic round should schedule a retry, delay=%v ok=%v", delay, ok)
	}
	finished := make(chan struct{})
	go func() {
		bs.Drain() // drainMu 必须已解锁
		close(finished)
	}()
	select {
	case <-finished:
	case <-time.After(5 * time.Second):
		t.Fatal("drainMu left locked after panic")
	}
	if got := fwgOutboxCount(t); got != 1 {
		t.Fatalf("panic must keep the task, left %d", got)
	}
}

func TestFWGConcurrentReportsWakeDrainAndRun(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 8301, 40)
	fwgStartRun(t, bs)
	var wg sync.WaitGroup
	for i := range eps {
		wg.Add(1)
		go func(ep models.Episode) {
			defer wg.Done()
			wake, err := database.SaveReportedProgress(user.ID, ep.ID, 10, true)
			if err != nil {
				t.Error(err)
				return
			}
			if wake {
				bs.Wake()
			}
		}(eps[i])
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		bs.Drain()
	}()
	wg.Wait()
	fwgWaitFor(t, "concurrent reports drained", func() bool { return fwgOutboxCount(t) == 0 })
	seen := map[int]int{}
	fake.mu.Lock()
	for _, p := range fake.patches {
		for _, id := range p {
			seen[id]++
		}
	}
	fake.mu.Unlock()
	if len(seen) != 40 {
		t.Fatalf("every chapter should be patched, got %d distinct", len(seen))
	}
}

func TestFWGInboundOldUnauthorizedAfterRebindReturnsBindingChanged(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "old-pat"); err != nil {
		t.Fatal(err)
	}
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "me" {
			if err := database.BindAndSeed(user.ID, "new-pat"); err != nil {
				t.Errorf("rebind: %v", err)
			}
			w.WriteHeader(http.StatusUnauthorized)
			return true
		}
		return false
	}
	if _, err := bs.SyncInbound(user.ID); !errors.Is(err, ErrBindingChanged) {
		t.Fatalf("old 401 after rebind should be ErrBindingChanged, got %v", err)
	}
	if token, ok, _ := database.GetBangumiToken(user.ID); !ok || token != "new-pat" {
		t.Fatalf("new binding must survive, token=%q ok=%v", token, ok)
	}
}

func TestFWGInboundSameBindingUnauthorizedUnbinds(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "dead"); err != nil {
		t.Fatal(err)
	}
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		w.WriteHeader(http.StatusUnauthorized)
		return true
	}
	if _, err := bs.SyncInbound(user.ID); !errors.Is(err, ErrBangumiUnauthorized) {
		t.Fatalf("same binding 401 should map to ErrBangumiUnauthorized, got %v", err)
	}
	if _, ok, _ := database.GetBangumiToken(user.ID); ok {
		t.Fatal("same binding 401 should unbind")
	}
}

func TestFWGInboundBindingChangedMidwayStopsWrites(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "old-pat"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 8401, 2)
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key == "collection-episodes" {
			if err := database.BindAndSeed(user.ID, "new-pat"); err != nil {
				t.Errorf("rebind: %v", err)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"data": []BangumiEpisodeCollection{
				{Episode: BangumiEpisode{ID: 1, Ep: 1, Sort: 1}, Type: 2},
				{Episode: BangumiEpisode{ID: 2, Ep: 2, Sort: 2}, Type: 2},
			}})
			return true
		}
		return false
	}
	if _, err := bs.SyncInbound(user.ID); !errors.Is(err, ErrBindingChanged) {
		t.Fatalf("binding change mid inbound should stop with ErrBindingChanged, got %v", err)
	}
	for _, ep := range eps {
		progress, err := database.GetProgress(user.ID, ep.ID)
		if err != nil {
			t.Fatal(err)
		}
		if progress.Watched {
			t.Fatalf("stale inbound must not mark episode %d", ep.EpNumber)
		}
	}
}

func TestFWGInboundMarksWithoutEchoAndSkips404(t *testing.T) {
	user := setupSyncDB(t)
	fake := &fwgFakeBangumi{}
	bs := newFWGSync(t, fake)
	if err := database.BindAndSeed(user.ID, "tok"); err != nil {
		t.Fatal(err)
	}
	_, eps := fwgSeedAnime(t, fake, 8501, 2)
	fwgSeedAnime(t, fake, 8502, 1)
	if err := database.UpsertProgress(user.ID, eps[0].ID, 42, false); err != nil {
		t.Fatal(err)
	}
	fake.hook = func(w http.ResponseWriter, r *http.Request, key string) bool {
		if key != "collection-episodes" {
			return false
		}
		if strings.Contains(r.URL.Path, "/8502/") {
			w.WriteHeader(http.StatusNotFound)
			return true
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"data": []BangumiEpisodeCollection{
			{Episode: BangumiEpisode{ID: 1, Ep: 1, Sort: 1}, Type: 2},
		}})
		return true
	}
	result, err := bs.SyncInbound(user.ID)
	if err != nil {
		t.Fatal(err)
	}
	if result.EpisodesMarked != 1 {
		t.Fatalf("inbound result = %#v", result)
	}
	progress, _ := database.GetProgress(user.ID, eps[0].ID)
	if !progress.Watched || progress.Position != 42 {
		t.Fatalf("inbound should mark watched and keep breakpoint, got %#v", progress)
	}
	if got := fwgOutboxCount(t); got != 0 {
		t.Fatalf("inbound must not enqueue (no echo), got %d", got)
	}
}
