package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"syscall"
	"time"

	"github.com/gin-gonic/gin"

	"fan-web/config"
	"fan-web/database"
	"fan-web/handlers"
	"fan-web/middleware"
	"fan-web/services"
	"fan-web/services/matching"
	"fan-web/web"
)

var AppVersion = "dev"

func main() {
	showVersion := flag.Bool("version", false, "打印版本号并退出")
	portFlag := flag.Int("port", 0, "服务器端口，覆盖配置文件")
	flag.Parse()
	if *showVersion {
		fmt.Println(AppVersion)
		os.Exit(0)
	}
	cfg, err := config.Load("config.yaml")
	if err != nil {
		log.Fatalf("加载配置失败: %v", err)
	}
	if *portFlag > 0 {
		cfg.Server.Port = *portFlag
	}

	gin.SetMode(cfg.Server.Mode)

	if err := database.Init(cfg.Database.Path); err != nil {
		log.Fatalf("数据库初始化失败: %v", err)
	}
	if err := prepareConfiguredInstance("config.yaml", cfg); err != nil {
		log.Fatalf("配置安全迁移失败: %v", err)
	}

	authService := services.NewAuthService(cfg.JWT.Secret, cfg.JWT.Expire)
	bangumiService := services.NewBangumiService()
	matchingRuntime, err := loadMatchingRuntime(bangumiService)
	if err != nil {
		log.Fatalf("匹配引擎初始化失败: %v", err)
	}
	scannerService := services.NewScannerService(cfg.Video.RootPath, services.WithScannerMatching(matchingRuntime))
	loginRateLimiter := middleware.NewLoginRateLimiter(5, time.Minute)
	authHandler := handlers.NewAuthHandler(authService, loginRateLimiter)
	adminUserHandler := handlers.NewAdminUserHandler()
	apiKeyHandler := handlers.NewAPIKeyHandler()
	animeHandler := handlers.NewAnimeHandler(bangumiService, scannerService)
	bangumiHandler := handlers.NewBangumiHandler(bangumiService)
	episodeHandler := handlers.NewEpisodeHandler(authService, scannerService)
	bangumiSync := services.NewBangumiSync(bangumiService)
	episodeHandler.SetBangumiSync(bangumiSync)
	bangumiMeHandler := handlers.NewBangumiMeHandler(bangumiService, bangumiSync)
	libraryService := services.NewLibraryService(bangumiService, cfg.Video.RootPath, services.WithLibraryMatching(matchingRuntime))
	libraryHandler := handlers.NewLibraryHandler(libraryService)
	setupHandler := handlers.NewSetupHandler("config.yaml", cfg, authService, scannerService, libraryService)
	updateHandler := handlers.NewUpdateHandler(AppVersion)

	r := gin.New()
	r.Use(middleware.RequestLogger(log.Writer()))
	r.Use(middleware.Recovery(log.Writer()))
	r.Use(middleware.CORS())
	r.Use(middleware.LimitJSONBody(64 << 10))
	if err := r.SetTrustedProxies([]string{"127.0.0.1"}); err != nil {
		log.Fatalf("配置可信代理失败: %v", err)
	}

	api := r.Group("/api")
	api.Use(middleware.RequireSetup(setupHandler.IsConfigured))
	{
		api.GET("/health", handlers.Health)
		api.GET("/version", updateHandler.Version)
		api.GET("/setup/status", setupHandler.Status)
		api.POST("/setup", setupHandler.Submit)

		auth := api.Group("/auth")
		auth.POST("/login", loginRateLimiter.Middleware(), authHandler.Login)
		// Stream/Subtitles/Download 自行校验 Bearer 与 media_token，不能放在 JWTAuth 组内。
		api.GET("/episodes/:id/stream", episodeHandler.Stream)
		api.GET("/episodes/:id/subtitles", episodeHandler.Subtitles)
		api.GET("/episodes/:id/download", episodeHandler.Download)

		// protected 仅接受 JWT：个人进度、Bangumi PAT、登录态与 /admin/**，API Key 一律 2001。
		protected := api.Group("")
		protected.Use(middleware.JWTAuth(authService))
		protected.GET("/auth/me", authHandler.Me)
		protected.POST("/auth/logout", authHandler.Logout)
		protected.GET("/progress/anime/:anime_id", episodeHandler.AnimeProgress)
		protected.GET("/progress/continue", episodeHandler.Continue)
		protected.GET("/progress/:episode_id", episodeHandler.GetProgress)
		protected.POST("/progress/:episode_id", episodeHandler.ReportProgress)
		protected.POST("/episodes/:id/media-token", episodeHandler.IssueMediaToken)
		protected.GET("/me/bangumi", bangumiMeHandler.Get)
		protected.PUT("/me/bangumi", bangumiMeHandler.Put)
		protected.DELETE("/me/bangumi", bangumiMeHandler.Delete)
		protected.POST("/me/bangumi/sync", bangumiMeHandler.Sync)

		// catalogRead 只读媒体库：普通用户 JWT 与管理员 API Key 均可访问。
		catalogRead := api.Group("")
		catalogRead.Use(middleware.JWTOrAPIKeyAuth(authService))
		catalogRead.GET("/animes", animeHandler.List)
		catalogRead.GET("/animes/:id", animeHandler.Get)
		catalogRead.GET("/animes/:id/cover", animeHandler.Cover)
		catalogRead.GET("/animes/:id/episodes", animeHandler.Episodes)

		// manager 管理写操作：媒体库管理、Bangumi 检索与辅助匹配；管理员 JWT 或管理员 API Key + RequireAdmin。
		manager := api.Group("")
		manager.Use(middleware.JWTOrAPIKeyAuth(authService), middleware.RequireAdmin)
		manager.POST("/animes", animeHandler.Create)
		manager.PUT("/animes/:id", animeHandler.Update)
		manager.DELETE("/animes/:id", animeHandler.Delete)
		manager.POST("/animes/:id/scan", animeHandler.Scan)
		manager.POST("/library/scan", libraryHandler.Scan)
		manager.GET("/library/scan", libraryHandler.Status)
		manager.GET("/library/unidentified", libraryHandler.Unidentified)
		manager.GET("/library/dirs", libraryHandler.Dirs)
		manager.POST("/library/inbox/confirm", animeHandler.Confirm)
		manager.POST("/library/assist-match", animeHandler.AssistMatch)
		manager.POST("/animes/:id/rebind", animeHandler.Rebind)
		manager.GET("/bangumi/search", bangumiHandler.Search)
		manager.GET("/bangumi/subject/:id", bangumiHandler.Subject)

		admin := protected.Group("/admin")
		admin.Use(middleware.RequireAdmin)
		admin.GET("/users", adminUserHandler.List)
		admin.POST("/users", adminUserHandler.Create)
		admin.DELETE("/users/:id", adminUserHandler.Delete)
		admin.GET("/api-keys", apiKeyHandler.List)
		admin.POST("/api-keys", apiKeyHandler.Create)
		admin.DELETE("/api-keys/:id", apiKeyHandler.Delete)
		admin.GET("/update/check", updateHandler.Check)
		admin.POST("/update/perform", updateHandler.Perform)
		// 显式清理失效剧集：仅管理员 JWT（admin 组 = JWTAuth + RequireAdmin），API Key 不可调用。
		admin.GET("/animes/:id/missing", animeHandler.PreviewMissing)
		admin.POST("/animes/:id/missing/cleanup", animeHandler.DeleteMissing)
	}

	distFS, err := fs.Sub(web.Dist, "dist")
	if err != nil {
		log.Fatalf("加载前端资源失败: %v", err)
	}
	r.NoRoute(serveFrontend(http.FS(distFS)))

	listener, actualPort, err := listenWithFallback(cfg.Server.Port, 10)
	if err != nil {
		log.Fatalf("端口绑定失败: %v", err)
	}
	log.Printf("服务启动，监听 :%d → http://127.0.0.1:%d", actualPort, actualPort)
	// 可执行文件 .old 与数据库迁移前备份同属一套回滚资产。
	// 仅当实际绑定端口等于配置端口（含 -port 覆盖后的值）才清理；
	// 回退绑定视为启动未完全按配置成功，保留 .old 与 .pre-migration.bak。
	// 回退端口只用于本次监听，不写回配置。
	if shouldCleanupRollback(actualPort, cfg.Server.Port) {
		services.CleanupUpdateBackup()
		database.CleanupPreMigrationBackup(cfg.Database.Path)
	} else {
		log.Printf("端口回退到 %d（配置为 %d），保留 .old 与 .pre-migration.bak 以便回滚", actualPort, cfg.Server.Port)
	}
	// 监听成功后启动唯一 Bangumi 出站同步消费协程：启动立即消费持久队列，ctx 取消后退出。
	syncCtx, stopSync := context.WithCancel(context.Background())
	defer stopSync()
	go bangumiSync.Run(syncCtx)
	server := &http.Server{
		Handler:           r,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    1 << 20,
		// 不设置 WriteTimeout：长视频播放与慢速 Range 响应不应被强制截断。
	}
	if err := server.Serve(listener); err != nil {
		log.Fatalf("服务启动失败: %v", err)
	}
}

// loadMatchingRuntime 读取 FAN_WEB_MATCH_ENGINE / FAN_WEB_MATCH_ALIASES_FILE 一次，
// 构造注入 Library 与 Scanner 的同一 MatchingRuntime。
// legacy 不要求别名文件存在，避免映射故障阻止紧急回滚。
func loadMatchingRuntime(bangumi *services.BangumiService) (*services.MatchingRuntime, error) {
	engine := services.MatchEngineFromEnv(os.Getenv("FAN_WEB_MATCH_ENGINE"))
	aliasFile := ""
	if engine == matching.EngineV2 {
		aliasFile = strings.TrimSpace(os.Getenv("FAN_WEB_MATCH_ALIASES_FILE"))
	}
	rt, err := services.NewMatchingRuntime(bangumi, engine, aliasFile)
	if err != nil {
		return nil, err
	}
	switch engine {
	case matching.EngineV2:
		if aliasFile == "" {
			log.Printf("[Matching] 引擎=v2（默认），使用内置系列别名 catalog")
		} else {
			log.Printf("[Matching] 引擎=v2（默认），内置 catalog + 覆盖文件 %s", aliasFile)
		}
	case matching.EngineLegacy:
		log.Printf("[Matching] 引擎=legacy（回退），全库与单番扫描使用原流程")
	default:
		log.Printf("[Matching] 引擎=%s，全库与单番扫描使用原流程", engine)
	}
	return rt, nil
}

// shouldCleanupRollback 仅在实际绑定端口等于配置端口时清理回滚资产。
func shouldCleanupRollback(actualPort, configuredPort int) bool {
	return actualPort == configuredPort
}

// listenWithFallback 从起始端口开始监听，端口被占用时自动顺延，最多尝试 maxAttempts 次。
func listenWithFallback(startPort, maxAttempts int) (net.Listener, int, error) {
	for i := 0; i < maxAttempts; i++ {
		port := startPort + i
		addr := fmt.Sprintf(":%d", port)
		listener, err := net.Listen("tcp", addr)
		if err == nil {
			return listener, port, nil
		}
		if !isAddrInUse(err) {
			return nil, 0, fmt.Errorf("监听 %s 失败: %w", addr, err)
		}
		log.Printf("端口 %d 被占用，尝试 %d", port, port+1)
	}
	return nil, 0, fmt.Errorf("端口 %d~%d 均被占用", startPort, startPort+maxAttempts-1)
}

func isAddrInUse(err error) bool {
	// 跨平台识别“地址已被占用”：
	// Linux 下底层为 syscall.EADDRINUSE；Windows 下为 windows.Errno(10048/WSAEADDRINUSE)，
	// 二者类型不同导致 errors.Is 无法直接匹配，故再以错误信息兜底。
	if errors.Is(err, syscall.EADDRINUSE) {
		return true
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "address already in use") ||
		strings.Contains(msg, "only one usage of each socket address")
}

// serveFrontend 托管嵌入的前端静态资源，并为单页应用做 index.html 回退。
func serveFrontend(fsys http.FileSystem) gin.HandlerFunc {
	return func(c *gin.Context) {
		if strings.HasPrefix(c.Request.URL.Path, "/api/") || c.Request.URL.Path == "/api" {
			c.JSON(http.StatusNotFound, gin.H{"code": 404, "message": "接口不存在"})
			return
		}

		path := strings.TrimPrefix(c.Request.URL.Path, "/")
		if path != "" && path != "index.html" {
			if f, err := fsys.Open(path); err == nil {
				f.Close()
				c.FileFromFS(c.Request.URL.Path, fsys)
				return
			}
		}

		c.FileFromFS("/", fsys)
	}
}
