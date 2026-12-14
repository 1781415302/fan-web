package handlers

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gin-gonic/gin"

	"fan-web/database"
	"fan-web/middleware"
	"fan-web/models"
	"fan-web/services"
)

type bangumiMeAPI struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data"`
}

func setupBangumiMe(t *testing.T, meStatus int) (*gin.Engine, *services.AuthService, *models.User, *services.BangumiService) {
	t.Helper()
	gin.SetMode(gin.TestMode)
	if err := database.Init(filepath.Join(t.TempDir(), "bangumi-me.db")); err != nil {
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

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v0/me" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if r.Header.Get("User-Agent") == "" {
			t.Error("missing User-Agent")
		}
		w.WriteHeader(meStatus)
		if meStatus == http.StatusOK {
			_, _ = w.Write([]byte(`{"id":1}`))
		}
	}))
	t.Cleanup(upstream.Close)

	bangumi := services.NewBangumiService()
	bangumi.SetBaseURL(upstream.URL)
	sync := services.NewBangumiSync(bangumi)
	handler := NewBangumiMeHandler(bangumi, sync)
	auth := services.NewAuthService("bangumi-me-secret", time.Hour)
	router := gin.New()
	protected := router.Group("/api")
	protected.Use(middleware.JWTAuth(auth))
	protected.GET("/me/bangumi", handler.Get)
	protected.PUT("/me/bangumi", handler.Put)
	protected.DELETE("/me/bangumi", handler.Delete)
	protected.POST("/me/bangumi/sync", handler.Sync)
	return router, auth, user, bangumi
}

func doBangumiMe(t *testing.T, router *gin.Engine, token, method, path string, body []byte) bangumiMeAPI {
	t.Helper()
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(method, path, bytes.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	router.ServeHTTP(recorder, request)
	if recorder.Code != http.StatusOK {
		t.Fatalf("%s %s HTTP %d body=%s", method, path, recorder.Code, recorder.Body.String())
	}
	var resp bangumiMeAPI
	if err := json.Unmarshal(recorder.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode %s: %v", recorder.Body.String(), err)
	}
	return resp
}

func TestBangumiMeUnboundOmitsSuffix(t *testing.T) {
	router, auth, user, _ := setupBangumiMe(t, http.StatusOK)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	resp := doBangumiMe(t, router, token, http.MethodGet, "/api/me/bangumi", nil)
	if resp.Code != 0 {
		t.Fatalf("code=%d message=%s", resp.Code, resp.Message)
	}
	var data map[string]any
	if err := json.Unmarshal(resp.Data, &data); err != nil {
		t.Fatal(err)
	}
	if data["linked"] != false {
		t.Fatalf("unbound linked=%v", data["linked"])
	}
	if _, ok := data["suffix"]; ok {
		t.Fatalf("unbound must omit suffix, data=%s", resp.Data)
	}
}

func TestBangumiMePut401DoesNotSave(t *testing.T) {
	router, auth, user, _ := setupBangumiMe(t, http.StatusUnauthorized)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(map[string]string{"access_token": "bad-token-xxxx"})
	resp := doBangumiMe(t, router, token, http.MethodPut, "/api/me/bangumi", body)
	if resp.Code != 1001 || resp.Message != "Bangumi 令牌无效" {
		t.Fatalf("PUT 401 got code=%d message=%q", resp.Code, resp.Message)
	}
	if _, ok, err := database.GetBangumiToken(user.ID); err != nil || ok {
		t.Fatalf("401 must not save token, ok=%v err=%v", ok, err)
	}
}

func TestBangumiMePut200SavesAndEnqueuesWatched(t *testing.T) {
	router, auth, user, _ := setupBangumiMe(t, http.StatusOK)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	anime, err := database.CreateAnime(&models.Anime{Title: "Show", BangumiID: 55, EpCount: 1})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: "01.mp4"}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	if err := database.UpsertProgress(user.ID, episodes[0].ID, 8, true); err != nil {
		t.Fatal(err)
	}

	pat := "personal-access-wxyz"
	body, _ := json.Marshal(map[string]string{"access_token": pat})
	resp := doBangumiMe(t, router, token, http.MethodPut, "/api/me/bangumi", body)
	if resp.Code != 0 {
		t.Fatalf("PUT 200 got code=%d message=%s", resp.Code, resp.Message)
	}
	saved, ok, err := database.GetBangumiToken(user.ID)
	if err != nil || !ok || saved != pat {
		t.Fatalf("token not saved, ok=%v saved=%q err=%v", ok, saved, err)
	}
	rows, err := database.ListBangumiOutbox(10)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 1 || rows[0].EpisodeID != episodes[0].ID {
		t.Fatalf("EnqueueWatchedForUser missing, rows=%#v", rows)
	}

	get := doBangumiMe(t, router, token, http.MethodGet, "/api/me/bangumi", nil)
	if get.Code != 0 {
		t.Fatalf("GET bound code=%d", get.Code)
	}
	var data map[string]any
	if err := json.Unmarshal(get.Data, &data); err != nil {
		t.Fatal(err)
	}
	if data["linked"] != true || data["suffix"] != "wxyz" {
		t.Fatalf("bound GET data=%s", get.Data)
	}
	if strings.Contains(string(get.Data), pat) {
		t.Fatalf("GET must not contain full token: %s", get.Data)
	}
	if len(data) != 2 {
		t.Fatalf("bound GET should only have linked+suffix, data=%s", get.Data)
	}

	del := doBangumiMe(t, router, token, http.MethodDelete, "/api/me/bangumi", nil)
	if del.Code != 0 {
		t.Fatalf("DELETE code=%d", del.Code)
	}
	var deleted map[string]any
	if err := json.Unmarshal(del.Data, &deleted); err != nil {
		t.Fatal(err)
	}
	if deleted["linked"] != false {
		t.Fatalf("DELETE data=%s", del.Data)
	}
	if _, ok := deleted["suffix"]; ok {
		t.Fatalf("DELETE must omit suffix, data=%s", del.Data)
	}
	if _, ok, err := database.GetBangumiToken(user.ID); err != nil || ok {
		t.Fatalf("DELETE should clear token, ok=%v err=%v", ok, err)
	}
	left, err := database.ListBangumiOutbox(10)
	if err != nil {
		t.Fatal(err)
	}
	if len(left) != 0 {
		t.Fatalf("DELETE should clear outbox, got %#v", left)
	}
}

func TestBangumiMePutRejectsEmptyAndTooLong(t *testing.T) {
	router, auth, user, _ := setupBangumiMe(t, http.StatusOK)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	empty, _ := json.Marshal(map[string]string{"access_token": "  "})
	if resp := doBangumiMe(t, router, token, http.MethodPut, "/api/me/bangumi", empty); resp.Code != 1001 {
		t.Fatalf("empty token code=%d", resp.Code)
	}
	long, _ := json.Marshal(map[string]string{"access_token": strings.Repeat("a", 513)})
	if resp := doBangumiMe(t, router, token, http.MethodPut, "/api/me/bangumi", long); resp.Code != 1001 {
		t.Fatalf("long token code=%d", resp.Code)
	}
	if _, ok, err := database.GetBangumiToken(user.ID); err != nil || ok {
		t.Fatalf("invalid PUT must not save, ok=%v err=%v", ok, err)
	}
}

func TestBangumiMeSyncUnbound(t *testing.T) {
	router, auth, user, _ := setupBangumiMe(t, http.StatusOK)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	resp := doBangumiMe(t, router, token, http.MethodPost, "/api/me/bangumi/sync", nil)
	if resp.Code != 1001 || resp.Message != "未绑定 Bangumi" {
		t.Fatalf("unbound sync code=%d message=%q", resp.Code, resp.Message)
	}
}

func TestReportProgressDoesNotRequireBangumiHTTP(t *testing.T) {
	gin.SetMode(gin.TestMode)
	if err := database.Init(filepath.Join(t.TempDir(), "progress-bangumi.db")); err != nil {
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
	anime, err := database.CreateAnime(&models.Anime{Title: "P", BangumiID: 1})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: "01.mp4"}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}))
	t.Cleanup(upstream.Close)
	bangumi := services.NewBangumiService()
	bangumi.SetBaseURL(upstream.URL)
	sync := services.NewBangumiSync(bangumi)

	auth := services.NewAuthService("progress-bangumi-secret", time.Hour)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	handler := NewEpisodeHandler(auth, services.NewScannerService(t.TempDir()))
	handler.SetBangumiSync(sync)
	router := gin.New()
	router.POST("/api/progress/:episode_id", middleware.JWTAuth(auth), handler.ReportProgress)

	body, _ := json.Marshal(map[string]any{"position": 3, "watched": true})
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodPost, "/api/progress/"+strconv.FormatInt(episodes[0].ID, 10), bytes.NewReader(body))
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("Content-Type", "application/json")
	router.ServeHTTP(recorder, request)
	if recorder.Code != http.StatusOK {
		t.Fatalf("HTTP %d body=%s", recorder.Code, recorder.Body.String())
	}
	var resp struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.Code != 0 {
		t.Fatalf("ReportProgress must succeed without Bangumi HTTP, code=%d body=%s", resp.Code, recorder.Body.String())
	}
	time.Sleep(150 * time.Millisecond)
}

// ---------------------------------------------------------------------------
// FWG：绑定写库唤醒、条件解绑、入站错误映射与本地上报不等上游（第 5.4 节 T4）。
// ---------------------------------------------------------------------------

type fwgMeEnv struct {
	router  *gin.Engine
	jwt     string
	user    *models.User
	sync    *services.BangumiSync
	episode *EpisodeHandler
}

// fwgSetupMe 组装 /me/bangumi 与 /progress 路由，上游行为由 upstream 决定。
func fwgSetupMe(t *testing.T, upstream http.HandlerFunc) fwgMeEnv {
	t.Helper()
	gin.SetMode(gin.TestMode)
	if err := database.Init(filepath.Join(t.TempDir(), "fwg-me.db")); err != nil {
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
	server := httptest.NewServer(upstream)
	t.Cleanup(server.Close)
	bangumi := services.NewBangumiService()
	bangumi.SetBaseURL(server.URL)
	sync := services.NewBangumiSync(bangumi)
	auth := services.NewAuthService("fwg-me-secret", time.Hour)
	jwt, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	me := NewBangumiMeHandler(bangumi, sync)
	episode := NewEpisodeHandler(auth, services.NewScannerService(t.TempDir()))
	episode.SetBangumiSync(sync)
	router := gin.New()
	api := router.Group("/api")
	api.Use(middleware.JWTAuth(auth))
	api.GET("/me/bangumi", me.Get)
	api.PUT("/me/bangumi", me.Put)
	api.DELETE("/me/bangumi", me.Delete)
	api.POST("/me/bangumi/sync", me.Sync)
	api.POST("/progress/:episode_id", episode.ReportProgress)
	return fwgMeEnv{router: router, jwt: jwt, user: user, sync: sync, episode: episode}
}

func fwgSeedBound(t *testing.T, bangumiID, count int) []models.Episode {
	t.Helper()
	anime, err := database.CreateAnime(&models.Anime{Title: "FWG " + strconv.Itoa(bangumiID), BangumiID: bangumiID, EpCount: count})
	if err != nil {
		t.Fatal(err)
	}
	episodes := make([]models.Episode, count)
	for i := range episodes {
		episodes[i] = models.Episode{EpNumber: i + 1, FilePath: "fwg-" + strconv.Itoa(i+1) + ".mp4"}
	}
	if err := database.SyncEpisodes(anime.ID, episodes); err != nil {
		t.Fatal(err)
	}
	listed, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	return listed
}

func fwgQueue(t *testing.T) []int64 {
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

func fwgMeOK(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/v0/me" {
		_, _ = w.Write([]byte(`{"id":1}`))
		return
	}
	w.WriteHeader(http.StatusNotFound)
}

func TestFWGReportProgressEnqueuesWithoutWaitingForUpstream(t *testing.T) {
	release := make(chan struct{})
	var hits atomic.Int32
	env := fwgSetupMe(t, func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		<-release // 上游全部挂起：GET/PATCH 永不返回直到测试结束
		w.WriteHeader(http.StatusServiceUnavailable)
	})
	episodes := fwgSeedBound(t, 61, 1)
	if err := database.BindAndSeed(env.user.ID, "pat-wait"); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	runDone := make(chan struct{})
	go func() {
		env.sync.Run(ctx)
		close(runDone)
	}()
	defer func() {
		cancel()
		close(release)
		<-runDone
	}()

	body, _ := json.Marshal(map[string]any{"position": 30, "watched": true})
	start := time.Now()
	resp := doBangumiMe(t, env.router, env.jwt, http.MethodPost, "/api/progress/"+strconv.FormatInt(episodes[0].ID, 10), body)
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("local report must not wait for upstream, took %v", elapsed)
	}
	if resp.Code != 0 || string(resp.Data) != "null" {
		t.Fatalf("report code=%d data=%s", resp.Code, resp.Data)
	}
	if ids := fwgQueue(t); len(ids) != 1 {
		t.Fatalf("report should enqueue atomically, queue=%v", ids)
	}
	progress, _ := database.GetProgress(env.user.ID, episodes[0].ID)
	if !progress.Watched || progress.Position != 30 {
		t.Fatalf("progress = %#v", progress)
	}
	// 后台确实被唤醒并在等待上游（说明请求处理与网络已解耦）。
	deadline := time.Now().Add(5 * time.Second)
	for hits.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if hits.Load() == 0 {
		t.Fatal("background consumer should be woken")
	}
}

func TestFWGReportProgressStorageFailureFailsWhole(t *testing.T) {
	env := fwgSetupMe(t, fwgMeOK)
	episodes := fwgSeedBound(t, 62, 1)
	if err := database.BindAndSeed(env.user.ID, "pat"); err != nil {
		t.Fatal(err)
	}
	if _, err := database.DB.Exec(`CREATE TRIGGER fwg_fail BEFORE INSERT ON bangumi_sync_outbox BEGIN SELECT RAISE(ABORT, 'fwg'); END`); err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(map[string]any{"position": 9, "watched": true})
	resp := doBangumiMe(t, env.router, env.jwt, http.MethodPost, "/api/progress/"+strconv.FormatInt(episodes[0].ID, 10), body)
	if resp.Code != 9999 {
		t.Fatalf("storage failure should be 9999, got %d", resp.Code)
	}
	if progress, _ := database.GetProgress(env.user.ID, episodes[0].ID); progress.Watched || progress.Position != 0 {
		t.Fatalf("progress must roll back, got %#v", progress)
	}
}

// fwgDeletingBody 在 handler 读取请求体（已过存在性校验、尚未写进度）时删除剧集，
// 真实复现“校验后被并发删除”的 FK 竞争窗口。
type fwgDeletingBody struct {
	episodeID int64
	reader    *bytes.Reader
	deleted   bool
	t         *testing.T
}

func (b *fwgDeletingBody) Read(p []byte) (int, error) {
	if !b.deleted {
		b.deleted = true
		if _, err := database.DB.Exec("DELETE FROM episodes WHERE id = ?", b.episodeID); err != nil {
			b.t.Errorf("delete episode: %v", err)
		}
	}
	return b.reader.Read(p)
}

func TestFWGReportProgressEpisodeDeletedRaceIsNotFound(t *testing.T) {
	env := fwgSetupMe(t, fwgMeOK)
	episodes := fwgSeedBound(t, 63, 1)
	if err := database.BindAndSeed(env.user.ID, "pat"); err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(map[string]any{"position": 9, "watched": true})
	body := &fwgDeletingBody{episodeID: episodes[0].ID, reader: bytes.NewReader(raw), t: t}
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodPost, "/api/progress/"+strconv.FormatInt(episodes[0].ID, 10), body)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Authorization", "Bearer "+env.jwt)
	env.router.ServeHTTP(recorder, request)
	var resp bangumiMeAPI
	if err := json.Unmarshal(recorder.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode %s: %v", recorder.Body.String(), err)
	}
	if !body.deleted {
		t.Fatal("race window was not exercised")
	}
	if resp.Code != 1002 {
		t.Fatalf("FK delete race should map to 1002, got %d message=%q", resp.Code, resp.Message)
	}
	if ids := fwgQueue(t); len(ids) != 0 {
		t.Fatalf("failed save must not leave a task, got %v", ids)
	}
}

func TestFWGBangumiMePutRebuildsQueueAndRollsBack(t *testing.T) {
	env := fwgSetupMe(t, fwgMeOK)
	episodes := fwgSeedBound(t, 64, 2)
	for _, ep := range episodes {
		if err := database.UpsertProgress(env.user.ID, ep.ID, 5, true); err != nil {
			t.Fatal(err)
		}
	}
	body, _ := json.Marshal(map[string]string{"access_token": "same-pat-1234"})
	if resp := doBangumiMe(t, env.router, env.jwt, http.MethodPut, "/api/me/bangumi", body); resp.Code != 0 {
		t.Fatalf("PUT code=%d", resp.Code)
	}
	first := fwgQueue(t)
	if len(first) != 2 {
		t.Fatalf("PUT should seed watched tasks, got %v", first)
	}
	if resp := doBangumiMe(t, env.router, env.jwt, http.MethodPut, "/api/me/bangumi", body); resp.Code != 0 {
		t.Fatalf("second PUT code=%d", resp.Code)
	}
	second := fwgQueue(t)
	if len(second) != 2 || second[0] <= first[1] {
		t.Fatalf("same PAT should rebuild queue IDs, first=%v second=%v", first, second)
	}

	if _, err := database.DB.Exec(`CREATE TRIGGER fwg_fail BEFORE INSERT ON bangumi_sync_outbox BEGIN SELECT RAISE(ABORT, 'fwg'); END`); err != nil {
		t.Fatal(err)
	}
	next, _ := json.Marshal(map[string]string{"access_token": "next-pat-5678"})
	if resp := doBangumiMe(t, env.router, env.jwt, http.MethodPut, "/api/me/bangumi", next); resp.Code != 9999 {
		t.Fatalf("bind transaction failure should be 9999, got %d", resp.Code)
	}
	token, ok, _ := database.GetBangumiToken(env.user.ID)
	if !ok || token != "same-pat-1234" {
		t.Fatalf("failed bind must keep old binding, token=%q", token)
	}
	if after := fwgQueue(t); len(after) != 2 || after[0] != second[0] {
		t.Fatalf("failed bind must keep old queue, before=%v after=%v", second, after)
	}
}

func TestFWGBangumiMeDeleteIsConditional(t *testing.T) {
	env := fwgSetupMe(t, fwgMeOK)
	episodes := fwgSeedBound(t, 65, 1)
	// 无绑定：幂等成功，并清无主遗留行。
	if err := database.EnqueueBangumiOutbox(env.user.ID, episodes[0].ID); err != nil {
		t.Fatal(err)
	}
	resp := doBangumiMe(t, env.router, env.jwt, http.MethodDelete, "/api/me/bangumi", nil)
	if resp.Code != 0 || string(resp.Data) != `{"linked":false}` {
		t.Fatalf("unbound DELETE code=%d data=%s", resp.Code, resp.Data)
	}
	if ids := fwgQueue(t); len(ids) != 0 {
		t.Fatalf("orphan rows should be cleared, got %v", ids)
	}

	// 条件解绑未命中且仍绑定着非空 PAT：报 9999，不当作解绑成功。
	if err := database.BindAndSeed(env.user.ID, "pat-keep"); err != nil {
		t.Fatal(err)
	}
	if _, err := database.DB.Exec(`CREATE TRIGGER fwg_keep BEFORE DELETE ON user_bangumi_tokens BEGIN SELECT RAISE(IGNORE); END`); err != nil {
		t.Fatal(err)
	}
	resp = doBangumiMe(t, env.router, env.jwt, http.MethodDelete, "/api/me/bangumi", nil)
	if resp.Code != 9999 || resp.Message != services.ErrBindingChanged.Error() {
		t.Fatalf("mismatched unbind should be 9999 binding-changed, got code=%d message=%q", resp.Code, resp.Message)
	}
	if _, ok, _ := database.GetBangumiToken(env.user.ID); !ok {
		t.Fatal("binding must remain")
	}
	if _, err := database.DB.Exec("DROP TRIGGER fwg_keep"); err != nil {
		t.Fatal(err)
	}
	resp = doBangumiMe(t, env.router, env.jwt, http.MethodDelete, "/api/me/bangumi", nil)
	if resp.Code != 0 {
		t.Fatalf("matched DELETE code=%d", resp.Code)
	}
	if _, ok, _ := database.GetBangumiToken(env.user.ID); ok {
		t.Fatal("matched DELETE should unbind")
	}
}

func TestFWGBangumiMeSyncMapsBindingChangedAndUnauthorized(t *testing.T) {
	var mode atomic.Int32 // 0: 旧 401 前已换绑；1: 同一绑定 401
	var userID int64
	env := fwgSetupMe(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v0/me" {
			if mode.Load() == 0 {
				if err := database.BindAndSeed(userID, "new-pat"); err != nil {
					t.Errorf("rebind: %v", err)
				}
			}
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.WriteHeader(http.StatusNotFound)
	})
	userID = env.user.ID
	if err := database.BindAndSeed(userID, "old-pat"); err != nil {
		t.Fatal(err)
	}
	resp := doBangumiMe(t, env.router, env.jwt, http.MethodPost, "/api/me/bangumi/sync", nil)
	if resp.Code != 9999 || resp.Message != services.ErrBindingChanged.Error() {
		t.Fatalf("binding changed should be 9999 + reread hint, got code=%d message=%q", resp.Code, resp.Message)
	}
	if token, ok, _ := database.GetBangumiToken(userID); !ok || token != "new-pat" {
		t.Fatalf("new binding must survive old 401, token=%q", token)
	}
	mode.Store(1)
	resp = doBangumiMe(t, env.router, env.jwt, http.MethodPost, "/api/me/bangumi/sync", nil)
	if resp.Code != 1001 || resp.Message != "Bangumi 令牌无效" {
		t.Fatalf("same-binding 401 keeps 1001 mapping, got code=%d message=%q", resp.Code, resp.Message)
	}
	if _, ok, _ := database.GetBangumiToken(userID); ok {
		t.Fatal("same-binding 401 should unbind")
	}
}
