package services

import (
	"context"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"fan-web/database"
	"fan-web/models"
	"fan-web/services/matching"
)

func waitJobLeftRunning(t *testing.T, job *LibraryJob) ScanJob {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		snap := job.Snapshot()
		if snap.State != ScanJobRunning {
			return snap
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("job still running")
	return ScanJob{}
}

func TestLibraryJobStartTwiceRunsScanOnce(t *testing.T) {
	setupLibraryDB(t)
	root := t.TempDir()
	if err := writeEmptyFile(filepath.Join(root, "[ANi] Bocchi the Rock! - 01 [1080p].mkv")); err != nil {
		t.Fatal(err)
	}

	started := make(chan struct{})
	release := make(chan struct{})
	var searches atomic.Int32
	var closeOnce sync.Once
	bangumi := mockBangumiResponses(func(request *http.Request) string {
		if strings.HasPrefix(request.URL.Path, "/search/subject/") {
			searches.Add(1)
			closeOnce.Do(func() { close(started) })
			<-release
			return `{"list":[{"id":1001,"name":"Bocchi the Rock!","name_cn":"孤独摇滚！","summary":"summary","eps_count":12,"images":{"large":"https://example.com/cover.jpg"}}]}`
		}
		if request.URL.Path == "/v0/subjects/1001" {
			return `{"id":1001,"name":"Bocchi the Rock!","name_cn":"孤独摇滚！","summary":"summary","total_episodes":12,"images":{"large":"https://example.com/cover.jpg"}}`
		}
		return `{}`
	})

	job := NewLibraryJob(NewLibraryService(bangumi, root))
	first := job.Start()
	if first.State != ScanJobRunning {
		t.Fatalf("first Start state = %q, want running", first.State)
	}
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("Scan did not enter Search")
	}
	second := job.Start()
	if second.State != ScanJobRunning {
		t.Fatalf("second Start state = %q, want running", second.State)
	}
	close(release)

	done := waitJobLeftRunning(t, job)
	if done.State != ScanJobDone {
		t.Fatalf("job state = %q error=%q, want done", done.State, done.Error)
	}
	if searches.Load() != 1 {
		t.Fatalf("Scan ran %d times, want 1", searches.Load())
	}
}

func TestLibraryJobScanErrorDoesNotChangeTable(t *testing.T) {
	setupLibraryDB(t)
	if err := database.ReplaceUnidentified([]models.UnidentifiedFile{
		{FileName: "keep.mkv", Reason: "old", FilePath: "dir", Candidates: []models.MatchCandidate{}},
	}); err != nil {
		t.Fatal(err)
	}

	job := NewLibraryJob(NewLibraryService(mockBangumiService(), filepath.Join(t.TempDir(), "missing-root")))
	if snap := job.Start(); snap.State != ScanJobRunning {
		t.Fatalf("Start state = %q, want running", snap.State)
	}
	done := waitJobLeftRunning(t, job)
	if done.State != ScanJobError {
		t.Fatalf("job state = %q error=%q, want error", done.State, done.Error)
	}

	items, total, err := database.ListUnidentified(1, 50)
	if err != nil {
		t.Fatal(err)
	}
	if total != 1 || len(items) != 1 || items[0].FileName != "keep.mkv" || items[0].Reason != "old" {
		t.Fatalf("Scan 失败不得改表, got total=%d items=%#v", total, items)
	}
}

func TestLibraryJobSuccessWritesFilteredUnidentified(t *testing.T) {
	setupLibraryDB(t)
	root := t.TempDir()
	relDir := "Show"
	if err := os.MkdirAll(filepath.Join(root, relDir), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := writeEmptyFile(filepath.Join(root, relDir, "unknown.mkv")); err != nil {
		t.Fatal(err)
	}
	if err := writeEmptyFile(filepath.Join(root, relDir, "Alpha - 01.mkv")); err != nil {
		t.Fatal(err)
	}

	var associateOnce sync.Once
	bangumi := mockBangumiResponses(func(request *http.Request) string {
		if strings.HasPrefix(request.URL.Path, "/search/subject/") {
			associateOnce.Do(func() {
				anime, err := database.CreateAnime(&models.Anime{Title: "Manual", FilePath: relDir})
				if err != nil {
					t.Errorf("CreateAnime in Search: %v", err)
					return
				}
				if err := database.CreateEpisode(&models.Episode{
					AnimeID:  anime.ID,
					EpNumber: 1,
					FilePath: "unknown.mkv",
				}); err != nil {
					t.Errorf("CreateEpisode in Search: %v", err)
				}
			})
			return `{"list":[]}`
		}
		return `{}`
	})

	job := NewLibraryJob(NewLibraryService(bangumi, root))
	if snap := job.Start(); snap.State != ScanJobRunning {
		t.Fatalf("Start state = %q, want running", snap.State)
	}
	done := waitJobLeftRunning(t, job)
	if done.State != ScanJobDone || done.Result == nil {
		t.Fatalf("job state = %q error=%q result=%#v, want done with result", done.State, done.Error, done.Result)
	}

	want := make(map[string]UnidentifiedFile)
	for _, file := range done.Result.Unidentified {
		associated, err := database.IsFileAssociated(file.FileName, file.FilePath)
		if err != nil {
			t.Fatal(err)
		}
		if associated {
			continue
		}
		want[file.FilePath+"/"+file.FileName] = file
	}

	items, total, err := database.ListUnidentified(1, 50)
	if err != nil {
		t.Fatal(err)
	}
	if total != len(want) || len(items) != len(want) {
		t.Fatalf("ListUnidentified total=%d len=%d, want %d (result=%#v items=%#v)", total, len(items), len(want), done.Result.Unidentified, items)
	}
	for _, item := range items {
		key := item.FilePath + "/" + item.FileName
		_, ok := want[key]
		if !ok {
			t.Fatalf("unexpected stored unidentified %#v, want keys %v", item, keysOf(want))
		}
	}
}

func keysOf(m map[string]UnidentifiedFile) []string {
	out := make([]string, 0, len(m))
	for key := range m {
		out = append(out, key)
	}
	return out
}

func TestLibraryJobRunNoDataRace(t *testing.T) {
	// 扫描根指向不存在路径 → Start → 等待离开 running；循环多次。
	// 修复前 defer 无锁读 current.State，与下一轮 Start 写 State 在 -race 下稳定报 DATA RACE。
	setupLibraryDB(t)
	missingRoot := filepath.Join(t.TempDir(), "missing-root")
	job := NewLibraryJob(NewLibraryService(mockBangumiService(), missingRoot))
	for i := 0; i < 50; i++ {
		if snap := job.Start(); snap.State != ScanJobRunning {
			t.Fatalf("iter %d Start state = %q, want running", i, snap.State)
		}
		done := waitJobLeftRunning(t, job)
		if done.State != ScanJobError {
			t.Fatalf("iter %d job state = %q error=%q, want error", i, done.State, done.Error)
		}
	}
}

// fwbBlockingProvider 阻塞匹配桩：首次 Search（文件收集之后）发出 entered 并等待 release，
// 用于在扫描运行中注入收件箱并发变更；searchErr 非空时模拟上游失败。
type fwbBlockingProvider struct {
	inner     matchingProvider
	once      sync.Once
	entered   chan struct{}
	release   chan struct{}
	searchErr error
}

func (p *fwbBlockingProvider) Search(ctx context.Context, kw string) (matchingSearchResult, error) {
	if p.entered != nil {
		p.once.Do(func() {
			close(p.entered)
			<-p.release
		})
	}
	if p.searchErr != nil {
		return matchingSearchResult{}, p.searchErr
	}
	return p.inner.Search(ctx, kw)
}

func (p *fwbBlockingProvider) Detail(ctx context.Context, id int) (matching.Subject, error) {
	return p.inner.Detail(ctx, id)
}

func (p *fwbBlockingProvider) Chapters(ctx context.Context, id int) ([]matching.Chapter, error) {
	return p.inner.Chapters(ctx, id)
}

func fwbV2Job(t *testing.T, root string, p matchingProvider) *LibraryJob {
	t.Helper()
	rt, err := NewMatchingRuntime(nil, matching.EngineV2, "")
	if err != nil {
		t.Fatalf("runtime: %v", err)
	}
	svc := NewLibraryService(nil, root, WithLibraryMatching(rt))
	svc.newSession = func(ctx context.Context) *MatchingSession {
		return newMatchingSessionForTest(ctx, rt, p)
	}
	return NewLibraryJob(svc)
}

// fwbAssertResultMatchesTable 断言作业结果的 Unidentified 与收件箱表逐行一致（含顺序）。
func fwbAssertResultMatchesTable(t *testing.T, done ScanJob) map[string]UnidentifiedFile {
	t.Helper()
	if done.State != ScanJobDone || done.Result == nil {
		t.Fatalf("job state = %q error=%q result=%#v, want done with result", done.State, done.Error, done.Result)
	}
	if done.Result.Unidentified == nil {
		t.Fatal("Result.Unidentified 不得为 nil，空列表应为 []")
	}
	items, total, err := database.ListUnidentified(1, 100)
	if err != nil {
		t.Fatal(err)
	}
	if total != len(done.Result.Unidentified) || len(items) != len(done.Result.Unidentified) {
		t.Fatalf("结果 %d 行与表 %d 行不一致: result=%#v table=%#v", len(done.Result.Unidentified), total, done.Result.Unidentified, items)
	}
	byKey := make(map[string]UnidentifiedFile, len(items))
	for i, item := range items {
		got := done.Result.Unidentified[i]
		if got.FileName != item.FileName || got.FilePath != item.FilePath || got.Reason != item.Reason || len(got.Candidates) != len(item.Candidates) {
			t.Fatalf("第 %d 行结果与表不一致: result=%#v table=%#v", i, got, item)
		}
		if got.Candidates == nil {
			t.Fatalf("第 %d 行 candidates 不得为 nil", i)
		}
		byKey[got.FilePath+"|"+got.FileName] = got
	}
	return byKey
}

func fwbAssertNoConnLeak(t *testing.T) {
	t.Helper()
	if inUse := database.DB.Stats().InUse; inUse != 0 {
		t.Fatalf("连接泄漏：InUse=%d，want 0", inUse)
	}
}

func TestFWBLibraryJobMergesConcurrentInboxChanges(t *testing.T) {
	setupLibraryDB(t)
	root := t.TempDir()
	writeLibFile(t, root, filepath.Join("Show", "Alpha - 01.mkv"))
	writeLibFile(t, root, filepath.Join("Show", "Gamma - 01.mkv"))
	writeLibFile(t, root, filepath.Join("Sub", "Dir", "Eps - 01.mkv"))
	writeLibFile(t, root, "Delta - 01.mkv")
	if err := database.ReplaceUnidentified([]models.UnidentifiedFile{
		{FilePath: "Show", FileName: "Alpha - 01.mkv", Reason: "旧原因"},
		{FilePath: "Gone", FileName: "old.mkv", Reason: "旧原因"},
	}); err != nil {
		t.Fatal(err)
	}

	fake := newFakeSessionProvider()
	fake.exactOnly = true
	p := &fwbBlockingProvider{inner: fake, entered: make(chan struct{}), release: make(chan struct{})}
	job := fwbV2Job(t, root, p)

	if snap := job.Start(); snap.State != ScanJobRunning {
		t.Fatalf("Start state = %q, want running", snap.State)
	}
	// running 发布即已持有窗口：紧随其后的写入必须被登记（根目录）。
	if err := database.UpsertUnidentifiedFiles([]models.UnidentifiedFile{
		{FilePath: "", FileName: "Delta - 01.mkv", Reason: "辅助即写"},
	}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-p.entered:
	case <-time.After(5 * time.Second):
		t.Fatal("扫描未进入匹配")
	}
	// 文件收集之后：新增 Beta、同秒刷新 Alpha、混合分隔符写入、并发确认 Gamma。
	if err := database.UpsertUnidentifiedFiles([]models.UnidentifiedFile{
		{FilePath: "Show", FileName: "Beta - 01.mkv", Reason: "辅助 Beta"},
	}); err != nil {
		t.Fatal(err)
	}
	if err := database.UpsertUnidentifiedFiles([]models.UnidentifiedFile{
		{FilePath: "Show", FileName: "Alpha - 01.mkv", Reason: "Alpha 刷新"},
	}); err != nil {
		t.Fatal(err)
	}
	if err := database.UpsertUnidentifiedFiles([]models.UnidentifiedFile{
		{FilePath: "Sub\\Dir", FileName: "Eps - 01.mkv", Reason: "辅助分隔符"},
	}); err != nil {
		t.Fatal(err)
	}
	anime, err := database.CreateAnime(&models.Anime{Title: "Gamma", FilePath: "Show"})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.CreateEpisode(&models.Episode{AnimeID: anime.ID, EpNumber: 1, FilePath: "Gamma - 01.mkv"}); err != nil {
		t.Fatal(err)
	}
	if err := database.DeleteUnidentifiedFiles("Show", []string{"Gamma - 01.mkv"}); err != nil {
		t.Fatal(err)
	}
	close(p.release)

	done := waitJobLeftRunning(t, job)
	got := fwbAssertResultMatchesTable(t, done)
	if done.Result.TotalFiles != 4 {
		t.Fatalf("扫描统计应保留，TotalFiles = %d, want 4", done.Result.TotalFiles)
	}
	if got["Show|Alpha - 01.mkv"].Reason != "Alpha 刷新" {
		t.Fatalf("同秒刷新的 Alpha 应保留新值，got %#v", got)
	}
	if got["Show|Beta - 01.mkv"].Reason != "辅助 Beta" {
		t.Fatalf("收集后新增的 Beta 应保留，got %#v", got)
	}
	if got["|Delta - 01.mkv"].Reason != "辅助即写" {
		t.Fatalf("running 发布后立即写入的根目录条目应保留，got %#v", got)
	}
	if got["Sub/Dir|Eps - 01.mkv"].Reason != "辅助分隔符" {
		t.Fatalf("混合分隔符并发写入应按规范键保留，got %#v", got)
	}
	if _, ok := got["Show|Gamma - 01.mkv"]; ok {
		t.Fatal("扫描期间被确认的 Gamma 不得出现在结果或收件箱中")
	}
	if _, ok := got["Gone|old.mkv"]; ok {
		t.Fatal("未触碰且本次未命中的旧行应删除")
	}
	if len(got) != 4 {
		t.Fatalf("want 4 行，got %#v", got)
	}
	fwbAssertNoConnLeak(t)
}

func TestFWBLibraryJobRestartAfterTerminalWithoutWait(t *testing.T) {
	setupLibraryDB(t)
	root := t.TempDir()
	missing := filepath.Join(t.TempDir(), "missing-root")
	okJob := NewLibraryJob(NewLibraryService(mockBangumiService(), root))
	errJob := NewLibraryJob(NewLibraryService(mockBangumiService(), missing))
	for i := 0; i < 20; i++ {
		if snap := okJob.Start(); snap.State != ScanJobRunning {
			t.Fatalf("iter %d okJob Start = %q error=%q, want running（终态后不得撞旧窗口）", i, snap.State, snap.Error)
		}
		done := waitJobLeftRunning(t, okJob)
		if done.State != ScanJobDone || done.Result == nil || done.Result.Unidentified == nil || len(done.Result.Unidentified) != 0 {
			t.Fatalf("iter %d 空库成功应 done 且 Unidentified=[]，got %#v", i, done)
		}
		// 终态发布后立即由另一作业重启：窗口必须已释放。
		if snap := errJob.Start(); snap.State != ScanJobRunning {
			t.Fatalf("iter %d errJob Start = %q error=%q, want running", i, snap.State, snap.Error)
		}
		if done := waitJobLeftRunning(t, errJob); done.State != ScanJobError || done.Result != nil {
			t.Fatalf("iter %d 扫描失败应 error 且无结果，got %#v", i, done)
		}
	}
	fwbAssertNoConnLeak(t)
}

func TestFWBLibraryJobStartReportsBusyWindow(t *testing.T) {
	setupLibraryDB(t)
	window, err := database.BeginInboxScan()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(window.Close)
	job := NewLibraryJob(NewLibraryService(mockBangumiService(), t.TempDir()))
	snap := job.Start()
	if snap.State != ScanJobError || !strings.Contains(snap.Error, database.ErrInboxScanBusy.Error()) || snap.FinishedAt == nil || snap.Result != nil {
		t.Fatalf("开窗失败应同步返回 error 快照，got %#v", snap)
	}
	if again := job.Snapshot(); again.State != ScanJobError {
		t.Fatalf("Snapshot = %#v, want error", again)
	}
	window.Close()
	if snap := job.Start(); snap.State != ScanJobRunning {
		t.Fatalf("窗口释放后应可启动，got %#v", snap)
	}
	if done := waitJobLeftRunning(t, job); done.State != ScanJobDone {
		t.Fatalf("got %#v, want done", done)
	}
}

func TestFWBLibraryJobFinishFailureKeepsTableThenRerun(t *testing.T) {
	setupLibraryDB(t)
	root := t.TempDir()
	writeLibFile(t, root, filepath.Join("Show", "unknown.mkv"))
	if err := database.ReplaceUnidentified([]models.UnidentifiedFile{
		{FilePath: "dir", FileName: "keep.mkv", Reason: "old", Candidates: []models.MatchCandidate{}},
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := database.DB.Exec("CREATE TRIGGER fwb_fail_insert BEFORE INSERT ON unidentified_files BEGIN SELECT RAISE(ABORT, 'fwb 注入失败'); END;"); err != nil {
		t.Fatal(err)
	}
	job := NewLibraryJob(NewLibraryService(mockBangumiService(), root))
	job.Start()
	done := waitJobLeftRunning(t, job)
	if done.State != ScanJobError || done.Result != nil {
		t.Fatalf("合并事务中断应 error 且不发布结果，got %#v", done)
	}
	items, total, err := database.ListUnidentified(1, 50)
	if err != nil {
		t.Fatal(err)
	}
	if total != 1 || items[0].FileName != "keep.mkv" || items[0].Reason != "old" {
		t.Fatalf("合并失败不得覆盖原表，got %#v", items)
	}
	fwbAssertNoConnLeak(t)

	if _, err := database.DB.Exec("DROP TRIGGER fwb_fail_insert"); err != nil {
		t.Fatal(err)
	}
	if snap := job.Start(); snap.State != ScanJobRunning {
		t.Fatalf("失败后窗口应已释放，重跑 Start = %#v", snap)
	}
	got := fwbAssertResultMatchesTable(t, waitJobLeftRunning(t, job))
	if _, ok := got["Show|unknown.mkv"]; !ok || len(got) != 1 {
		t.Fatalf("重跑应写入本次结果并删除未命中旧行，got %#v", got)
	}
	fwbAssertNoConnLeak(t)
}

func TestFWBLibraryJobIndexAndUpstreamFailuresReportError(t *testing.T) {
	setupLibraryDB(t)
	root := t.TempDir()
	writeLibFile(t, root, filepath.Join("Show", "Alpha - 01.mkv"))
	if err := database.ReplaceUnidentified([]models.UnidentifiedFile{
		{FilePath: "dir", FileName: "keep.mkv", Reason: "old"},
	}); err != nil {
		t.Fatal(err)
	}
	assertTableKept := func() {
		t.Helper()
		items, total, err := database.ListUnidentified(1, 50)
		if err != nil {
			t.Fatal(err)
		}
		if total != 1 || items[0].FileName != "keep.mkv" || items[0].Reason != "old" {
			t.Fatalf("失败不得改表，got %#v", items)
		}
	}

	// 归属索引读取失败 → 作业报错（不再逐文件降级为“查询文件状态失败”）。
	if _, err := database.DB.Exec("ALTER TABLE episodes RENAME TO fwb_episodes_hidden"); err != nil {
		t.Fatal(err)
	}
	fake := newFakeSessionProvider()
	fake.exactOnly = true
	job := fwbV2Job(t, root, fake)
	job.Start()
	done := waitJobLeftRunning(t, job)
	if done.State != ScanJobError || done.Result != nil || !strings.Contains(done.Error, "读取已关联文件索引失败") {
		t.Fatalf("索引失败应作业报错，got %#v", done)
	}
	assertTableKept()
	if _, err := database.DB.Exec("ALTER TABLE fwb_episodes_hidden RENAME TO episodes"); err != nil {
		t.Fatal(err)
	}

	// 上游失败 → 作业报错，表不变，窗口释放。
	upJob := fwbV2Job(t, root, &fwbBlockingProvider{inner: fake, searchErr: fmt.Errorf("模拟上游失败: %w", ErrMatchUpstream)})
	upJob.Start()
	done = waitJobLeftRunning(t, upJob)
	if done.State != ScanJobError || done.Result != nil {
		t.Fatalf("上游失败应作业报错，got %#v", done)
	}
	assertTableKept()
	fwbAssertNoConnLeak(t)

	okJob := fwbV2Job(t, root, fake)
	if snap := okJob.Start(); snap.State != ScanJobRunning {
		t.Fatalf("失败后窗口应已释放，got %#v", snap)
	}
	got := fwbAssertResultMatchesTable(t, waitJobLeftRunning(t, okJob))
	if _, ok := got["Show|Alpha - 01.mkv"]; !ok {
		t.Fatalf("恢复后应正常写入，got %#v", got)
	}
	fwbAssertNoConnLeak(t)
}
