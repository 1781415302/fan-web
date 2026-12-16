package services

import (
	"fmt"
	"sync"
	"time"

	"fan-web/database"
	"fan-web/models"
)

const (
	ScanJobIdle    = "idle"
	ScanJobRunning = "running"
	ScanJobDone    = "done"
	ScanJobError   = "error"
)

// ScanJob 是全库扫描作业的 JSON 快照。
type ScanJob struct {
	State      string             `json:"state"`
	StartedAt  *time.Time         `json:"started_at,omitempty"`
	FinishedAt *time.Time         `json:"finished_at,omitempty"`
	Error      string             `json:"error,omitempty"`
	Result     *LibraryScanResult `json:"result,omitempty"`
}

// LibraryJob 进程内单槽扫描作业。同一时刻只跑一趟 Scan。
type LibraryJob struct {
	lib     *LibraryService
	mu      sync.Mutex
	current ScanJob
}

func NewLibraryJob(lib *LibraryService) *LibraryJob {
	return &LibraryJob{
		lib:     lib,
		current: ScanJob{State: ScanJobIdle},
	}
}

func (j *LibraryJob) Snapshot() ScanJob {
	j.mu.Lock()
	defer j.mu.Unlock()
	return copyScanJob(j.current)
}

// Start 在 idle/done/error 时开 goroutine 跑 Scan 并立即返回 running。
// 已 running 则返回当前快照，不启第二趟。新任务先同步开启收件箱扫描窗口，
// 拿到窗口后才发布 running；开窗失败直接记录 error 并返回（不持 j.mu 重入 fail）。
func (j *LibraryJob) Start() ScanJob {
	j.mu.Lock()
	if j.current.State == ScanJobRunning {
		snap := copyScanJob(j.current)
		j.mu.Unlock()
		return snap
	}
	now := time.Now().UTC()
	window, err := database.BeginInboxScan()
	if err != nil {
		j.current = ScanJob{State: ScanJobError, StartedAt: &now, FinishedAt: &now, Error: err.Error()}
		snap := copyScanJob(j.current)
		j.mu.Unlock()
		return snap
	}
	j.current = ScanJob{State: ScanJobRunning, StartedAt: &now}
	snap := copyScanJob(j.current)
	j.mu.Unlock()
	go j.run(window)
	return snap
}

// run 执行一趟全库扫描。成功：先 Finish 合并收件箱，再 Close 释放窗口，最后 succeed；
// 错误和 panic：先 Close 再 fail。窗口操作都在进入 j.mu 之前完成并已释放 inboxMu，
// 保证终态发布后立即重启不会撞上旧窗口。defer 中的 Close 仅作幂等兜底。
func (j *LibraryJob) run(window *database.InboxScan) {
	handled := false
	defer func() {
		rec := recover()
		window.Close()
		if rec != nil {
			j.fail(fmt.Sprint(rec))
			return
		}
		// 正常路径会在每条终态(succeed/fail)后置 handled=true。若因 panic(nil)
		// 等既未 succeed 也未 fail 就退出，则兜底 fail，避免唯一扫描槽永久卡死
		// （panic(nil) 时 recover()==nil，无法被上面的分支捕获）。
		// 此处不读 j.current.State，避免与 Snapshot 产生数据竞争。
		if !handled {
			j.fail("scan aborted unexpectedly")
		}
	}()

	result, err := j.lib.Scan()
	if err != nil {
		window.Close()
		j.fail(err.Error())
		handled = true
		return
	}

	rows, err := window.Finish(unidentifiedRowsForWrite(result.Unidentified))
	if err != nil {
		window.Close()
		j.fail(err.Error())
		handled = true
		return
	}
	window.Close()
	// Result.Unidentified 使用合并后的最终行，其余扫描统计保留。
	result.Unidentified = fwbUnidentifiedFromRows(rows)
	j.succeed(result)
	handled = true
}

func (j *LibraryJob) fail(message string) {
	now := time.Now().UTC()
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.current.State != ScanJobRunning {
		return
	}
	j.current.State = ScanJobError
	j.current.FinishedAt = &now
	j.current.Error = message
	j.current.Result = nil
}

func (j *LibraryJob) succeed(result *LibraryScanResult) {
	now := time.Now().UTC()
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.current.State != ScanJobRunning {
		return
	}
	j.current.State = ScanJobDone
	j.current.FinishedAt = &now
	j.current.Error = ""
	j.current.Result = result
}

// unidentifiedRowsForWrite 把扫描结果纯转换为收件箱行（不访问数据库）；
// 归属过滤由 InboxScan.Finish 在合并事务内统一裁决。
func unidentifiedRowsForWrite(files []UnidentifiedFile) []models.UnidentifiedFile {
	rows := make([]models.UnidentifiedFile, 0, len(files))
	for _, file := range files {
		candidates := make([]models.MatchCandidate, 0, len(file.Candidates))
		for _, candidate := range file.Candidates {
			candidates = append(candidates, models.MatchCandidate{
				ID:      candidate.ID,
				Name:    candidate.Name,
				NameCn:  candidate.NameCn,
				Score:   candidate.Score,
				Year:    candidate.Year,
				EpCount: candidate.EpCount,
			})
		}
		rows = append(rows, models.UnidentifiedFile{
			FileName:   file.FileName,
			Reason:     file.Reason,
			FilePath:   file.FilePath,
			Candidates: candidates,
		})
	}
	return rows
}

// fwbUnidentifiedFromRows 把收件箱最终行转换回扫描结果条目，保持行序，空候选为 []。
func fwbUnidentifiedFromRows(rows []models.UnidentifiedFile) []UnidentifiedFile {
	files := make([]UnidentifiedFile, 0, len(rows))
	for _, row := range rows {
		candidates := make([]MatchCandidate, 0, len(row.Candidates))
		for _, candidate := range row.Candidates {
			candidates = append(candidates, MatchCandidate{
				ID:      candidate.ID,
				Name:    candidate.Name,
				NameCn:  candidate.NameCn,
				Score:   candidate.Score,
				Year:    candidate.Year,
				EpCount: candidate.EpCount,
			})
		}
		files = append(files, UnidentifiedFile{
			FileName:   row.FileName,
			Reason:     row.Reason,
			FilePath:   row.FilePath,
			Candidates: candidates,
		})
	}
	return files
}

func copyScanJob(job ScanJob) ScanJob {
	out := job
	if job.StartedAt != nil {
		started := *job.StartedAt
		out.StartedAt = &started
	}
	if job.FinishedAt != nil {
		finished := *job.FinishedAt
		out.FinishedAt = &finished
	}
	return out
}
