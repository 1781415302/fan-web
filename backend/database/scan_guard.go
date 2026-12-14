package database

import (
	"errors"

	"fan-web/models"
)

// MissingItem 清理预览中的单个缺失剧集及其影响（契约 4.1 显式清理）。
type MissingItem struct {
	EpisodeID     int64  `json:"episode_id"`
	EpNumber      int    `json:"ep_number"`
	FileName      string `json:"file_name"`
	ProgressCount int    `json:"progress_count"`
	PendingCount  int    `json:"pending_count"`
}

// MissingPreview 清理预览：Revision 为固定字段顺序 JSON 的 SHA-256 小写十六进制，只作预期版本比较。
type MissingPreview struct {
	AnimeID  int64         `json:"anime_id"`
	Revision string        `json:"revision"`
	Items    []MissingItem `json:"items"`
}

// ValidateEpisodePlan 只读预检既有目标的认领计划：与 ReconcileEpisodes 共用校验，
// 跳过写入和提交钩子。ErrEpisodeSnapshotChanged/ErrEpisodeIdentityConflict 视作 conflict（契约 4.1）。
// FW_STAGE0：契约骨架，尚未实现，由 FA1 接管。
func ValidateEpisodePlan(animeID int64, input EpisodeReconcileInput) error {
	_ = animeID
	_ = input
	return errors.New("FW_STAGE0: ValidateEpisodePlan 尚未实现")
}

// PreviewMissing 读事务复核缺失剧集并计算影响计数与 revision（契约 4.1）。
// FW_STAGE0：契约骨架，尚未实现，由 FA1 接管。
func PreviewMissing(anime models.Anime, expected []models.Episode, missing []int64) (MissingPreview, error) {
	_ = anime
	_ = expected
	_ = missing
	return MissingPreview{}, errors.New("FW_STAGE0: PreviewMissing 尚未实现")
}

// DeleteMissing 写事务重算摘要，与 revision 相同才删除缺失剧集，返回删除数；
// 不一致返回 ErrEpisodeSnapshotChanged（契约 4.1）。
// FW_STAGE0：契约骨架，尚未实现，由 FA1 接管。
func DeleteMissing(anime models.Anime, expected []models.Episode, missing []int64, revision string) (int, error) {
	_ = anime
	_ = expected
	_ = missing
	_ = revision
	return 0, errors.New("FW_STAGE0: DeleteMissing 尚未实现")
}
