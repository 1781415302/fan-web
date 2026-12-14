package handlers

import (
	"github.com/gin-gonic/gin"

	"fan-web/utils"
)

// PreviewMissing GET /admin/animes/:id/missing：管理员预览失效剧集（契约 4.1 显式清理）。
// FW_STAGE0：契约骨架，尚未实现且未挂路由，由 FA6 接管。
func (h *AnimeHandler) PreviewMissing(c *gin.Context) {
	utils.Error(c, utils.CodeInternal, "FW_STAGE0: PreviewMissing 尚未实现")
}

// DeleteMissing POST /admin/animes/:id/missing/cleanup {revision, episode_ids}：
// 与最新全批一致才删除，返回 {deleted}（契约 4.1 显式清理）。
// FW_STAGE0：契约骨架，尚未实现且未挂路由，由 FA6 接管。
func (h *AnimeHandler) DeleteMissing(c *gin.Context) {
	utils.Error(c, utils.CodeInternal, "FW_STAGE0: DeleteMissing 尚未实现")
}
