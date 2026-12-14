package handlers

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"

	"fan-web/database"
	"fan-web/middleware"
	"fan-web/models"
	"fan-web/services"
	"fan-web/utils"
)

func setupRBAC(t *testing.T) (*httptest.ResponseRecorder, *gin.Engine, *services.AuthService, *models.User) {
	t.Helper()
	gin.SetMode(gin.TestMode)
	dbPath := filepath.Join(t.TempDir(), "rbac.db")
	if err := database.Init(dbPath); err != nil {
		t.Fatal(err)
	}
	var libraryHandler *LibraryHandler
	t.Cleanup(func() {
		waitLibraryJobIdle(t, libraryHandler)
		if database.DB != nil {
			_ = database.DB.Close()
		}
	})
	if err := database.InitAdmin("admin", "password"); err != nil {
		t.Fatal(err)
	}
	admin, err := database.GetUserByUsername("admin")
	if err != nil {
		t.Fatal(err)
	}
	auth := services.NewAuthService("rbac-secret", 24*60*60*1e9)
	rootPath := t.TempDir()
	scanner := services.NewScannerService(rootPath)
	bangumiService := services.NewBangumiService()
	animeHandler := NewAnimeHandler(bangumiService, scanner)
	episodeHandler := NewEpisodeHandler(auth, scanner)
	libraryHandler = NewLibraryHandler(services.NewLibraryService(bangumiService, rootPath))
	bangumiHandler := NewBangumiHandler(bangumiService)

	router := gin.New()
	protected := router.Group("/api")
	protected.Use(middleware.JWTAuth(auth))
	protected.GET("/animes", animeHandler.List)
	protected.GET("/progress/:episode_id", episodeHandler.GetProgress)
	protected.POST("/progress/:episode_id", episodeHandler.ReportProgress)
	manager := protected.Group("")
	manager.Use(middleware.RequireAdmin)
	manager.POST("/animes", animeHandler.Create)
	manager.PUT("/animes/:id", animeHandler.Update)
	manager.DELETE("/animes/:id", animeHandler.Delete)
	manager.POST("/animes/:id/scan", animeHandler.Scan)
	manager.POST("/library/scan", libraryHandler.Scan)
	manager.GET("/bangumi/search", bangumiHandler.Search)
	manager.GET("/bangumi/subject/:id", bangumiHandler.Subject)

	return httptest.NewRecorder(), router, auth, admin
}

func doRBACRequest(t *testing.T, router *gin.Engine, token string, method, path string, body []byte) int {
	t.Helper()
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(method, path, bytes.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	router.ServeHTTP(recorder, request)
	var response struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	return response.Code
}

func TestOrdinaryUserDeniedFromWriteEndpoints(t *testing.T) {
	_, router, auth, admin := setupRBAC(t)
	ordinary, err := database.CreateUser("ordinary", "password", false)
	if err != nil {
		t.Fatal(err)
	}
	ordinaryToken, _, err := auth.IssueToken(*ordinary)
	if err != nil {
		t.Fatal(err)
	}

	_, beforeCount, err := database.ListAnimes(1, 100, "", ordinary.ID)
	if err != nil {
		t.Fatal(err)
	}
	anime, err := database.CreateAnime(&models.Anime{Title: "RBAC Anime"})
	if err != nil {
		t.Fatal(err)
	}
	animeID := strconv.FormatInt(anime.ID, 10)

	// 五个写接口全部返回 2002，且不新增/修改/删除番剧。
	createBody := []byte(`{"bangumi_id":1,"file_path":"dir"}`)
	if code := doRBACRequest(t, router, ordinaryToken, http.MethodPost, "/api/animes", createBody); code != 2002 {
		t.Fatalf("POST /animes expected 2002, got %d", code)
	}
	updateBody := []byte(`{"title":"Hacked","ep_count":9,"file_path":"dir"}`)
	if code := doRBACRequest(t, router, ordinaryToken, http.MethodPut, "/api/animes/"+animeID, updateBody); code != 2002 {
		t.Fatalf("PUT /animes/:id expected 2002, got %d", code)
	}
	if code := doRBACRequest(t, router, ordinaryToken, http.MethodDelete, "/api/animes/"+animeID, nil); code != 2002 {
		t.Fatalf("DELETE /animes/:id expected 2002, got %d", code)
	}
	if code := doRBACRequest(t, router, ordinaryToken, http.MethodPost, "/api/animes/"+animeID+"/scan", nil); code != 2002 {
		t.Fatalf("POST /animes/:id/scan expected 2002, got %d", code)
	}
	if code := doRBACRequest(t, router, ordinaryToken, http.MethodPost, "/api/library/scan", nil); code != 2002 {
		t.Fatalf("POST /library/scan expected 2002, got %d", code)
	}
	if code := doRBACRequest(t, router, ordinaryToken, http.MethodGet, "/api/bangumi/search?keyword=test", nil); code != 2002 {
		t.Fatalf("GET /bangumi/search expected 2002, got %d", code)
	}
	if code := doRBACRequest(t, router, ordinaryToken, http.MethodGet, "/api/bangumi/subject/1", nil); code != 2002 {
		t.Fatalf("GET /bangumi/subject/:id expected 2002, got %d", code)
	}

	_, afterCount, err := database.ListAnimes(1, 100, "", ordinary.ID)
	if err != nil {
		t.Fatal(err)
	}
	if afterCount != beforeCount+1 {
		t.Fatalf("rejected requests must not create/modify/delete anime, got %d initially vs %d after", beforeCount, afterCount)
	}
	updated, err := database.GetAnimeByID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	if updated.Title != "RBAC Anime" || updated.EpCount != 0 {
		t.Fatalf("anime must not be modified by rejected request: %+v", updated)
	}

	// 管理员对应调用能进入（无 Bangumi 数据时返回内部错误，但不会是 2002）。
	adminToken, _, err := auth.IssueToken(*admin)
	if err != nil {
		t.Fatal(err)
	}
	adminChecks := []struct {
		method string
		path   string
		body   []byte
	}{
		{method: http.MethodPost, path: "/api/animes", body: []byte(`{}`)},
		{method: http.MethodPut, path: "/api/animes/0", body: updateBody},
		{method: http.MethodPost, path: "/api/animes/99999/scan"},
		{method: http.MethodPost, path: "/api/library/scan"},
		{method: http.MethodGet, path: "/api/bangumi/search"},
		{method: http.MethodGet, path: "/api/bangumi/subject/0"},
	}
	for _, check := range adminChecks {
		if code := doRBACRequest(t, router, adminToken, check.method, check.path, check.body); code == 2002 {
			t.Fatalf("admin must enter %s %s", check.method, check.path)
		}
	}
	if code := doRBACRequest(t, router, adminToken, http.MethodDelete, "/api/animes/"+animeID, nil); code != 0 {
		t.Fatalf("admin DELETE /animes/:id expected success code 0, got %d", code)
	}
}

func TestOrdinaryUserCanReadAndWriteOwnProgress(t *testing.T) {
	_, router, auth, _ := setupRBAC(t)
	ordinary, err := database.CreateUser("reader", "password", false)
	if err != nil {
		t.Fatal(err)
	}
	token, _, err := auth.IssueToken(*ordinary)
	if err != nil {
		t.Fatal(err)
	}
	anime, err := database.CreateAnime(&models.Anime{Title: "Readable Anime"})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: "e01.mp4"}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(episodes) != 1 {
		t.Fatalf("expected one episode, got %d", len(episodes))
	}

	// 读取番剧列表（普通用户可读）。
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodGet, "/api/animes", nil)
	request.Header.Set("Authorization", "Bearer "+token)
	router.ServeHTTP(recorder, request)
	var listResp struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &listResp); err != nil {
		t.Fatal(err)
	}
	if listResp.Code != 0 {
		t.Fatalf("ordinary user should read anime list, got %d", listResp.Code)
	}

	episodeID := strconv.FormatInt(episodes[0].ID, 10)
	progressBody := []byte(`{"position":123,"watched":false}`)
	if code := doRBACRequest(t, router, token, http.MethodPost, "/api/progress/"+episodeID, progressBody); code != 0 {
		t.Fatalf("ordinary user should report own progress, got %d", code)
	}

	progressRecorder := httptest.NewRecorder()
	progressRequest := httptest.NewRequest(http.MethodGet, "/api/progress/"+episodeID, nil)
	progressRequest.Header.Set("Authorization", "Bearer "+token)
	router.ServeHTTP(progressRecorder, progressRequest)
	var progressResp struct {
		Code int `json:"code"`
		Data struct {
			Position int `json:"position"`
		} `json:"data"`
	}
	if err := json.Unmarshal(progressRecorder.Body.Bytes(), &progressResp); err != nil {
		t.Fatal(err)
	}
	if progressResp.Code != 0 || progressResp.Data.Position != 123 {
		t.Fatalf("ordinary user should read own progress, got %s", progressRecorder.Body.String())
	}
}

// fwhSetupProductionRoutes 按 backend/main.go 生产分组挂载：protected = JWTAuth，
// admin = protected.Group("/admin") + RequireAdmin（清理路由所在），catalogRead = JWTOrAPIKeyAuth（对照组，证明 API Key 本身有效）。
// 数据：番剧目录 Show 下只剩第 4 集文件，库内第 3 集（123 秒、watched=true、一条待同步）已失效。
func fwhSetupProductionRoutes(t *testing.T) (router *gin.Engine, animeID int64, ep3 int64, ordinaryID int64, adminToken, ordinaryToken, apiKey string) {
	t.Helper()
	gin.SetMode(gin.TestMode)
	if err := database.Init(filepath.Join(t.TempDir(), "rbac-fwh.db")); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if database.DB != nil {
			_ = database.DB.Close()
		}
	})
	admin, err := database.CreateUser("fwh-admin", "password", true)
	if err != nil {
		t.Fatal(err)
	}
	ordinary, err := database.CreateUser("fwh-ordinary", "password", false)
	if err != nil {
		t.Fatal(err)
	}
	auth := services.NewAuthService("rbac-fwh-secret", 24*time.Hour)
	if adminToken, _, err = auth.IssueToken(*admin); err != nil {
		t.Fatal(err)
	}
	if ordinaryToken, _, err = auth.IssueToken(*ordinary); err != nil {
		t.Fatal(err)
	}
	apiKey = "fw_" + strings.Repeat("cd", 32)
	sum := sha256.Sum256([]byte(apiKey))
	if _, err := database.CreateAPIKey("fwh-key", hex.EncodeToString(sum[:]), apiKey[:11]+"..."+apiKey[len(apiKey)-4:], admin.ID); err != nil {
		t.Fatal(err)
	}

	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "Show"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "Show", "e04.mkv"), []byte("video"), 0o644); err != nil {
		t.Fatal(err)
	}
	anime, err := database.CreateAnime(&models.Anime{Title: "FWH Anime", FilePath: "Show"})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 3, FilePath: "e03.mkv"}, {EpNumber: 4, FilePath: "e04.mkv"}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	for _, ep := range episodes {
		if ep.EpNumber == 3 {
			ep3 = ep.ID
		}
	}
	if len(episodes) != 2 || ep3 == 0 {
		t.Fatalf("fixture episodes: %+v", episodes)
	}
	if err := database.UpsertProgress(ordinary.ID, ep3, 123, true); err != nil {
		t.Fatal(err)
	}
	if err := database.EnqueueBangumiOutbox(ordinary.ID, ep3); err != nil {
		t.Fatal(err)
	}

	animeHandler := NewAnimeHandler(services.NewBangumiService(), services.NewScannerService(root))
	router = gin.New()
	api := router.Group("/api")
	protected := api.Group("")
	protected.Use(middleware.JWTAuth(auth))
	catalogRead := api.Group("")
	catalogRead.Use(middleware.JWTOrAPIKeyAuth(auth))
	catalogRead.GET("/animes", animeHandler.List)
	admin2 := protected.Group("/admin")
	admin2.Use(middleware.RequireAdmin)
	admin2.GET("/animes/:id/missing", animeHandler.PreviewMissing)
	admin2.POST("/animes/:id/missing/cleanup", animeHandler.DeleteMissing)
	return router, anime.ID, ep3, ordinary.ID, adminToken, ordinaryToken, apiKey
}

func fwhDo(t *testing.T, router *gin.Engine, headers map[string]string, method, path string, body []byte) (int, json.RawMessage) {
	t.Helper()
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(method, path, bytes.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	for k, v := range headers {
		request.Header.Set(k, v)
	}
	router.ServeHTTP(recorder, request)
	var response struct {
		Code int             `json:"code"`
		Data json.RawMessage `json:"data"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &response); err != nil {
		t.Fatalf("decode %s %s: %q: %v", method, path, recorder.Body.String(), err)
	}
	return response.Code, response.Data
}

// fwhAssertUntouched 被拒请求不得删除任何剧集、进度或待同步行。
func fwhAssertUntouched(t *testing.T, animeID, ep3, userID int64, label string) {
	t.Helper()
	episodes, err := database.ListEpisodesByAnimeID(animeID)
	if err != nil {
		t.Fatal(err)
	}
	if len(episodes) != 2 {
		t.Fatalf("%s: 被拒请求不得删除剧集，剩余 %d", label, len(episodes))
	}
	progress, err := database.GetProgress(userID, ep3)
	if err != nil || progress == nil || progress.Position != 123 || !progress.Watched {
		t.Fatalf("%s: 被拒请求不得改动进度: %+v, %v", label, progress, err)
	}
	var pending int
	if err := database.DB.QueryRow("SELECT COUNT(*) FROM bangumi_sync_outbox WHERE episode_id = ?", ep3).Scan(&pending); err != nil {
		t.Fatal(err)
	}
	if pending != 1 {
		t.Fatalf("%s: 被拒请求不得删除待同步行，剩余 %d", label, pending)
	}
}

// TestFWHCleanupRoutesRBACMatrix 生产分组的清理路由鉴权矩阵（契约 4.1 显式清理：仅 admin 组 JWTAuth + RequireAdmin，API Key 不可调用）。
func TestFWHCleanupRoutesRBACMatrix(t *testing.T) {
	router, animeID, ep3, ordinaryID, adminToken, ordinaryToken, apiKey := fwhSetupProductionRoutes(t)
	previewPath := "/api/admin/animes/" + strconv.FormatInt(animeID, 10) + "/missing"
	cleanupPath := previewPath + "/cleanup"
	admin := map[string]string{"Authorization": "Bearer " + adminToken}
	denied := []struct {
		name    string
		headers map[string]string
		code    int
	}{
		{name: "无凭据", headers: nil, code: utils.CodeUnauthenticated},
		{name: "普通用户 JWT", headers: map[string]string{"Authorization": "Bearer " + ordinaryToken}, code: utils.CodeForbidden},
		{name: "管理员 API Key（X-API-Key）", headers: map[string]string{middleware.APIKeyHeader: apiKey}, code: utils.CodeUnauthenticated},
		{name: "管理员 API Key（Bearer fw_）", headers: map[string]string{"Authorization": "Bearer " + apiKey}, code: utils.CodeUnauthenticated},
	}

	// 对照：同一 API Key 在 catalogRead 组有效，证明清理路由拒绝来自分组而非密钥失效。
	for _, tc := range denied[2:] {
		if code, _ := fwhDo(t, router, tc.headers, http.MethodGet, "/api/animes", nil); code != utils.CodeSuccess {
			t.Fatalf("%s 应可读 GET /api/animes，got %d", tc.name, code)
		}
	}
	for _, tc := range denied {
		if code, _ := fwhDo(t, router, tc.headers, http.MethodGet, previewPath, nil); code != tc.code {
			t.Fatalf("%s GET missing 应 %d，got %d", tc.name, tc.code, code)
		}
	}

	// 管理员 JWT 可预览：只列第 3 集，附全用户进度与待同步计数。
	code, data := fwhDo(t, router, admin, http.MethodGet, previewPath, nil)
	if code != utils.CodeSuccess {
		t.Fatalf("管理员 JWT 预览应成功，got %d %s", code, data)
	}
	var preview database.MissingPreview
	if err := json.Unmarshal(data, &preview); err != nil {
		t.Fatal(err)
	}
	if preview.AnimeID != animeID || preview.Revision == "" || len(preview.Items) != 1 ||
		preview.Items[0].EpisodeID != ep3 || preview.Items[0].ProgressCount != 1 || preview.Items[0].PendingCount != 1 {
		t.Fatalf("预览应只列第 3 集及其计数: %+v", preview)
	}

	body, err := json.Marshal(map[string]any{"revision": preview.Revision, "episode_ids": []int64{ep3}})
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range denied {
		if code, _ := fwhDo(t, router, tc.headers, http.MethodPost, cleanupPath, body); code != tc.code {
			t.Fatalf("%s POST cleanup 应 %d，got %d", tc.name, tc.code, code)
		}
		fwhAssertUntouched(t, animeID, ep3, ordinaryID, tc.name)
	}

	// 管理员 JWT 携带最新快照清理成功；重放冲突且不二次删除。
	code, data = fwhDo(t, router, admin, http.MethodPost, cleanupPath, body)
	if code != utils.CodeSuccess {
		t.Fatalf("管理员 JWT 清理应成功，got %d %s", code, data)
	}
	var result struct {
		Deleted int `json:"deleted"`
	}
	if err := json.Unmarshal(data, &result); err != nil || result.Deleted != 1 {
		t.Fatalf("应删除 1 条，got %s (%v)", data, err)
	}
	if code, _ := fwhDo(t, router, admin, http.MethodPost, cleanupPath, body); code != utils.CodeInternal {
		t.Fatalf("重放清理应 9999 冲突，got %d", code)
	}
	episodes, err := database.ListEpisodesByAnimeID(animeID)
	if err != nil {
		t.Fatal(err)
	}
	if len(episodes) != 1 || episodes[0].EpNumber != 4 {
		t.Fatalf("清理后应只剩第 4 集: %+v", episodes)
	}
}
