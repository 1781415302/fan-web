package handlers

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/gin-gonic/gin"

	"fan-web/database"
	"fan-web/middleware"
	"fan-web/models"
	"fan-web/services"
)

func TestStreamRequiresTokenAndSupportsRange(t *testing.T) {
	rootPath := t.TempDir()
	videoPath := filepath.Join(rootPath, "episode.mp4")
	videoData := []byte("0123456789")
	if err := os.WriteFile(videoPath, videoData, 0o644); err != nil {
		t.Fatal(err)
	}

	databasePath := filepath.Join(t.TempDir(), "stream-test.db")
	if err := database.Init(databasePath); err != nil {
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
	anime, err := database.CreateAnime(&models.Anime{Title: "Stream Anime"})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: "episode.mp4"}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(episodes) != 1 {
		t.Fatalf("expected one episode, got %d", len(episodes))
	}

	auth := services.NewAuthService("stream-test-secret", 24*60*60*1e9)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	handler := NewEpisodeHandler(auth, services.NewScannerService(rootPath))
	gin.SetMode(gin.TestMode)
	router := gin.New()
	router.GET("/api/episodes/:id/stream", handler.Stream)
	router.GET("/api/episodes/:id/subtitles", handler.Subtitles)

	unauthenticated := httptest.NewRecorder()
	unauthenticatedRequest := httptest.NewRequest(http.MethodGet, "/api/episodes/1/stream", nil)
	router.ServeHTTP(unauthenticated, unauthenticatedRequest)
	if unauthenticated.Code != http.StatusOK {
		t.Fatalf("expected application error with HTTP 200, got %d", unauthenticated.Code)
	}
	var errorResponse struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(unauthenticated.Body.Bytes(), &errorResponse); err != nil {
		t.Fatal(err)
	}
	if errorResponse.Code != 2001 {
		t.Fatalf("expected unauthenticated code 2001, got %d", errorResponse.Code)
	}

	rangeRecorder := httptest.NewRecorder()
	rangeRequest := httptest.NewRequest(http.MethodGet, "/api/episodes/1/stream", nil)
	rangeRequest.Header.Set("Authorization", "Bearer "+token)
	rangeRequest.Header.Set("Range", "bytes=2-5")
	router.ServeHTTP(rangeRecorder, rangeRequest)
	if rangeRecorder.Code != http.StatusPartialContent {
		t.Fatalf("expected HTTP 206 for range request, got %d", rangeRecorder.Code)
	}
	if got := rangeRecorder.Header().Get("Content-Range"); got != "bytes 2-5/10" {
		t.Fatalf("unexpected Content-Range: %q", got)
	}
	if got := rangeRecorder.Body.String(); got != "2345" {
		t.Fatalf("unexpected range body: %q", got)
	}

	subtitleUnauthenticated := httptest.NewRecorder()
	subtitleUnauthenticatedRequest := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(episodes[0].ID, 10)+"/subtitles", nil)
	router.ServeHTTP(subtitleUnauthenticated, subtitleUnauthenticatedRequest)
	if subtitleUnauthenticated.Code != http.StatusOK {
		t.Fatalf("expected subtitle application error with HTTP 200, got %d", subtitleUnauthenticated.Code)
	}
	var subtitleErrorResponse struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(subtitleUnauthenticated.Body.Bytes(), &subtitleErrorResponse); err != nil {
		t.Fatal(err)
	}
	if subtitleErrorResponse.Code != 2001 {
		t.Fatalf("expected subtitle unauthenticated code 2001, got %d", subtitleErrorResponse.Code)
	}

	subtitleURL := "/api/episodes/" + strconv.FormatInt(episodes[0].ID, 10) + "/subtitles"
	subtitleRecorder := httptest.NewRecorder()
	subtitleRequest := httptest.NewRequest(http.MethodGet, subtitleURL, nil)
	subtitleRequest.Header.Set("Authorization", "Bearer "+token)
	router.ServeHTTP(subtitleRecorder, subtitleRequest)
	if subtitleRecorder.Code != http.StatusOK {
		t.Fatalf("expected empty subtitle list with HTTP 200, got %d", subtitleRecorder.Code)
	}
	var subtitleResponse struct {
		Code int                      `json:"code"`
		Data []services.SubtitleTrack `json:"data"`
	}
	if err := json.Unmarshal(subtitleRecorder.Body.Bytes(), &subtitleResponse); err != nil {
		t.Fatal(err)
	}
	if subtitleResponse.Code != 0 || len(subtitleResponse.Data) != 0 {
		t.Fatalf("expected no subtitles for MP4, got code=%d data=%#v", subtitleResponse.Code, subtitleResponse.Data)
	}

	missingTrackRecorder := httptest.NewRecorder()
	missingTrackRequest := httptest.NewRequest(http.MethodGet, subtitleURL+"?track=1", nil)
	missingTrackRequest.Header.Set("Authorization", "Bearer "+token)
	router.ServeHTTP(missingTrackRecorder, missingTrackRequest)
	if missingTrackRecorder.Code != http.StatusOK {
		t.Fatalf("expected missing subtitle track application error with HTTP 200, got %d", missingTrackRecorder.Code)
	}
	var missingTrackResponse struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(missingTrackRecorder.Body.Bytes(), &missingTrackResponse); err != nil {
		t.Fatal(err)
	}
	if missingTrackResponse.Code != 1002 {
		t.Fatalf("expected missing subtitle track code 1002, got %d", missingTrackResponse.Code)
	}
}

func TestReportProgressWatchedIrreversible(t *testing.T) {
	rootPath := t.TempDir()
	databasePath := filepath.Join(t.TempDir(), "progress-irr-test.db")
	if err := database.Init(databasePath); err != nil {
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
	anime, err := database.CreateAnime(&models.Anime{Title: "Irr Anime"})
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
	epID := episodes[0].ID

	auth := services.NewAuthService("irr-test-secret", 24*60*60*1e9)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	handler := NewEpisodeHandler(auth, services.NewScannerService(rootPath))
	gin.SetMode(gin.TestMode)
	router := gin.New()
	router.POST("/api/progress/:episode_id", middleware.JWTAuth(auth), handler.ReportProgress)
	router.GET("/api/progress/:episode_id", middleware.JWTAuth(auth), handler.GetProgress)

	// 先上报已看
	reportURL := "/api/progress/" + strconv.FormatInt(epID, 10)
	watchedBody, _ := json.Marshal(map[string]any{"position": 590, "watched": true})
	w1 := httptest.NewRecorder()
	r1 := httptest.NewRequest(http.MethodPost, reportURL, bytes.NewReader(watchedBody))
	r1.Header.Set("Authorization", "Bearer "+token)
	router.ServeHTTP(w1, r1)
	if w1.Code != http.StatusOK {
		t.Fatalf("report watched failed: %d %s", w1.Code, w1.Body.String())
	}

	// 再上报未看
	unwatchedBody, _ := json.Marshal(map[string]any{"position": 10, "watched": false})
	w2 := httptest.NewRecorder()
	r2 := httptest.NewRequest(http.MethodPost, reportURL, bytes.NewReader(unwatchedBody))
	r2.Header.Set("Authorization", "Bearer "+token)
	router.ServeHTTP(w2, r2)
	if w2.Code != http.StatusOK {
		t.Fatalf("report unwatched failed: %d %s", w2.Code, w2.Body.String())
	}

	// 查询接口应返回 watched=true
	w3 := httptest.NewRecorder()
	r3 := httptest.NewRequest(http.MethodGet, reportURL, nil)
	r3.Header.Set("Authorization", "Bearer "+token)
	router.ServeHTTP(w3, r3)
	var resp struct {
		Code int `json:"code"`
		Data struct {
			Watched  bool `json:"watched"`
			Position int  `json:"position"`
		} `json:"data"`
	}
	if err := json.Unmarshal(w3.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.Code != 0 {
		t.Fatalf("expected code 0, got %d", resp.Code)
	}
	if !resp.Data.Watched {
		t.Fatalf("watched should be irreversible: expected true after reporting false, got false")
	}
	if resp.Data.Position != 10 {
		t.Fatalf("position should update to 10, got %d", resp.Data.Position)
	}
}

func TestIssueMediaTokenAndStreamWithMediaToken(t *testing.T) {
	rootPath := t.TempDir()
	videoData := []byte("0123456789")
	if err := os.WriteFile(filepath.Join(rootPath, "ep01.mp4"), videoData, 0o644); err != nil {
		t.Fatal(err)
	}
	databasePath := filepath.Join(t.TempDir(), "media-token.db")
	if err := database.Init(databasePath); err != nil {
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
	admin, err := database.GetUserByUsername("admin")
	if err != nil {
		t.Fatal(err)
	}
	anime, err := database.CreateAnime(&models.Anime{Title: "Media Anime", FilePath: "."})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: "ep01.mp4"}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	epID := episodes[0].ID

	auth := services.NewAuthService("media-token-test-secret", 24*60*60*1e9)
	handler := NewEpisodeHandler(auth, services.NewScannerService(rootPath))
	gin.SetMode(gin.TestMode)
	router := gin.New()
	protected := router.Group("/api")
	protected.Use(middleware.JWTAuth(auth))
	protected.POST("/episodes/:id/media-token", handler.IssueMediaToken)
	router.GET("/api/episodes/:id/stream", handler.Stream)
	router.GET("/api/episodes/:id/subtitles", handler.Subtitles)

	loginToken, _, err := auth.IssueToken(*admin)
	if err != nil {
		t.Fatal(err)
	}

	// 用登录 JWT 请求媒体票据。
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodPost, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/media-token", nil)
	request.Header.Set("Authorization", "Bearer "+loginToken)
	router.ServeHTTP(recorder, request)
	var tokenResp struct {
		Code int `json:"code"`
		Data struct {
			Token     string `json:"token"`
			ExpiresAt string `json:"expires_at"`
		} `json:"data"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &tokenResp); err != nil {
		t.Fatal(err)
	}
	if tokenResp.Code != 0 || tokenResp.Data.Token == "" || tokenResp.Data.ExpiresAt == "" {
		t.Fatalf("unexpected media-token response: %s", recorder.Body.String())
	}

	// 用媒体票据请求视频流（Range 206）。
	streamRecorder := httptest.NewRecorder()
	streamRequest := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/stream?media_token="+url.QueryEscape(tokenResp.Data.Token), nil)
	streamRequest.Header.Set("Range", "bytes=2-5")
	router.ServeHTTP(streamRecorder, streamRequest)
	if streamRecorder.Code != http.StatusPartialContent {
		t.Fatalf("expected 206 with media token, got %d body=%s", streamRecorder.Code, streamRecorder.Body.String())
	}
	if got := streamRecorder.Header().Get("Content-Range"); got != "bytes 2-5/10" {
		t.Fatalf("unexpected Content-Range %q", got)
	}

	// 同一媒体票据也能访问当前 episode 的字幕列表。
	subtitleRecorder := httptest.NewRecorder()
	subtitleRequest := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/subtitles?media_token="+url.QueryEscape(tokenResp.Data.Token), nil)
	router.ServeHTTP(subtitleRecorder, subtitleRequest)
	var subtitleResp struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(subtitleRecorder.Body.Bytes(), &subtitleResp); err != nil {
		t.Fatal(err)
	}
	if subtitleResp.Code != 0 {
		t.Fatalf("media token must access subtitle list, got %s", subtitleRecorder.Body.String())
	}

	// Bearer 优先：无效 Bearer 不能降级尝试同时提供的有效媒体票据。
	invalidBearerRecorder := httptest.NewRecorder()
	invalidBearerRequest := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/stream?media_token="+url.QueryEscape(tokenResp.Data.Token), nil)
	invalidBearerRequest.Header.Set("Authorization", "Bearer invalid-login-token")
	router.ServeHTTP(invalidBearerRecorder, invalidBearerRequest)
	var invalidBearerResp struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(invalidBearerRecorder.Body.Bytes(), &invalidBearerResp); err != nil {
		t.Fatal(err)
	}
	if invalidBearerResp.Code != 2001 {
		t.Fatalf("invalid Bearer must not fall back to media token, got %d", invalidBearerResp.Code)
	}

	// 有效 Bearer 同样优先于无效 query 凭证。
	validBearerRecorder := httptest.NewRecorder()
	validBearerRequest := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/stream?media_token=invalid&token=invalid", nil)
	validBearerRequest.Header.Set("Authorization", "Bearer "+loginToken)
	router.ServeHTTP(validBearerRecorder, validBearerRequest)
	if validBearerRecorder.Code != http.StatusOK {
		t.Fatalf("valid Bearer must take priority, got %d body=%s", validBearerRecorder.Code, validBearerRecorder.Body.String())
	}

	// A 集票据不能访问 B 集（构造不同 episode 的票据）。
	otherToken, _, err := auth.IssueMediaToken(admin.ID, 99999)
	if err != nil {
		t.Fatal(err)
	}
	wrongRecorder := httptest.NewRecorder()
	wrongRequest := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/stream?media_token="+url.QueryEscape(otherToken), nil)
	router.ServeHTTP(wrongRecorder, wrongRequest)
	var wrongResp struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(wrongRecorder.Body.Bytes(), &wrongResp); err != nil {
		t.Fatal(err)
	}
	if wrongResp.Code != 2001 {
		t.Fatalf("wrong-episode media token must return 2001, got %d", wrongResp.Code)
	}

	// 删除用户后媒体票据失效。
	user2, _ := database.CreateUser("media-user", "password", false)
	userToken, _, err := auth.IssueMediaToken(user2.ID, epID)
	if err != nil {
		t.Fatal(err)
	}
	if err := database.DeleteUser(user2.ID); err != nil {
		t.Fatal(err)
	}
	deletedRecorder := httptest.NewRecorder()
	deletedRequest := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/stream?media_token="+url.QueryEscape(userToken), nil)
	router.ServeHTTP(deletedRecorder, deletedRequest)
	var deletedResp struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(deletedRecorder.Body.Bytes(), &deletedResp); err != nil {
		t.Fatal(err)
	}
	if deletedResp.Code != 2001 {
		t.Fatalf("deleted-user media token must return 2001, got %d", deletedResp.Code)
	}
}

func TestLegacyTokenQueryRejected(t *testing.T) {
	rootPath := t.TempDir()
	if err := os.WriteFile(filepath.Join(rootPath, "ep01.mp4"), []byte("0123456789"), 0o644); err != nil {
		t.Fatal(err)
	}
	databasePath := filepath.Join(t.TempDir(), "legacy-token.db")
	if err := database.Init(databasePath); err != nil {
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
	admin, err := database.GetUserByUsername("admin")
	if err != nil {
		t.Fatal(err)
	}
	anime, err := database.CreateAnime(&models.Anime{Title: "Legacy Anime", FilePath: "."})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: "ep01.mp4"}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	epID := episodes[0].ID

	auth := services.NewAuthService("legacy-token-secret", 24*60*60*1e9)
	handler := NewEpisodeHandler(auth, services.NewScannerService(rootPath))
	gin.SetMode(gin.TestMode)
	router := gin.New()
	router.GET("/api/episodes/:id/stream", handler.Stream)

	loginToken, _, err := auth.IssueToken(*admin)
	if err != nil {
		t.Fatal(err)
	}
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/stream?token="+url.QueryEscape(loginToken), nil)
	router.ServeHTTP(recorder, request)
	if recorder.Code != http.StatusOK {
		t.Fatalf("expected HTTP 200 for legacy token query, got %d body=%s", recorder.Code, recorder.Body.String())
	}
	var resp struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.Code != 2001 {
		t.Fatalf("expected code 2001 for ?token= only, got %d body=%s", resp.Code, recorder.Body.String())
	}
	if resp.Message != "未登录" {
		t.Fatalf("expected message 未登录 for ?token= only, got %q", resp.Message)
	}
}

func TestContinueWatchingAPI(t *testing.T) {
	rootPath := t.TempDir()
	databasePath := filepath.Join(t.TempDir(), "continue-api.db")
	if err := database.Init(databasePath); err != nil {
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

	mustAnime := func(title string) (int64, []models.Episode) {
		t.Helper()
		anime, err := database.CreateAnime(&models.Anime{Title: title, EpCount: 2})
		if err != nil {
			t.Fatal(err)
		}
		if err := database.SyncEpisodes(anime.ID, []models.Episode{
			{EpNumber: 1, FilePath: title + "/01.mp4"},
			{EpNumber: 2, FilePath: title + "/02.mp4"},
		}); err != nil {
			t.Fatal(err)
		}
		eps, err := database.ListEpisodesByAnimeID(anime.ID)
		if err != nil {
			t.Fatal(err)
		}
		return anime.ID, eps
	}
	oldID, oldEps := mustAnime("Old")
	newID, newEps := mustAnime("New")
	doneID, doneEps := mustAnime("Done")

	if err := database.UpsertProgress(user.ID, oldEps[1].ID, 30, false); err != nil {
		t.Fatal(err)
	}
	if err := database.UpsertProgress(user.ID, newEps[0].ID, 10, false); err != nil {
		t.Fatal(err)
	}
	if err := database.UpsertProgress(user.ID, doneEps[0].ID, 100, true); err != nil {
		t.Fatal(err)
	}
	if err := database.UpsertProgress(user.ID, doneEps[1].ID, 100, true); err != nil {
		t.Fatal(err)
	}
	if _, err := database.DB.Exec(`UPDATE watch_progress SET updated_at = ? WHERE episode_id = ?`, "2026-01-01 00:00:00", oldEps[1].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := database.DB.Exec(`UPDATE watch_progress SET updated_at = ? WHERE episode_id = ?`, "2026-03-01 00:00:00", newEps[0].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := database.DB.Exec(`UPDATE watch_progress SET updated_at = ? WHERE episode_id IN (?, ?)`, "2026-02-01 00:00:00", doneEps[0].ID, doneEps[1].ID); err != nil {
		t.Fatal(err)
	}

	auth := services.NewAuthService("continue-test-secret", 24*60*60*1e9)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	handler := NewEpisodeHandler(auth, services.NewScannerService(rootPath))
	gin.SetMode(gin.TestMode)
	router := gin.New()
	// continue 必须写在 /progress/:episode_id 之前，否则 "continue" 会被当成 episode_id。
	router.GET("/api/progress/continue", middleware.JWTAuth(auth), handler.Continue)
	router.GET("/api/progress/:episode_id", middleware.JWTAuth(auth), handler.GetProgress)

	getContinue := func(limit string, withAuth bool) (int, struct {
		Code int `json:"code"`
		Data struct {
			Items []models.ContinueItem `json:"items"`
		} `json:"data"`
	}) {
		t.Helper()
		path := "/api/progress/continue"
		if limit != "" {
			path += "?limit=" + limit
		}
		recorder := httptest.NewRecorder()
		request := httptest.NewRequest(http.MethodGet, path, nil)
		if withAuth {
			request.Header.Set("Authorization", "Bearer "+token)
		}
		router.ServeHTTP(recorder, request)
		if recorder.Code != http.StatusOK {
			t.Fatalf("expected HTTP 200, got %d body=%s", recorder.Code, recorder.Body.String())
		}
		var resp struct {
			Code int `json:"code"`
			Data struct {
				Items []models.ContinueItem `json:"items"`
			} `json:"data"`
		}
		if err := json.Unmarshal(recorder.Body.Bytes(), &resp); err != nil {
			t.Fatal(err)
		}
		return recorder.Code, resp
	}

	_, unauth := getContinue("", false)
	if unauth.Code != 2001 {
		t.Fatalf("expected unauthenticated code 2001, got %d", unauth.Code)
	}

	_, listed := getContinue("", true)
	if listed.Code != 0 {
		t.Fatalf("expected code 0, got %d", listed.Code)
	}
	if len(listed.Data.Items) != 2 {
		t.Fatalf("expected 2 in-progress animes, got %d items=%#v", len(listed.Data.Items), listed.Data.Items)
	}
	if listed.Data.Items[0].Anime.ID != newID || listed.Data.Items[1].Anime.ID != oldID {
		t.Fatalf("should order by recent updated_at: got %d,%d want new=%d old=%d (done=%d)",
			listed.Data.Items[0].Anime.ID, listed.Data.Items[1].Anime.ID, newID, oldID, doneID)
	}
	for _, item := range listed.Data.Items {
		if item.Anime.ID == doneID {
			t.Fatalf("fully watched anime must not appear: %#v", item)
		}
	}
	if listed.Data.Items[0].Episode.ID != newEps[0].ID || listed.Data.Items[0].Position != 10 || listed.Data.Items[0].Watched {
		t.Fatalf("New should continue ep1 pos=10: %#v", listed.Data.Items[0])
	}
	if listed.Data.Items[1].Episode.ID != oldEps[1].ID || listed.Data.Items[1].Position != 30 || listed.Data.Items[1].Watched {
		t.Fatalf("Old should continue ep2 pos=30: %#v", listed.Data.Items[1])
	}

	_, limited := getContinue("1", true)
	if limited.Code != 0 || len(limited.Data.Items) != 1 || limited.Data.Items[0].Anime.ID != newID {
		t.Fatalf("limit=1 should keep the most recent item, got %#v", limited.Data.Items)
	}

	_, zero := getContinue("0", true)
	if zero.Code != 0 || len(zero.Data.Items) != 2 {
		t.Fatalf("limit=0 should default to 20, got %d items", len(zero.Data.Items))
	}

	_, clamped := getContinue("100", true)
	if clamped.Code != 0 || len(clamped.Data.Items) != 2 {
		t.Fatalf("limit=100 should clamp to 50 and return 2 items, got %d", len(clamped.Data.Items))
	}
}

// newDownloadHarness 为下载接口用例搭建最小内联环境：真实临时视频（.mp4 命中 videoExts）+ 独立 sqlite + 登录 Bearer。
func newDownloadHarness(t *testing.T, fileName string, videoData []byte) (*services.AuthService, string, int64, *gin.Engine) {
	t.Helper()
	rootPath := t.TempDir()
	if err := os.WriteFile(filepath.Join(rootPath, fileName), videoData, 0o644); err != nil {
		t.Fatal(err)
	}
	databasePath := filepath.Join(t.TempDir(), "download-test.db")
	if err := database.Init(databasePath); err != nil {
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
	anime, err := database.CreateAnime(&models.Anime{Title: "Download Anime", FilePath: "."})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.SyncEpisodes(anime.ID, []models.Episode{{EpNumber: 1, FilePath: fileName}}); err != nil {
		t.Fatal(err)
	}
	episodes, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(episodes) != 1 {
		t.Fatalf("expected one episode, got %d", len(episodes))
	}
	auth := services.NewAuthService("download-test-secret", 24*60*60*1e9)
	token, _, err := auth.IssueToken(*user)
	if err != nil {
		t.Fatal(err)
	}
	handler := NewEpisodeHandler(auth, services.NewScannerService(rootPath))
	gin.SetMode(gin.TestMode)
	router := gin.New()
	router.GET("/api/episodes/:id/download", handler.Download)
	return auth, token, episodes[0].ID, router
}

func downloadWithAuth(router *gin.Engine, epID int64, token string) *httptest.ResponseRecorder {
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/download", nil)
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	router.ServeHTTP(recorder, request)
	return recorder
}

// 1) 无凭证 → HTTP200 + code 2001。
func TestDownloadRequiresAuth(t *testing.T) {
	_, _, epID, router := newDownloadHarness(t, "dl01.mp4", []byte("0123456789"))
	recorder := downloadWithAuth(router, epID, "")
	if recorder.Code != http.StatusOK {
		t.Fatalf("expected application error with HTTP 200, got %d", recorder.Code)
	}
	var resp struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.Code != 2001 {
		t.Fatalf("expected unauthenticated code 2001, got %d", resp.Code)
	}
}

// 2) 有效 Bearer + 真实临时视频 → Disposition 前缀 attachment; + octet-stream + body 相等。
func TestDownloadWithBearer(t *testing.T) {
	videoData := []byte("0123456789")
	_, token, epID, router := newDownloadHarness(t, "dl02.mp4", videoData)
	recorder := downloadWithAuth(router, epID, token)
	if recorder.Code != http.StatusOK {
		t.Fatalf("expected HTTP 200, got %d body=%s", recorder.Code, recorder.Body.String())
	}
	if got := recorder.Header().Get("Content-Disposition"); !strings.HasPrefix(got, "attachment;") {
		t.Fatalf("unexpected Content-Disposition: %q", got)
	}
	if got := recorder.Header().Get("Content-Type"); got != "application/octet-stream" {
		t.Fatalf("unexpected Content-Type: %q", got)
	}
	if !bytes.Equal(recorder.Body.Bytes(), videoData) {
		t.Fatalf("unexpected body: %q", recorder.Body.String())
	}
}

// 3) Range bytes=2-5 → 206 + Content-Range + 4 字节。
func TestDownloadRange(t *testing.T) {
	_, token, epID, router := newDownloadHarness(t, "dl03.mp4", []byte("0123456789"))
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/download", nil)
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("Range", "bytes=2-5")
	router.ServeHTTP(recorder, request)
	if recorder.Code != http.StatusPartialContent {
		t.Fatalf("expected HTTP 206 for range request, got %d", recorder.Code)
	}
	if got := recorder.Header().Get("Content-Range"); got != "bytes 2-5/10" {
		t.Fatalf("unexpected Content-Range: %q", got)
	}
	if got := recorder.Body.String(); got != "2345" {
		t.Fatalf("unexpected range body: %q", got)
	}
}

// 4) 有效 media_token → 同 2（QueryEscape 后传递）。
func TestDownloadWithMediaToken(t *testing.T) {
	videoData := []byte("0123456789")
	auth, _, epID, router := newDownloadHarness(t, "dl04.mp4", videoData)
	admin, err := database.GetUserByUsername("admin")
	if err != nil {
		t.Fatal(err)
	}
	mediaToken, _, err := auth.IssueMediaToken(admin.ID, epID)
	if err != nil {
		t.Fatal(err)
	}
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/download?media_token="+url.QueryEscape(mediaToken), nil)
	router.ServeHTTP(recorder, request)
	if recorder.Code != http.StatusOK {
		t.Fatalf("expected HTTP 200 with media token, got %d body=%s", recorder.Code, recorder.Body.String())
	}
	if got := recorder.Header().Get("Content-Disposition"); !strings.HasPrefix(got, "attachment;") {
		t.Fatalf("unexpected Content-Disposition: %q", got)
	}
	if got := recorder.Header().Get("Content-Type"); got != "application/octet-stream" {
		t.Fatalf("unexpected Content-Type: %q", got)
	}
	if !bytes.Equal(recorder.Body.Bytes(), videoData) {
		t.Fatalf("unexpected body: %q", recorder.Body.String())
	}
}

// 5) 错配票据（他集票据访问本集）→ 2001。
func TestDownloadMismatchedMediaToken(t *testing.T) {
	auth, _, epID, router := newDownloadHarness(t, "dl05.mp4", []byte("0123456789"))
	admin, err := database.GetUserByUsername("admin")
	if err != nil {
		t.Fatal(err)
	}
	otherToken, _, err := auth.IssueMediaToken(admin.ID, 99999)
	if err != nil {
		t.Fatal(err)
	}
	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodGet, "/api/episodes/"+strconv.FormatInt(epID, 10)+"/download?media_token="+url.QueryEscape(otherToken), nil)
	router.ServeHTTP(recorder, request)
	if recorder.Code != http.StatusOK {
		t.Fatalf("expected application error with HTTP 200, got %d", recorder.Code)
	}
	var resp struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.Code != 2001 {
		t.Fatalf("wrong-episode media token must return 2001, got %d", resp.Code)
	}
}

// 6) 集数不存在 → 1002。
func TestDownloadEpisodeNotFound(t *testing.T) {
	_, token, _, router := newDownloadHarness(t, "dl06.mp4", []byte("0123456789"))
	recorder := downloadWithAuth(router, 99999, token)
	if recorder.Code != http.StatusOK {
		t.Fatalf("expected application error with HTTP 200, got %d", recorder.Code)
	}
	var resp struct {
		Code int `json:"code"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.Code != 1002 {
		t.Fatalf("expected not-found code 1002, got %d", resp.Code)
	}
}

// 7) 文件名两分支 + 无 CR/LF：ASCII 走 filename=，中文/全角冒号走 filename*=，控制字符被替换。
func TestDownloadAttachmentDisposition(t *testing.T) {
	assertASCII := func(out string) {
		t.Helper()
		if strings.ContainsAny(out, "\r\n") {
			t.Fatalf("disposition must not contain CR/LF: %q", out)
		}
		for i := 0; i < len(out); i++ {
			if out[i] > 127 {
				t.Fatalf("disposition must be pure ASCII: %q", out)
			}
		}
	}
	ascii := buildAttachmentDisposition("episode[01].mp4")
	if !strings.HasPrefix(ascii, "attachment;") || !strings.Contains(ascii, "filename=") {
		t.Fatalf("unexpected ASCII disposition: %q", ascii)
	}
	assertASCII(ascii)

	nonASCII := buildAttachmentDisposition("第01集：中文.mp4")
	if !strings.HasPrefix(nonASCII, "attachment;") || !strings.Contains(nonASCII, "filename*=") || !strings.Contains(nonASCII, "utf-8''") {
		t.Fatalf("non-ASCII disposition must carry filename*=: %q", nonASCII)
	}
	assertASCII(nonASCII)

	sanitized := buildAttachmentDisposition("a\"b\\c\x01d\x7Fe.mp4")
	assertASCII(sanitized)
	for _, bad := range []string{"%22", "%5C", "%0A", "%00"} {
		if strings.Contains(sanitized, bad) {
			t.Fatalf("sanitized disposition must not encode replaced chars, got %q", sanitized)
		}
	}
	if !strings.Contains(sanitized, "a_b_c_d_e.mp4") {
		t.Fatalf("control/quote/backslash must become _: %q", sanitized)
	}

	crlf := buildAttachmentDisposition("evil\r\nname.mp4")
	assertASCII(crlf)
	if !strings.Contains(crlf, "evil__name.mp4") {
		t.Fatalf("CR/LF must become _: %q", crlf)
	}

	if got := encodeRFC5987Value("第"); got != "%E7%AC%AC" {
		t.Fatalf("unexpected RFC5987 encoding: %q", got)
	}
	if got := encodeRFC5987Value("a b~.mp4"); got != "a%20b~.mp4" {
		t.Fatalf("unexpected RFC5987 encoding: %q", got)
	}
}

// 8) 路由与 Stream/Subtitles 同区注册，且不在 JWTAuth 组内。
func TestDownloadRouteRegistration(t *testing.T) {
	content, err := os.ReadFile("../main.go")
	if err != nil {
		t.Fatal(err)
	}
	src := string(content)
	const downloadRoute = `api.GET("/episodes/:id/download", episodeHandler.Download)`
	if !strings.Contains(src, downloadRoute) {
		t.Fatalf("main.go must register download route %q", downloadRoute)
	}
	streamIdx := strings.Index(src, `/episodes/:id/stream`)
	downloadIdx := strings.Index(src, `/episodes/:id/download`)
	jwtIdx := strings.Index(src, "middleware.JWTAuth")
	if streamIdx < 0 || downloadIdx < 0 || jwtIdx < 0 {
		t.Fatalf("main.go must contain stream/download routes and JWTAuth (got %d/%d/%d)", streamIdx, downloadIdx, jwtIdx)
	}
	if downloadIdx < streamIdx {
		t.Fatalf("download route must sit beside stream/subtitles, before JWTAuth group")
	}
	if downloadIdx > jwtIdx {
		t.Fatalf("download route must be outside the JWTAuth group (before middleware.JWTAuth)")
	}
}

func TestManualWatchedProgressContract(t *testing.T) {
	rootPath := t.TempDir()
	databasePath := filepath.Join(t.TempDir(), "manual-watched-contract.db")
	if err := database.Init(databasePath); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if database.DB != nil {
			_ = database.DB.Close()
		}
	})
	// 基线 InitAdmin 只用于初始化库；被测 JWT 来自两个普通用户。
	if err := database.InitAdmin("admin", "password"); err != nil {
		t.Fatal(err)
	}
	userA, err := database.CreateUser("manual-alice", "password", false)
	if err != nil {
		t.Fatal(err)
	}
	userB, err := database.CreateUser("manual-bob", "password", false)
	if err != nil {
		t.Fatal(err)
	}
	if userA.IsAdmin || userB.IsAdmin {
		t.Fatalf("test JWTs must belong to ordinary users, got is_admin A=%v B=%v", userA.IsAdmin, userB.IsAdmin)
	}

	mustAnime := func(title string, epCount int) (int64, []models.Episode) {
		t.Helper()
		anime, err := database.CreateAnime(&models.Anime{Title: title, EpCount: epCount})
		if err != nil {
			t.Fatal(err)
		}
		episodes := make([]models.Episode, epCount)
		for i := 0; i < epCount; i++ {
			episodes[i] = models.Episode{
				EpNumber: i + 1,
				FilePath: title + "/" + strconv.Itoa(i+1) + ".mp4",
			}
		}
		if err := database.SyncEpisodes(anime.ID, episodes); err != nil {
			t.Fatal(err)
		}
		listed, err := database.ListEpisodesByAnimeID(anime.ID)
		if err != nil {
			t.Fatal(err)
		}
		if len(listed) != epCount {
			t.Fatalf("%s: expected %d episodes, got %d", title, epCount, len(listed))
		}
		return anime.ID, listed
	}
	contractAnimeID, contractEps := mustAnime("ManualContract", 3)
	continueAnimeID, continueEps := mustAnime("ManualContinue", 3)

	auth := services.NewAuthService("manual-watched-secret", 24*60*60*1e9)
	tokenA, _, err := auth.IssueToken(*userA)
	if err != nil {
		t.Fatal(err)
	}
	tokenB, _, err := auth.IssueToken(*userB)
	if err != nil {
		t.Fatal(err)
	}
	handler := NewEpisodeHandler(auth, services.NewScannerService(rootPath))
	gin.SetMode(gin.TestMode)
	router := gin.New()
	// continue / anime 必须写在 /progress/:episode_id 之前，否则会被当成 episode_id。
	router.GET("/api/progress/continue", middleware.JWTAuth(auth), handler.Continue)
	router.GET("/api/progress/anime/:anime_id", middleware.JWTAuth(auth), handler.AnimeProgress)
	router.GET("/api/progress/:episode_id", middleware.JWTAuth(auth), handler.GetProgress)
	router.POST("/api/progress/:episode_id", middleware.JWTAuth(auth), handler.ReportProgress)

	progressPath := func(episodeID int64) string {
		return "/api/progress/" + strconv.FormatInt(episodeID, 10)
	}
	type apiResp struct {
		Code    int             `json:"code"`
		Message string          `json:"message"`
		Data    json.RawMessage `json:"data"`
	}
	type progressView struct {
		Position  int    `json:"position"`
		Watched   bool   `json:"watched"`
		UpdatedAt string `json:"updated_at"`
		EpisodeID int64  `json:"episode_id"`
	}

	do := func(method, path, token string, body []byte) apiResp {
		t.Helper()
		var recorderBody *bytes.Reader
		if body != nil {
			recorderBody = bytes.NewReader(body)
		}
		recorder := httptest.NewRecorder()
		var request *http.Request
		if recorderBody != nil {
			request = httptest.NewRequest(method, path, recorderBody)
			request.Header.Set("Content-Type", "application/json")
		} else {
			request = httptest.NewRequest(method, path, nil)
		}
		if token != "" {
			request.Header.Set("Authorization", "Bearer "+token)
		}
		router.ServeHTTP(recorder, request)
		if recorder.Code != http.StatusOK {
			t.Fatalf("%s %s: expected HTTP 200, got %d body=%s", method, path, recorder.Code, recorder.Body.String())
		}
		var resp apiResp
		if err := json.Unmarshal(recorder.Body.Bytes(), &resp); err != nil {
			t.Fatalf("%s %s: decode envelope: %v body=%s", method, path, err, recorder.Body.String())
		}
		return resp
	}
	postManual := func(episodeID int64, token string) apiResp {
		t.Helper()
		body, _ := json.Marshal(map[string]any{"position": 0, "watched": true})
		return do(http.MethodPost, progressPath(episodeID), token, body)
	}
	postReport := func(episodeID int64, token string, position int, watched bool) apiResp {
		t.Helper()
		body, _ := json.Marshal(map[string]any{"position": position, "watched": watched})
		return do(http.MethodPost, progressPath(episodeID), token, body)
	}
	getEpisode := func(episodeID int64, token string) (apiResp, progressView) {
		t.Helper()
		resp := do(http.MethodGet, progressPath(episodeID), token, nil)
		var view progressView
		if resp.Code == 0 {
			if err := json.Unmarshal(resp.Data, &view); err != nil {
				t.Fatalf("decode progress: %v data=%s", err, resp.Data)
			}
		}
		return resp, view
	}
	assertOKNull := func(resp apiResp, context string) {
		t.Helper()
		if resp.Code != 0 || resp.Message != "ok" || string(resp.Data) != "null" {
			t.Fatalf("%s: expected {code:0,message:ok,data:null}, got code=%d message=%q data=%s",
				context, resp.Code, resp.Message, resp.Data)
		}
	}
	assertProgress := func(view progressView, position int, watched bool, context string) {
		t.Helper()
		if view.Position != position || view.Watched != watched {
			t.Fatalf("%s: expected position=%d watched=%v, got position=%d watched=%v updated_at=%q",
				context, position, watched, view.Position, view.Watched, view.UpdatedAt)
		}
		if view.UpdatedAt == "" {
			t.Fatalf("%s: updated_at must be a string, got empty", context)
		}
	}
	getContinue := func(token string) []models.ContinueItem {
		t.Helper()
		resp := do(http.MethodGet, "/api/progress/continue", token, nil)
		if resp.Code != 0 {
			t.Fatalf("GET /api/progress/continue: expected code 0, got %d data=%s", resp.Code, resp.Data)
		}
		var payload struct {
			Items []models.ContinueItem `json:"items"`
		}
		if err := json.Unmarshal(resp.Data, &payload); err != nil {
			t.Fatalf("decode continue items: %v data=%s", err, resp.Data)
		}
		return payload.Items
	}
	findContinue := func(items []models.ContinueItem, animeID int64) *models.ContinueItem {
		for i := range items {
			if items[i].Anime.ID == animeID {
				item := items[i]
				return &item
			}
		}
		return nil
	}

	// —— 无 JWT / 非法 ID / 不存在的 ID / 缺 position 保持既有业务错误 ——
	if resp := do(http.MethodPost, progressPath(contractEps[0].ID), "", []byte(`{"position":0,"watched":true}`)); resp.Code != 2001 {
		t.Fatalf("POST without JWT: expected 2001, got %d", resp.Code)
	}
	if resp := do(http.MethodGet, progressPath(contractEps[0].ID), "", nil); resp.Code != 2001 {
		t.Fatalf("GET without JWT: expected 2001, got %d", resp.Code)
	}
	if resp := do(http.MethodGet, "/api/progress/continue", "", nil); resp.Code != 2001 {
		t.Fatalf("GET continue without JWT: expected 2001, got %d", resp.Code)
	}
	if resp := do(http.MethodPost, progressPath(contractEps[0].ID), "not-a-jwt", []byte(`{"position":0,"watched":true}`)); resp.Code != 2001 {
		t.Fatalf("POST invalid JWT: expected 2001, got %d", resp.Code)
	}
	if resp := postManual(0, tokenA); resp.Code != 1001 {
		t.Fatalf("POST episode_id=0: expected 1001, got %d", resp.Code)
	}
	if resp := do(http.MethodPost, "/api/progress/-1", tokenA, []byte(`{"position":0,"watched":true}`)); resp.Code != 1001 {
		t.Fatalf("POST episode_id=-1: expected 1001, got %d", resp.Code)
	}
	if resp := do(http.MethodPost, "/api/progress/abc", tokenA, []byte(`{"position":0,"watched":true}`)); resp.Code != 1001 {
		t.Fatalf("POST episode_id=abc: expected 1001, got %d", resp.Code)
	}
	if resp := do(http.MethodPost, progressPath(contractEps[0].ID), tokenA, []byte(`{"watched":true}`)); resp.Code != 1001 {
		t.Fatalf("POST missing position: expected 1001, got %d", resp.Code)
	}
	if resp := do(http.MethodPost, progressPath(contractEps[0].ID), tokenA, []byte(`{"position":-1,"watched":true}`)); resp.Code != 1001 {
		t.Fatalf("POST negative position: expected 1001, got %d", resp.Code)
	}
	missingID := int64(999999)
	if resp := postManual(missingID, tokenA); resp.Code != 1002 {
		t.Fatalf("POST missing episode: expected 1002, got %d", resp.Code)
	}
	if resp, _ := getEpisode(missingID, tokenA); resp.Code != 1002 {
		t.Fatalf("GET missing episode: expected 1002, got %d", resp.Code)
	}

	// —— 此前无行：手动哨兵生成 {position:0,watched:true} ——
	if resp, view := getEpisode(contractEps[0].ID, tokenA); resp.Code != 0 {
		t.Fatalf("GET empty progress: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 0, false, "empty row before manual mark")
	}
	assertOKNull(postManual(contractEps[0].ID, tokenA), "manual mark with no prior row")
	if resp, view := getEpisode(contractEps[0].ID, tokenA); resp.Code != 0 {
		t.Fatalf("GET after first manual mark: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 0, true, "no-breakpoint manual mark")
	}

	// —— 原状态 {position:73,watched:false} 手动后保留正断点 ——
	assertOKNull(postReport(contractEps[2].ID, tokenA, 73, false), "seed breakpoint 73")
	if resp, view := getEpisode(contractEps[2].ID, tokenA); resp.Code != 0 {
		t.Fatalf("GET seeded breakpoint: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 73, false, "seeded {73,false}")
	}
	assertOKNull(postManual(contractEps[2].ID, tokenA), "manual mark with breakpoint")
	var firstUpdatedAt string
	if resp, view := getEpisode(contractEps[2].ID, tokenA); resp.Code != 0 {
		t.Fatalf("GET after breakpoint manual mark: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 73, true, "breakpoint retained after manual mark")
		firstUpdatedAt = view.UpdatedAt
	}

	// —— 重复提交保持已看与断点，updated_at 可以更新 ——
	assertOKNull(postManual(contractEps[2].ID, tokenA), "repeat manual mark")
	if resp, view := getEpisode(contractEps[2].ID, tokenA); resp.Code != 0 {
		t.Fatalf("GET after repeat manual mark: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 73, true, "repeat manual mark keeps breakpoint and watched")
		if view.UpdatedAt < firstUpdatedAt {
			t.Fatalf("repeat submit must not rewind updated_at: first=%q later=%q", firstUpdatedAt, view.UpdatedAt)
		}
	}

	// —— 之后普通上报 {position:89,watched:false} 不得取消已看 ——
	assertOKNull(postReport(contractEps[2].ID, tokenA, 89, false), "normal report after manual watched")
	if resp, view := getEpisode(contractEps[2].ID, tokenA); resp.Code != 0 {
		t.Fatalf("GET after later normal report: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 89, true, "manual then normal report")
	}

	// —— 相反顺序：先普通上报再手动，结果同样是 {89,true} ——
	assertOKNull(postReport(contractEps[1].ID, tokenA, 89, false), "normal report before manual")
	if resp, view := getEpisode(contractEps[1].ID, tokenA); resp.Code != 0 {
		t.Fatalf("GET after pre-manual normal report: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 89, false, "normal report before manual")
	}
	assertOKNull(postManual(contractEps[1].ID, tokenA), "manual mark after normal report")
	if resp, view := getEpisode(contractEps[1].ID, tokenA); resp.Code != 0 {
		t.Fatalf("GET after normal then manual: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 89, true, "normal then manual report")
	}

	// 番剧进度列表应带 episode_id，且仅反映当前用户。
	animeResp := do(http.MethodGet, "/api/progress/anime/"+strconv.FormatInt(contractAnimeID, 10), tokenA, nil)
	if animeResp.Code != 0 {
		t.Fatalf("GET anime progress A: expected code 0, got %d data=%s", animeResp.Code, animeResp.Data)
	}
	var animeItems []progressView
	if err := json.Unmarshal(animeResp.Data, &animeItems); err != nil {
		t.Fatalf("decode anime progress: %v data=%s", err, animeResp.Data)
	}
	byEpisode := map[int64]progressView{}
	for _, item := range animeItems {
		if item.EpisodeID == 0 {
			t.Fatalf("anime progress item missing episode_id: %#v", item)
		}
		byEpisode[item.EpisodeID] = item
	}
	if item, ok := byEpisode[contractEps[0].ID]; !ok {
		t.Fatalf("anime progress missing ep1")
	} else {
		assertProgress(item, 0, true, "anime progress ep1")
	}
	if item, ok := byEpisode[contractEps[1].ID]; !ok {
		t.Fatalf("anime progress missing ep2")
	} else {
		assertProgress(item, 89, true, "anime progress ep2")
	}
	if item, ok := byEpisode[contractEps[2].ID]; !ok {
		t.Fatalf("anime progress missing ep3")
	} else {
		assertProgress(item, 89, true, "anime progress ep3")
	}

	// —— 两用户隔离：B 读不到 A 的已看状态，可独立写入 ——
	if resp, view := getEpisode(contractEps[2].ID, tokenB); resp.Code != 0 {
		t.Fatalf("GET B isolated progress: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 0, false, "user B must not see user A progress")
	}
	bAnimeResp := do(http.MethodGet, "/api/progress/anime/"+strconv.FormatInt(contractAnimeID, 10), tokenB, nil)
	if bAnimeResp.Code != 0 {
		t.Fatalf("GET anime progress B: expected code 0, got %d", bAnimeResp.Code)
	}
	var bAnimeItems []progressView
	if err := json.Unmarshal(bAnimeResp.Data, &bAnimeItems); err != nil {
		t.Fatalf("decode B anime progress: %v data=%s", err, bAnimeResp.Data)
	}
	if len(bAnimeItems) != 0 {
		t.Fatalf("user B anime progress should be empty before own writes, got %#v", bAnimeItems)
	}
	if item := findContinue(getContinue(tokenB), contractAnimeID); item != nil {
		t.Fatalf("user B continue must not include user A anime: %#v", item)
	}
	assertOKNull(postManual(contractEps[2].ID, tokenB), "user B independent manual mark")
	if resp, view := getEpisode(contractEps[2].ID, tokenB); resp.Code != 0 {
		t.Fatalf("GET B after own mark: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 0, true, "user B independent watched")
	}
	if resp, view := getEpisode(contractEps[2].ID, tokenA); resp.Code != 0 {
		t.Fatalf("GET A after B mark: expected code 0, got %d", resp.Code)
	} else {
		assertProgress(view, 89, true, "user A progress unchanged after B mark")
	}

	// —— 真实 continue 路由：优先进行中，再第一个未看，全部标记后移除 ——
	assertOKNull(postReport(continueEps[1].ID, tokenA, 50, false), "seed in-progress episode 2")
	if item := findContinue(getContinue(tokenA), continueAnimeID); item == nil {
		t.Fatalf("continue should include in-progress anime %d", continueAnimeID)
	} else if item.Episode.ID != continueEps[1].ID || item.Position != 50 || item.Watched {
		t.Fatalf("continue should prefer in-progress ep2 pos=50: %#v", item)
	}
	assertOKNull(postManual(continueEps[1].ID, tokenA), "mark in-progress episode watched")
	if item := findContinue(getContinue(tokenA), continueAnimeID); item == nil {
		t.Fatalf("continue should fall back to first unwatched after marking ep2")
	} else if item.Episode.ID != continueEps[0].ID {
		t.Fatalf("continue should pick first unwatched ep1, got episode=%d pos=%d watched=%v",
			item.Episode.ID, item.Position, item.Watched)
	}
	assertOKNull(postManual(continueEps[0].ID, tokenA), "mark first unwatched episode")
	if item := findContinue(getContinue(tokenA), continueAnimeID); item == nil {
		t.Fatalf("continue should pick remaining unwatched ep3")
	} else if item.Episode.ID != continueEps[2].ID {
		t.Fatalf("continue should pick ep3, got episode=%d", item.Episode.ID)
	}
	assertOKNull(postManual(continueEps[2].ID, tokenA), "mark last remaining episode")
	if item := findContinue(getContinue(tokenA), continueAnimeID); item != nil {
		t.Fatalf("fully watched anime must be removed from continue: %#v", item)
	}
}
