package database

import (
	"errors"
	"fmt"
	"path/filepath"
	"sync"
	"testing"

	"fan-web/models"
)

// fwbSetupDB 为 1B 测试/基准建立独立临时库，结束时关闭连接并释放可能遗留的收件箱窗口。
func fwbSetupDB(tb testing.TB) {
	tb.Helper()
	if err := Init(filepath.Join(tb.TempDir(), "fwb-inbox.db")); err != nil {
		tb.Fatal(err)
	}
	tb.Cleanup(func() {
		inboxMu.Lock()
		activeInboxScan = nil
		inboxMu.Unlock()
		if DB != nil {
			_ = DB.Close()
			DB = nil
		}
	})
}

// fwbAssociate 直接写入一部番剧（目录 dir）及其剧集，使 names 成为已关联文件。
func fwbAssociate(tb testing.TB, dir string, names ...string) {
	tb.Helper()
	res, err := DB.Exec("INSERT INTO animes (title, file_path) VALUES (?, ?)", "fwb-"+dir, dir)
	if err != nil {
		tb.Fatal(err)
	}
	animeID, err := res.LastInsertId()
	if err != nil {
		tb.Fatal(err)
	}
	for i, name := range names {
		if _, err := DB.Exec(
			"INSERT INTO episodes (anime_id, ep_number, file_path) VALUES (?, ?, ?)",
			animeID, i+1, name,
		); err != nil {
			tb.Fatal(err)
		}
	}
}

// fwbTable 读取收件箱全表，键为 "file_path|file_name"（原样存储值）。
func fwbTable(t *testing.T) map[string]models.UnidentifiedFile {
	t.Helper()
	items, _, err := ListUnidentified(1, 100)
	if err != nil {
		t.Fatal(err)
	}
	out := make(map[string]models.UnidentifiedFile, len(items))
	for _, item := range items {
		out[item.FilePath+"|"+item.FileName] = item
	}
	return out
}

// fwbAssertSameAsTable 断言 Finish 返回值与表内实际行逐条一致（含顺序 updated_at DESC, id DESC）。
func fwbAssertSameAsTable(t *testing.T, got []models.UnidentifiedFile) {
	t.Helper()
	items, total, err := ListUnidentified(1, 100)
	if err != nil {
		t.Fatal(err)
	}
	if got == nil {
		t.Fatal("Finish 成功时返回值不得为 nil，空列表应为 []")
	}
	if total != len(got) || len(items) != len(got) {
		t.Fatalf("Finish 返回 %d 行，表内 %d 行 (got=%#v table=%#v)", len(got), total, got, items)
	}
	for i := range items {
		if items[i].ID != got[i].ID || items[i].FilePath != got[i].FilePath || items[i].FileName != got[i].FileName ||
			items[i].Reason != got[i].Reason || !items[i].UpdatedAt.Equal(got[i].UpdatedAt) {
			t.Fatalf("第 %d 行不一致: got=%#v table=%#v", i, got[i], items[i])
		}
		if got[i].Candidates == nil {
			t.Fatalf("第 %d 行 candidates 不得为 nil", i)
		}
		if i > 0 {
			prev, cur := got[i-1], got[i]
			if cur.UpdatedAt.After(prev.UpdatedAt) || (cur.UpdatedAt.Equal(prev.UpdatedAt) && cur.ID > prev.ID) {
				t.Fatalf("返回顺序须为 updated_at DESC, id DESC: %#v 在 %#v 之后", cur, prev)
			}
		}
	}
}

func fwbBegin(t *testing.T) *InboxScan {
	t.Helper()
	w, err := BeginInboxScan()
	if err != nil {
		t.Fatalf("BeginInboxScan: %v", err)
	}
	t.Cleanup(w.Close)
	return w
}

func fwbAssertNoConnLeak(t *testing.T) {
	t.Helper()
	if inUse := DB.Stats().InUse; inUse != 0 {
		t.Fatalf("连接泄漏：InUse=%d，want 0", inUse)
	}
}

func TestFWBLoadAssociationsNormalizesKeys(t *testing.T) {
	fwbSetupDB(t)
	fwbAssociate(t, "Show\\Sub ", "01.mkv", "Big Name.MKV")
	fwbAssociate(t, "", "Root.mkv")
	fwbAssociate(t, ".", "Dot.mkv")
	fwbAssociate(t, "Dup/", "x.mkv")
	fwbAssociate(t, "Dup", "x.mkv")
	if _, err := DB.Exec("INSERT INTO animes (title, file_path) VALUES ('null-dir', NULL)"); err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec("INSERT INTO episodes (anime_id, ep_number, file_path) VALUES (last_insert_rowid(), 1, 'orphan.mkv')"); err != nil {
		t.Fatal(err)
	}

	keys, err := LoadAssociations()
	if err != nil {
		t.Fatal(err)
	}
	want := []FileKey{
		{Dir: "Show/Sub", Name: "01.mkv"},
		{Dir: "Show/Sub", Name: "Big Name.MKV"},
		{Dir: "", Name: "Root.mkv"},
		{Dir: "", Name: "Dot.mkv"},
		{Dir: "Dup", Name: "x.mkv"},
	}
	if len(keys) != len(want) {
		t.Fatalf("LoadAssociations 返回 %d 键，want %d（多行同键只占一个，NULL 目录不计）: %#v", len(keys), len(want), keys)
	}
	for _, k := range want {
		if _, ok := keys[k]; !ok {
			t.Fatalf("缺少键 %#v，got %#v", k, keys)
		}
	}
	if _, ok := keys[NewFileKey("Show/Sub", "big name.mkv")]; ok {
		t.Fatal("文件名不得改变大小写")
	}
	if NewFileKey(" Show\\Sub/ ", "a\\b.mkv") != (FileKey{Dir: "Show/Sub", Name: "a/b.mkv"}) {
		t.Fatalf("NewFileKey 规范化错误: %#v", NewFileKey(" Show\\Sub/ ", "a\\b.mkv"))
	}
	if NewFileKey(".", "r.mkv").Dir != "" || NewFileKey("", "r.mkv").Dir != "" {
		t.Fatal("根目录 \".\" 与空串应同为空串")
	}
	fwbAssertNoConnLeak(t)
}

func TestFWBInboxScanSingleSlotAndIdempotentClose(t *testing.T) {
	fwbSetupDB(t)
	var nilScan *InboxScan
	nilScan.Close()

	w1, err := BeginInboxScan()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := BeginInboxScan(); !errors.Is(err, ErrInboxScanBusy) {
		t.Fatalf("第二个窗口应返回 ErrInboxScanBusy，got %v", err)
	}
	if err := ReplaceUnidentified(nil); !errors.Is(err, ErrInboxScanBusy) {
		t.Fatalf("窗口活跃时 ReplaceUnidentified 应拒绝 ErrInboxScanBusy，got %v", err)
	}
	w1.Close()
	w1.Close()
	w2, err := BeginInboxScan()
	if err != nil {
		t.Fatalf("Close 后应可重新开窗: %v", err)
	}
	w1.Close() // 旧窗口再次 Close 不得释放新窗口
	if _, err := BeginInboxScan(); !errors.Is(err, ErrInboxScanBusy) {
		t.Fatalf("旧窗口 Close 不得释放新窗口，got %v", err)
	}
	if _, err := w1.Finish(nil); err == nil {
		t.Fatal("已关闭窗口 Finish 应报错")
	}
	if _, err := w2.Finish(nil); err != nil {
		t.Fatal(err)
	}
	if _, err := w2.Finish(nil); err == nil {
		t.Fatal("Finish 为一次性，重复调用应报错")
	}
	w2.Close()
	if err := ReplaceUnidentified(nil); err != nil {
		t.Fatalf("窗口释放后 ReplaceUnidentified 应恢复可用: %v", err)
	}
	fwbAssertNoConnLeak(t)
}

func TestFWBFinishContractExample(t *testing.T) {
	for _, confirmB := range []bool{false, true} {
		t.Run(fmt.Sprintf("confirmB=%v", confirmB), func(t *testing.T) {
			fwbSetupDB(t)
			if err := ReplaceUnidentified([]models.UnidentifiedFile{{FilePath: "D", FileName: "A.mkv", Reason: "A 旧"}}); err != nil {
				t.Fatal(err)
			}
			origA := fwbTable(t)["D|A.mkv"]

			w := fwbBegin(t)
			// 扫描期间并发：写入 C、同秒更新 A。
			if err := UpsertUnidentifiedFiles([]models.UnidentifiedFile{{FilePath: "D", FileName: "C.mkv", Reason: "C 辅助"}}); err != nil {
				t.Fatal(err)
			}
			if err := UpsertUnidentifiedFiles([]models.UnidentifiedFile{{FilePath: "D", FileName: "A.mkv", Reason: "A 新值"}}); err != nil {
				t.Fatal(err)
			}
			if confirmB {
				fwbAssociate(t, "D", "B.mkv")
			}
			got, err := w.Finish([]models.UnidentifiedFile{
				{FilePath: "D", FileName: "A.mkv", Reason: "A 扫描旧快照"},
				{FilePath: "D", FileName: "B.mkv", Reason: "B 扫描"},
			})
			if err != nil {
				t.Fatal(err)
			}
			w.Close()
			fwbAssertSameAsTable(t, got)

			table := fwbTable(t)
			wantLen := 3
			if confirmB {
				wantLen = 2
			}
			if len(table) != wantLen {
				t.Fatalf("want %d 行，got %#v", wantLen, table)
			}
			if a := table["D|A.mkv"]; a.Reason != "A 新值" || a.ID != origA.ID {
				t.Fatalf("并发更新的 A 应保留新值与原 ID %d，got %#v", origA.ID, a)
			}
			if c := table["D|C.mkv"]; c.Reason != "C 辅助" {
				t.Fatalf("并发写入的 C 应保留，got %#v", c)
			}
			b, hasB := table["D|B.mkv"]
			if confirmB && hasB {
				t.Fatalf("已被确认的 B 必须清理，got %#v", b)
			}
			if !confirmB && (b.Reason != "B 扫描" || b.Candidates == nil || len(b.Candidates) != 0) {
				t.Fatalf("扫描命中的 B 应写入且空候选为 []，got %#v", b)
			}
			fwbAssertNoConnLeak(t)
		})
	}
}

func TestFWBFinishSameSecondNoopAndZeroRowDeleteAreTouched(t *testing.T) {
	fwbSetupDB(t)
	if err := ReplaceUnidentified([]models.UnidentifiedFile{
		{FilePath: "S", FileName: "x.mkv", Reason: "原值"},
		{FilePath: "S", FileName: "stale.mkv", Reason: "未命中"},
	}); err != nil {
		t.Fatal(err)
	}
	w := fwbBegin(t)
	// 相同内容、同一秒的写入也必须登记为触碰。
	if err := UpsertUnidentifiedFiles([]models.UnidentifiedFile{{FilePath: "S", FileName: "x.mkv", Reason: "原值"}}); err != nil {
		t.Fatal(err)
	}
	// 删除命中 0 行同样登记：扫描旧快照不得把它写回。
	if err := DeleteUnidentifiedFiles("S", []string{"gone.mkv"}); err != nil {
		t.Fatal(err)
	}
	got, err := w.Finish([]models.UnidentifiedFile{
		{FilePath: "S", FileName: "x.mkv", Reason: "扫描值"},
		{FilePath: "S", FileName: "gone.mkv", Reason: "扫描值"},
		{FilePath: "S", FileName: "y.mkv", Reason: "新文件"},
	})
	if err != nil {
		t.Fatal(err)
	}
	fwbAssertSameAsTable(t, got)
	table := fwbTable(t)
	if table["S|x.mkv"].Reason != "原值" {
		t.Fatalf("同秒相同内容写入应视为并发触碰保留表值，got %#v", table["S|x.mkv"])
	}
	if _, ok := table["S|gone.mkv"]; ok {
		t.Fatal("并发删除（命中 0 行）的键不得被扫描写回")
	}
	if table["S|y.mkv"].Reason != "新文件" {
		t.Fatalf("新命中应插入，got %#v", table)
	}
	if _, ok := table["S|stale.mkv"]; ok {
		t.Fatal("未触碰且本次未命中的旧行应删除")
	}
	if len(table) != 2 {
		t.Fatalf("want 2 行，got %#v", table)
	}
}

func TestFWBFinishWholeDirDeleteSkipsOldSnapshot(t *testing.T) {
	fwbSetupDB(t)
	if err := ReplaceUnidentified([]models.UnidentifiedFile{
		{FilePath: "Show/S1", FileName: "a.mkv", Reason: "旧"},
		{FilePath: "Other", FileName: "o.mkv", Reason: "旧"},
	}); err != nil {
		t.Fatal(err)
	}
	w := fwbBegin(t)
	if err := DeleteUnidentifiedByDir("Show\\S1"); err != nil {
		t.Fatal(err)
	}
	if err := UpsertUnidentifiedFiles([]models.UnidentifiedFile{{FilePath: "Show/S1", FileName: "late.mkv", Reason: "辅助迟到"}}); err != nil {
		t.Fatal(err)
	}
	got, err := w.Finish([]models.UnidentifiedFile{
		{FilePath: "Show/S1", FileName: "a.mkv", Reason: "扫描"},
		{FilePath: "Show/S1", FileName: "b.mkv", Reason: "扫描"},
		{FilePath: "Show/S1", FileName: "late.mkv", Reason: "扫描"},
		{FilePath: "Other", FileName: "o.mkv", Reason: "扫描"},
	})
	if err != nil {
		t.Fatal(err)
	}
	fwbAssertSameAsTable(t, got)
	table := fwbTable(t)
	if _, ok := table["Show/S1|a.mkv"]; ok {
		t.Fatal("整目录删除后不得写回该目录旧快照 a.mkv")
	}
	if _, ok := table["Show/S1|b.mkv"]; ok {
		t.Fatal("整目录删除后不得写回该目录旧快照 b.mkv")
	}
	if table["Show/S1|late.mkv"].Reason != "辅助迟到" {
		t.Fatalf("删除后的并发写入应保留，got %#v", table)
	}
	if table["Other|o.mkv"].Reason != "扫描" {
		t.Fatalf("其他目录按扫描结果更新，got %#v", table)
	}
	if len(table) != 2 {
		t.Fatalf("want 2 行，got %#v", table)
	}
}

func TestFWBFinishMixedSeparatorsAliasesAndRoot(t *testing.T) {
	fwbSetupDB(t)
	// ReplaceUnidentified 原样落库，借此构造历史分隔符别名。
	if err := ReplaceUnidentified([]models.UnidentifiedFile{
		{FilePath: "win\\dir", FileName: "01.mkv", Reason: "别名新"},
		{FilePath: "win/dir", FileName: "01.mkv", Reason: "别名旧"},
		{FilePath: "tie\\d", FileName: "t.mkv", Reason: "平局小ID"},
		{FilePath: "tie/d", FileName: "t.mkv", Reason: "平局大ID"},
		{FilePath: ".", FileName: "root.mkv", Reason: "根点"},
		{FilePath: "", FileName: "root.mkv", Reason: "根空"},
	}); err != nil {
		t.Fatal(err)
	}
	before := fwbTable(t)
	if _, err := DB.Exec("UPDATE unidentified_files SET updated_at = '2001-01-01 00:00:00' WHERE id = ?", before["win\\dir|01.mkv"].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec("UPDATE unidentified_files SET updated_at = '2000-01-01 00:00:00' WHERE id IN (?, ?, ?, ?, ?)",
		before["win/dir|01.mkv"].ID, before["tie\\d|t.mkv"].ID, before["tie/d|t.mkv"].ID, before[".|root.mkv"].ID, before["|root.mkv"].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec("UPDATE unidentified_files SET updated_at = '2002-01-01 00:00:00' WHERE id = ?", before[".|root.mkv"].ID); err != nil {
		t.Fatal(err)
	}

	w := fwbBegin(t)
	got, err := w.Finish([]models.UnidentifiedFile{
		{FilePath: "win/dir", FileName: "01.mkv", Reason: "扫描首条"},
		{FilePath: "win\\dir\\", FileName: "01.mkv", Reason: "重复键应忽略"},
		{FilePath: "tie/d", FileName: "t.mkv", Reason: "扫描平局"},
		{FilePath: "", FileName: "root.mkv", Reason: "扫描根"},
		{FilePath: ".", FileName: "new-root.mkv", Reason: "根新增"},
	})
	if err != nil {
		t.Fatal(err)
	}
	fwbAssertSameAsTable(t, got)
	table := fwbTable(t)
	if len(table) != 4 {
		t.Fatalf("别名合并后应剩 4 行，got %#v", table)
	}
	win := table["win/dir|01.mkv"]
	if win.ID != before["win\\dir|01.mkv"].ID || win.Reason != "扫描首条" {
		t.Fatalf("别名冲突应保留 updated_at 最新者的 ID %d，且新扫描重复键取首条，got %#v", before["win\\dir|01.mkv"].ID, win)
	}
	tie := table["tie/d|t.mkv"]
	if tie.ID != before["tie/d|t.mkv"].ID || tie.Reason != "扫描平局" {
		t.Fatalf("updated_at 平局应保留 ID 大者 %d，got %#v", before["tie/d|t.mkv"].ID, tie)
	}
	root := table["|root.mkv"]
	if root.ID != before[".|root.mkv"].ID || root.Reason != "扫描根" {
		t.Fatalf("根目录 \".\" 与 \"\" 同键，应保留最新者 ID %d 并写为空串目录，got %#v", before[".|root.mkv"].ID, root)
	}
	if table["|new-root.mkv"].Reason != "根新增" {
		t.Fatalf("根目录新增应以空串目录落库，got %#v", table)
	}
}

func TestFWBFinishFailureRollsBackAndRerun(t *testing.T) {
	fwbSetupDB(t)
	if err := ReplaceUnidentified([]models.UnidentifiedFile{{FilePath: "K", FileName: "keep.mkv", Reason: "保留"}}); err != nil {
		t.Fatal(err)
	}
	before := fwbTable(t)
	if _, err := DB.Exec("CREATE TRIGGER fwb_fail_insert BEFORE INSERT ON unidentified_files BEGIN SELECT RAISE(ABORT, 'fwb 注入失败'); END;"); err != nil {
		t.Fatal(err)
	}

	w, err := BeginInboxScan()
	if err != nil {
		t.Fatal(err)
	}
	got, err := w.Finish([]models.UnidentifiedFile{
		{FilePath: "K", FileName: "keep.mkv", Reason: "扫描更新"},
		{FilePath: "K", FileName: "new.mkv", Reason: "扫描新增"},
	})
	if err == nil {
		t.Fatalf("注入失败后 Finish 应报错，got %#v", got)
	}
	if got != nil {
		t.Fatalf("失败不得返回结果，got %#v", got)
	}
	w.Close()
	after := fwbTable(t)
	if len(after) != 1 || after["K|keep.mkv"].Reason != "保留" || !after["K|keep.mkv"].UpdatedAt.Equal(before["K|keep.mkv"].UpdatedAt) {
		t.Fatalf("事务失败必须整体回滚、不覆盖原表，got %#v", after)
	}
	fwbAssertNoConnLeak(t)

	if _, err := DB.Exec("DROP TRIGGER fwb_fail_insert"); err != nil {
		t.Fatal(err)
	}
	w2 := fwbBegin(t)
	got, err = w2.Finish([]models.UnidentifiedFile{
		{FilePath: "K", FileName: "keep.mkv", Reason: "扫描更新"},
		{FilePath: "K", FileName: "new.mkv", Reason: "扫描新增"},
	})
	if err != nil {
		t.Fatalf("中断后重跑应成功: %v", err)
	}
	fwbAssertSameAsTable(t, got)
	table := fwbTable(t)
	if len(table) != 2 || table["K|keep.mkv"].Reason != "扫描更新" || table["K|keep.mkv"].ID != before["K|keep.mkv"].ID || table["K|new.mkv"].Reason != "扫描新增" {
		t.Fatalf("重跑结果错误，got %#v", table)
	}
	fwbAssertNoConnLeak(t)
}

func TestFWBFinishEmptySuccess(t *testing.T) {
	fwbSetupDB(t)
	w := fwbBegin(t)
	got, err := w.Finish(nil)
	if err != nil {
		t.Fatal(err)
	}
	if got == nil || len(got) != 0 {
		t.Fatalf("空表空扫描应返回 []，got %#v", got)
	}
	w.Close()

	if err := ReplaceUnidentified([]models.UnidentifiedFile{{FilePath: "Z", FileName: "old.mkv", Reason: "旧"}}); err != nil {
		t.Fatal(err)
	}
	w2 := fwbBegin(t)
	got, err = w2.Finish([]models.UnidentifiedFile{})
	if err != nil {
		t.Fatal(err)
	}
	if got == nil || len(got) != 0 {
		t.Fatalf("空成功扫描应删除未触碰旧行并返回 []，got %#v", got)
	}
	fwbAssertSameAsTable(t, got)
}

func TestFWBUpsertSkipsClaimedFiles(t *testing.T) {
	fwbSetupDB(t)
	fwbAssociate(t, "Show", "01.mkv")
	fwbAssociate(t, "Win\\Dir", "a.mkv")
	if err := UpsertUnidentifiedFiles([]models.UnidentifiedFile{
		{FilePath: "Show", FileName: "01.mkv", Reason: "迟到写回"},
		{FilePath: "Show", FileName: "02.mkv", Reason: "未认领"},
		{FilePath: "Win/Dir", FileName: "a.mkv", Reason: "混合分隔符迟到写回"},
	}); err != nil {
		t.Fatal(err)
	}
	table := fwbTable(t)
	if len(table) != 1 || table["Show|02.mkv"].Reason != "未认领" {
		t.Fatalf("已被认领的文件不得写回收件箱，got %#v", table)
	}
	fwbAssertNoConnLeak(t)
}

func TestFWBConcurrentRegistrationDuringFinish(t *testing.T) {
	fwbSetupDB(t)
	w := fwbBegin(t)
	const writers = 16
	var wg sync.WaitGroup
	start := make(chan struct{})
	errs := make(chan error, writers+1)
	for i := 0; i < writers; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			<-start
			errs <- UpsertUnidentifiedFiles([]models.UnidentifiedFile{
				{FilePath: "C", FileName: fmt.Sprintf("w%02d.mkv", i), Reason: "并发"},
			})
		}(i)
	}
	var finished []models.UnidentifiedFile
	wg.Add(1)
	go func() {
		defer wg.Done()
		<-start
		var err error
		finished, err = w.Finish([]models.UnidentifiedFile{
			{FilePath: "C", FileName: "w00.mkv", Reason: "扫描旧快照"},
			{FilePath: "C", FileName: "scan.mkv", Reason: "扫描"},
		})
		errs <- err
	}()
	close(start)
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	w.Close()
	if finished == nil {
		t.Fatal("Finish 应返回结果")
	}
	table := fwbTable(t)
	for i := 0; i < writers; i++ {
		key := fmt.Sprintf("C|w%02d.mkv", i)
		if table[key].Reason != "并发" {
			t.Fatalf("并发登记 %s 无论早于或晚于 Finish 都必须保留最新值，got %#v", key, table[key])
		}
	}
	if table["C|scan.mkv"].Reason != "扫描" {
		t.Fatalf("扫描命中应写入，got %#v", table)
	}
	fwbAssertNoConnLeak(t)
}

// BenchmarkFWAssociations 固定 1000 部×12 集、500 次文件查找：先逐 ID 对照旧算法
// （逐文件 IsFileAssociated）与新算法（LoadAssociations 一次取索引）结果，再分开报告两者耗时。
func BenchmarkFWAssociations(b *testing.B) {
	fwbSetupDB(b)
	tx, err := DB.Begin()
	if err != nil {
		b.Fatal(err)
	}
	for a := 0; a < 1000; a++ {
		dir := fmt.Sprintf("Anime%04d", a)
		if a%10 == 0 {
			dir = fmt.Sprintf("Group\\Anime%04d", a) // 历史反斜杠目录
		}
		res, err := tx.Exec("INSERT INTO animes (title, file_path) VALUES (?, ?)", dir, dir)
		if err != nil {
			b.Fatal(err)
		}
		animeID, err := res.LastInsertId()
		if err != nil {
			b.Fatal(err)
		}
		for ep := 1; ep <= 12; ep++ {
			if _, err := tx.Exec("INSERT INTO episodes (anime_id, ep_number, file_path) VALUES (?, ?, ?)",
				animeID, ep, fmt.Sprintf("Anime%04d - %02d.mkv", a, ep)); err != nil {
				b.Fatal(err)
			}
		}
	}
	if err := tx.Commit(); err != nil {
		b.Fatal(err)
	}

	type lookup struct{ dir, name string }
	lookups := make([]lookup, 0, 500)
	for i := 0; i < 500; i++ {
		a := i * 2
		dir := fmt.Sprintf("Anime%04d", a)
		if a%10 == 0 {
			dir = fmt.Sprintf("Group/Anime%04d", a)
		}
		ep := i%12 + 1
		if i%2 == 1 {
			ep = 13 // 未关联文件
		}
		lookups = append(lookups, lookup{dir: dir, name: fmt.Sprintf("Anime%04d - %02d.mkv", a, ep)})
	}

	legacy := func() []bool {
		out := make([]bool, len(lookups))
		for i, l := range lookups {
			ok, err := IsFileAssociated(l.name, l.dir)
			if err != nil {
				b.Fatal(err)
			}
			out[i] = ok
		}
		return out
	}
	indexed := func() []bool {
		keys, err := LoadAssociations()
		if err != nil {
			b.Fatal(err)
		}
		out := make([]bool, len(lookups))
		for i, l := range lookups {
			_, out[i] = keys[NewFileKey(l.dir, l.name)]
		}
		return out
	}

	oldRes, newRes := legacy(), indexed()
	hits := 0
	for i := range lookups {
		if oldRes[i] != newRes[i] {
			b.Fatalf("第 %d 次查找 %#v 新旧算法不一致：old=%v new=%v", i, lookups[i], oldRes[i], newRes[i])
		}
		if newRes[i] {
			hits++
		}
	}
	if hits != 250 {
		b.Fatalf("命中数 = %d，want 250", hits)
	}

	b.Run("legacy-per-file", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			_ = legacy()
		}
	})
	b.Run("index", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			_ = indexed()
		}
	})
}
