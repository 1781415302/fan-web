package handlers

import (
	"errors"
	"log"
	"strings"

	"github.com/gin-gonic/gin"

	"fan-web/database"
	"fan-web/middleware"
	"fan-web/services"
	"fan-web/utils"
)

type BangumiMeHandler struct {
	bangumi *services.BangumiService
	sync    *services.BangumiSync
}

func NewBangumiMeHandler(bangumi *services.BangumiService, sync *services.BangumiSync) *BangumiMeHandler {
	return &BangumiMeHandler{bangumi: bangumi, sync: sync}
}

type bangumiLinkData struct {
	Linked bool   `json:"linked"`
	Suffix string `json:"suffix,omitempty"`
}

type putBangumiRequest struct {
	AccessToken string `json:"access_token"`
}

func bangumiLinkStatus(token string, linked bool) bangumiLinkData {
	if !linked {
		return bangumiLinkData{Linked: false}
	}
	suffix := token
	if len(suffix) > 4 {
		suffix = suffix[len(suffix)-4:]
	}
	return bangumiLinkData{Linked: true, Suffix: suffix}
}

func (h *BangumiMeHandler) Get(c *gin.Context) {
	userID, ok := middleware.CurrentUserID(c)
	if !ok {
		utils.Error(c, utils.CodeUnauthenticated, "未登录")
		return
	}
	token, linked, err := database.GetBangumiToken(userID)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "查询 Bangumi 绑定失败")
		return
	}
	utils.Success(c, bangumiLinkStatus(token, linked))
}

func (h *BangumiMeHandler) Put(c *gin.Context) {
	userID, ok := middleware.CurrentUserID(c)
	if !ok {
		utils.Error(c, utils.CodeUnauthenticated, "未登录")
		return
	}
	var request putBangumiRequest
	if err := c.ShouldBindJSON(&request); err != nil {
		utils.Error(c, utils.CodeInvalidParams, "请求参数错误")
		return
	}
	token := strings.TrimSpace(request.AccessToken)
	if token == "" || len(token) > 512 {
		utils.Error(c, utils.CodeInvalidParams, "access_token 不能为空且不能超过 512 个字符")
		return
	}
	if err := h.bangumi.GetMe(token); err != nil {
		if errors.Is(err, services.ErrBangumiUnauthorized) {
			utils.Error(c, utils.CodeInvalidParams, "Bangumi 令牌无效")
			return
		}
		utils.Error(c, utils.CodeInternal, "校验 Bangumi 令牌失败")
		return
	}
	// 同一事务保存 PAT、清该用户旧任务并按已看记录重建队列；失败整体回滚。
	if err := database.BindAndSeed(userID, token); err != nil {
		log.Printf("[Bangumi] 保存绑定并重建同步队列失败: %v", err)
		utils.Error(c, utils.CodeInternal, "保存 Bangumi 令牌失败")
		return
	}
	utils.Success(c, bangumiLinkStatus(token, true))
	// 写库成功后只唤醒后台单消费者，请求处理不等上游。
	h.sync.Wake()
}

func (h *BangumiMeHandler) Delete(c *gin.Context) {
	userID, ok := middleware.CurrentUserID(c)
	if !ok {
		utils.Error(c, utils.CodeUnauthenticated, "未登录")
		return
	}
	// 先读当前 token 再条件解绑：只清除读到的那份绑定，绝不误删并发换上的新 PAT。
	token, linked, err := database.GetBangumiToken(userID)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "查询 Bangumi 绑定失败")
		return
	}
	if !linked {
		token = ""
	}
	cleared, err := database.UnbindIfCurrent(userID, token)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "解除 Bangumi 绑定失败")
		return
	}
	if !cleared {
		// 条件未命中：行已消失视为幂等成功；已换为另一非空 PAT 报 9999，失配不当作解绑成功。
		current, stillLinked, err := database.GetBangumiToken(userID)
		if err != nil {
			utils.Error(c, utils.CodeInternal, "查询 Bangumi 绑定失败")
			return
		}
		if stillLinked && current != "" {
			utils.Error(c, utils.CodeInternal, services.ErrBindingChanged.Error())
			return
		}
		if _, err := database.UnbindIfCurrent(userID, ""); err != nil {
			utils.Error(c, utils.CodeInternal, "清除同步队列失败")
			return
		}
	}
	utils.Success(c, bangumiLinkData{Linked: false})
}

func (h *BangumiMeHandler) Sync(c *gin.Context) {
	userID, ok := middleware.CurrentUserID(c)
	if !ok {
		utils.Error(c, utils.CodeUnauthenticated, "未登录")
		return
	}
	_, linked, err := database.GetBangumiToken(userID)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "查询 Bangumi 绑定失败")
		return
	}
	if !linked {
		utils.Error(c, utils.CodeInvalidParams, "未绑定 Bangumi")
		return
	}
	if h.sync == nil {
		utils.Error(c, utils.CodeInternal, "同步服务未初始化")
		return
	}
	result, err := h.sync.SyncInbound(userID)
	if err != nil {
		if errors.Is(err, services.ErrBangumiUnauthorized) {
			utils.Error(c, utils.CodeInvalidParams, "Bangumi 令牌无效")
			return
		}
		if errors.Is(err, services.ErrBindingChanged) {
			utils.Error(c, utils.CodeInternal, services.ErrBindingChanged.Error())
			return
		}
		utils.Error(c, utils.CodeInternal, "同步 Bangumi 进度失败")
		return
	}
	utils.Success(c, result)
}
