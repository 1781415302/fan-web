package database

import (
	"errors"

	"fan-web/models"
)

// ErrInboxScanBusy 已有全库扫描窗口占用收件箱登记槽（单进程单槽）（契约 4.2）。
var ErrInboxScanBusy = errors.New("收件箱扫描进行中")

// InboxScan 全库扫描期间的收件箱并发变更窗口（不透明）：touched 记录本窗口内被并发触碰的文件键，
// touchedDirs 记录整目录删除，closed 表示窗口已释放（契约 4.2）。
type InboxScan struct {
	touched     map[FileKey]struct{}
	touchedDirs map[string]struct{}
	closed      bool
}

// BeginInboxScan 开启收件箱扫描窗口；已占用返回 ErrInboxScanBusy（契约 4.2）。
// FW_STAGE0：契约骨架，尚未实现，由 FB2 接管。
func BeginInboxScan() (*InboxScan, error) {
	return nil, errors.New("FW_STAGE0: BeginInboxScan 尚未实现")
}

// Finish 在事务内一次性合并本次扫描结果与并发变更，返回实际行（updated_at DESC, id DESC）（契约 4.2）。
// FW_STAGE0：契约骨架，尚未实现，由 FB2 接管。
func (s *InboxScan) Finish(rows []models.UnidentifiedFile) ([]models.UnidentifiedFile, error) {
	_ = rows
	return nil, errors.New("FW_STAGE0: InboxScan.Finish 尚未实现")
}

// Close 幂等释放本窗口（契约 4.2）。
// FW_STAGE0：契约骨架，尚未实现，由 FB2 接管；骨架阶段 BeginInboxScan 不产生窗口，此处仅标记关闭。
func (s *InboxScan) Close() {
	if s == nil {
		return
	}
	s.closed = true
}
