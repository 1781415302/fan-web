package handlers

import (
	"database/sql"
	"errors"
	"log"
	"sort"
	"strings"

	"github.com/gin-gonic/gin"

	"fan-web/database"
	"fan-web/utils"
)

// 清理失败 reason（契约 4.1 显式清理）。
const (
	cleanupReasonConflict    = "conflict"
	cleanupReasonUnavailable = "unavailable"
)

// cleanupMaxSafeID JS 安全整数上限（2^53-1）：剧集 ID 不得越界。
const cleanupMaxSafeID = int64(1<<53 - 1)

type deleteMissingRequest struct {
	Revision   string  `json:"revision"`
	EpisodeIDs []int64 `json:"episode_ids"`
}

type cleanupErrorData struct {
	Reason  string `json:"reason"`
	Message string `json:"message"`
}

func cleanupFail(c *gin.Context, reason, message string) {
	utils.ErrorWithData(c, utils.CodeInternal, message, cleanupErrorData{Reason: reason, Message: message})
}

// PreviewMissing GET /admin/animes/:id/missing：管理员预览失效剧集（契约 4.1 显式清理）。
// 读取全部记录与目录，逐个旧 basename 复核，仅明确不存在的列为缺失；目录不可信 → 9999 unavailable；
// 无剧集直接空预览。只读：不删库、不动磁盘。
func (h *AnimeHandler) PreviewMissing(c *gin.Context) {
	id, ok := animeID(c)
	if !ok {
		return
	}
	ctx := c.Request.Context()
	anime, err := database.GetAnimeByID(id)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			utils.Error(c, utils.CodeNotFound, "番剧不存在")
			return
		}
		utils.Error(c, utils.CodeInternal, "查询番剧失败")
		return
	}
	expected, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "读取已有集数失败")
		return
	}
	missing := []int64{}
	if len(expected) > 0 {
		missing, err = h.scanner.MissingFiles(anime.FilePath, expected)
		if err != nil {
			log.Printf("[Anime] 预览番剧 %d 失效剧集：目录不可信: %v", anime.ID, err)
			cleanupFail(c, cleanupReasonUnavailable, "番剧目录不可用或状态不可信，无法预览清理")
			return
		}
	}
	if ctx.Err() != nil {
		cleanupFail(c, cleanupReasonUnavailable, "请求已取消")
		return
	}
	preview, err := database.PreviewMissing(*anime, expected, missing)
	if err != nil {
		if errors.Is(err, database.ErrEpisodeSnapshotChanged) {
			cleanupFail(c, cleanupReasonConflict, "番剧或剧集已变化，请重新预览")
			return
		}
		log.Printf("[Anime] 预览番剧 %d 失效剧集失败: %v", anime.ID, err)
		utils.Error(c, utils.CodeInternal, "预览失效剧集失败")
		return
	}
	utils.Success(c, preview)
}

// DeleteMissing POST /admin/animes/:id/missing/cleanup {revision, episode_ids}：
// 与最新全批一致才删除，返回 {deleted}（契约 4.1 显式清理）。
// 参数非法（空、重复、越界）→ 1001；提交前重新枚举目录，部分/额外/错番 ID 或快照变化 → 9999 conflict；
// 目录不可信 → 9999 unavailable。只删库记录、进度和队列（外键级联），磁盘不动。
func (h *AnimeHandler) DeleteMissing(c *gin.Context) {
	id, ok := animeID(c)
	if !ok {
		return
	}
	var request deleteMissingRequest
	if err := c.ShouldBindJSON(&request); err != nil {
		utils.Error(c, utils.CodeInvalidParams, "请求参数错误")
		return
	}
	request.Revision = strings.TrimSpace(request.Revision)
	if request.Revision == "" {
		utils.Error(c, utils.CodeInvalidParams, "revision 不能为空")
		return
	}
	if len(request.EpisodeIDs) == 0 {
		utils.Error(c, utils.CodeInvalidParams, "episode_ids 不能为空")
		return
	}
	seen := make(map[int64]bool, len(request.EpisodeIDs))
	for _, epID := range request.EpisodeIDs {
		if epID <= 0 || epID > cleanupMaxSafeID {
			utils.Error(c, utils.CodeInvalidParams, "episode_ids 含无效 ID")
			return
		}
		if seen[epID] {
			utils.Error(c, utils.CodeInvalidParams, "episode_ids 存在重复 ID")
			return
		}
		seen[epID] = true
	}

	ctx := c.Request.Context()
	anime, err := database.GetAnimeByID(id)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			utils.Error(c, utils.CodeNotFound, "番剧不存在")
			return
		}
		utils.Error(c, utils.CodeInternal, "查询番剧失败")
		return
	}
	expected, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		utils.Error(c, utils.CodeInternal, "读取已有集数失败")
		return
	}
	if len(expected) == 0 {
		cleanupFail(c, cleanupReasonConflict, "失效剧集已变化，请重新预览")
		return
	}
	// 文件复查紧邻写事务：重新枚举目录，必须与请求的全批完全一致。
	missing, err := h.scanner.MissingFiles(anime.FilePath, expected)
	if err != nil {
		log.Printf("[Anime] 清理番剧 %d 失效剧集：目录不可信: %v", anime.ID, err)
		cleanupFail(c, cleanupReasonUnavailable, "番剧目录不可用或状态不可信，未删除任何记录")
		return
	}
	if !fwaSameIDSet(missing, request.EpisodeIDs) {
		cleanupFail(c, cleanupReasonConflict, "失效剧集已变化，请重新预览（未删除任何记录）")
		return
	}
	if ctx.Err() != nil {
		cleanupFail(c, cleanupReasonUnavailable, "请求已取消，未删除任何记录")
		return
	}
	deleted, err := database.DeleteMissing(*anime, expected, missing, request.Revision)
	if err != nil {
		if errors.Is(err, database.ErrEpisodeSnapshotChanged) {
			cleanupFail(c, cleanupReasonConflict, "番剧、剧集或观看记录已变化，请重新预览（未删除任何记录）")
			return
		}
		log.Printf("[Anime] 清理番剧 %d 失效剧集失败: %v", anime.ID, err)
		utils.Error(c, utils.CodeInternal, "清理失效剧集失败")
		return
	}
	utils.Success(c, gin.H{"deleted": deleted})
}

// fwaSameIDSet 两个 ID 列表（各自无重复）是否为同一集合。
func fwaSameIDSet(a, b []int64) bool {
	if len(a) != len(b) {
		return false
	}
	x := append([]int64(nil), a...)
	y := append([]int64(nil), b...)
	sort.Slice(x, func(i, j int) bool { return x[i] < x[j] })
	sort.Slice(y, func(i, j int) bool { return y[i] < y[j] })
	for i := range x {
		if x[i] != y[i] {
			return false
		}
	}
	return true
}
