package database

import (
	"errors"
	"fmt"
	"strings"
	"sync"

	"fan-web/models"
)

// ErrInboxScanBusy 已有全库扫描窗口占用收件箱登记槽（单进程单槽）（契约 4.2）。
var ErrInboxScanBusy = errors.New("收件箱扫描进行中")

// errInboxScanClosed 窗口已合并或已释放后再调用 Finish。
var errInboxScanClosed = errors.New("收件箱扫描窗口已结束")

// inboxMu 串行化收件箱变更登记、Finish 与 Close；锁序固定为 inboxMu → DB，
// 绝不在持有 DB 连接/事务时再拿 inboxMu，也绝不持有它跨扫描或网络。
// activeInboxScan 为当前唯一窗口（单进程单槽），仅在持 inboxMu 时读写。
var (
	inboxMu         sync.Mutex
	activeInboxScan *InboxScan
)

// fwbSelectUnidentifiedSQL 收件箱整表读取列（与 scanUnidentified 列序一致）。
const fwbSelectUnidentifiedSQL = "SELECT id, file_path, file_name, reason, candidates, updated_at FROM unidentified_files"

// InboxScan 全库扫描期间的收件箱并发变更窗口（不透明）：touched 记录本窗口内被并发触碰的文件键，
// touchedDirs 记录整目录删除，closed 表示窗口已释放（契约 4.2）。
type InboxScan struct {
	touched     map[FileKey]struct{}
	touchedDirs map[string]struct{}
	closed      bool
}

// BeginInboxScan 开启收件箱扫描窗口；已占用返回 ErrInboxScanBusy（契约 4.2）。
func BeginInboxScan() (*InboxScan, error) {
	inboxMu.Lock()
	defer inboxMu.Unlock()
	if activeInboxScan != nil {
		return nil, ErrInboxScanBusy
	}
	s := &InboxScan{
		touched:     make(map[FileKey]struct{}),
		touchedDirs: make(map[string]struct{}),
	}
	activeInboxScan = s
	return s, nil
}

// Close 幂等释放本窗口（契约 4.2）。只释放自身占用的槽，不影响之后新开的窗口。
func (s *InboxScan) Close() {
	if s == nil {
		return
	}
	inboxMu.Lock()
	defer inboxMu.Unlock()
	s.closed = true
	if activeInboxScan == s {
		activeInboxScan = nil
	}
}

// markInboxKeysLocked 把已提交变更涉及的文件键登记到活跃窗口；调用方须持 inboxMu。
func markInboxKeysLocked(keys []FileKey) {
	s := activeInboxScan
	if s == nil || s.closed {
		return
	}
	for _, key := range keys {
		s.touched[key] = struct{}{}
	}
}

// markInboxDirLocked 把已提交的整目录删除登记到活跃窗口；调用方须持 inboxMu。
func markInboxDirLocked(dir string) {
	s := activeInboxScan
	if s == nil || s.closed {
		return
	}
	s.touchedDirs[NewFileKey(dir, "").Dir] = struct{}{}
}

// isTouched 判断键在窗口内是否被并发触碰（逐文件登记或整目录删除）；调用方须持 inboxMu。
func (s *InboxScan) isTouched(key FileKey) bool {
	if _, ok := s.touched[key]; ok {
		return true
	}
	_, ok := s.touchedDirs[key.Dir]
	return ok
}

// Finish 在事务内一次性合并本次扫描结果与并发变更，返回实际行（updated_at DESC, id DESC）（契约 4.2）。
// 事务内重新批量读归属与收件箱：已认领 → 清理；有并发触碰 → 保留最新值或删除结果；
// 其余本次命中 → 按键 upsert；其余未命中 → 删除旧行。新扫描重复键取首条；
// 历史分隔符别名冲突保留最新 updated_at、再取 ID 大者，保留胜者 ID。
// 查询最终列表后才提交；任一步失败整体回滚，不改原表、不返回结果。
func (s *InboxScan) Finish(rows []models.UnidentifiedFile) ([]models.UnidentifiedFile, error) {
	if s == nil {
		return nil, errInboxScanClosed
	}
	scanned := make(map[FileKey]models.UnidentifiedFile, len(rows))
	order := make([]FileKey, 0, len(rows))
	for _, row := range rows {
		if strings.TrimSpace(row.FileName) == "" {
			return nil, fmt.Errorf("InboxScan.Finish: 文件名不得为空")
		}
		key := NewFileKey(row.FilePath, row.FileName)
		if _, dup := scanned[key]; dup {
			continue
		}
		scanned[key] = row
		order = append(order, key)
	}

	inboxMu.Lock()
	defer inboxMu.Unlock()
	if s.closed || activeInboxScan != s {
		return nil, errInboxScanClosed
	}
	// 一次性：无论成败本窗口都不再接受合并与登记，随后由调用方 Close 释放槽。
	s.closed = true
	return s.finishLocked(scanned, order)
}

// fwbQueryUnidentifiedTx 在事务内读取收件箱行。
func fwbQueryUnidentifiedTx(q fwbRowQueryer, query string) ([]models.UnidentifiedFile, error) {
	rows, err := q.Query(query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]models.UnidentifiedFile, 0)
	for rows.Next() {
		item, err := scanUnidentified(rows)
		if err != nil {
			return nil, err
		}
		items = append(items, *item)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return items, nil
}

func (s *InboxScan) finishLocked(scanned map[FileKey]models.UnidentifiedFile, order []FileKey) ([]models.UnidentifiedFile, error) {
	tx, err := DB.Begin()
	if err != nil {
		return nil, fmt.Errorf("开启事务失败: %w", err)
	}
	defer tx.Rollback()

	associated, err := fwbLoadAssociations(tx)
	if err != nil {
		return nil, err
	}
	current, err := fwbQueryUnidentifiedTx(tx, fwbSelectUnidentifiedSQL)
	if err != nil {
		return nil, err
	}
	existing := make(map[FileKey][]models.UnidentifiedFile)
	existingOrder := make([]FileKey, 0)
	for _, item := range current {
		key := NewFileKey(item.FilePath, item.FileName)
		if _, ok := existing[key]; !ok {
			existingOrder = append(existingOrder, key)
		}
		existing[key] = append(existing[key], item)
	}

	deleteStmt, err := tx.Prepare("DELETE FROM unidentified_files WHERE id = ?")
	if err != nil {
		return nil, err
	}
	defer deleteStmt.Close()
	updateStmt, err := tx.Prepare(
		"UPDATE unidentified_files SET file_path = ?, reason = ?, candidates = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?",
	)
	if err != nil {
		return nil, err
	}
	defer updateStmt.Close()
	insertStmt, err := tx.Prepare(
		"INSERT INTO unidentified_files (file_path, file_name, reason, candidates) VALUES (?, ?, ?, ?)",
	)
	if err != nil {
		return nil, err
	}
	defer insertStmt.Close()

	for _, key := range existingOrder {
		group := existing[key]
		winner := group[0]
		for _, item := range group[1:] {
			if item.UpdatedAt.After(winner.UpdatedAt) || (item.UpdatedAt.Equal(winner.UpdatedAt) && item.ID > winner.ID) {
				winner = item
			}
		}
		// 先删分隔符别名败者，避免胜者改写 file_path 时撞唯一索引。
		for _, item := range group {
			if item.ID == winner.ID {
				continue
			}
			if _, err := deleteStmt.Exec(item.ID); err != nil {
				return nil, err
			}
		}

		if _, claimed := associated[key]; claimed {
			if _, err := deleteStmt.Exec(winner.ID); err != nil {
				return nil, err
			}
			continue
		}
		if s.isTouched(key) {
			continue
		}
		if row, hit := scanned[key]; hit {
			candidates, err := marshalCandidates(row.Candidates)
			if err != nil {
				return nil, err
			}
			if _, err := updateStmt.Exec(key.Dir, row.Reason, candidates, winner.ID); err != nil {
				return nil, err
			}
			continue
		}
		if _, err := deleteStmt.Exec(winner.ID); err != nil {
			return nil, err
		}
	}

	for _, key := range order {
		if _, ok := existing[key]; ok {
			continue
		}
		if _, claimed := associated[key]; claimed {
			continue
		}
		if s.isTouched(key) {
			continue
		}
		row := scanned[key]
		candidates, err := marshalCandidates(row.Candidates)
		if err != nil {
			return nil, err
		}
		if _, err := insertStmt.Exec(key.Dir, row.FileName, row.Reason, candidates); err != nil {
			return nil, err
		}
	}

	items, err := fwbQueryUnidentifiedTx(tx, fwbSelectUnidentifiedSQL+" ORDER BY updated_at DESC, id DESC")
	if err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return items, nil
}
