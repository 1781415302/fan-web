package services

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"fan-web/models"
)

// fwaScopeFixture Opt Show 目录：第 3 集旧行文件已缺失、第 4 集在盘（库内集号故意存成 7），
// 另有一个未选中的同号可改名文件（03 720p）与一个本次选中的新文件（05）。
type fwaScopeFixture struct {
	sc       *ScannerService
	anime    models.Anime
	existing []models.Episode
	old03    string
	f03alt   string
	f04      string
	f05      string
}

func fwaNewScopeFixture(t *testing.T) fwaScopeFixture {
	t.Helper()
	root := t.TempDir()
	dir := "fwa-scope"
	fx := fwaScopeFixture{
		old03:  "[Group] Opt Show - 03 [1080p].mkv",
		f03alt: "[Group] Opt Show - 03 [720p].mkv",
		f04:    "[Group] Opt Show - 04 [1080p].mkv",
		f05:    "[Group] Opt Show - 05 [1080p].mkv",
	}
	writeScanVideos(t, filepath.Join(root, dir), fx.f03alt, fx.f04, fx.f05)

	f := newFakeSessionProvider()
	putOptShowProvider(f, 7401, 12)
	withScanSession(t, f)
	withFileAssociated(t, func(string, string) (bool, error) { return false, nil })

	fx.sc = newV2Scanner(t, root)
	fx.anime = models.Anime{ID: 5, Title: "Opt Show", TitleCn: "选项番", BangumiID: 7401, EpCount: 12, FilePath: dir}
	fx.existing = []models.Episode{
		{ID: 33, AnimeID: 5, EpNumber: 3, Title: "旧三", FilePath: fx.old03, Duration: 1400},
		{ID: 34, AnimeID: 5, EpNumber: 7, Title: "旧四", FilePath: fx.f04, Duration: 1410},
	}
	return fx
}

// 限定导入：旧行原值保留（不 correctKept）、不推断改名、未选文件不进入 Desired，只解释指定的新文件。
func TestFWAScopedImportKeepsOldRowsAndSkipsRename(t *testing.T) {
	fx := fwaNewScopeFixture(t)

	// 对照：普通模式会把 03 720p 证明为第 3 集的改名，并把第 4 集更正为 4。
	normal, err := fx.sc.ScanForAnime(fx.anime, fx.existing, nil, WithOnlyFiles([]string{fx.f05}))
	if err != nil {
		t.Fatal(err)
	}
	if len(normal.Renames) != 1 || normal.Renames[0].EpisodeID != 33 || normal.Renames[0].To != fx.f03alt {
		t.Fatalf("前置：普通模式应证明改名 03→720p, got %#v", normal.Renames)
	}
	if got := desiredByPath(normal.Desired)[fx.f04]; got.EpNumber != 4 {
		t.Fatalf("前置：普通模式应更正第 4 集编号, got %#v", got)
	}

	inv, err := fx.sc.ScanForAnime(fx.anime, fx.existing, nil, WithScopedImport(), WithOnlyFiles([]string{fx.f05}))
	if err != nil {
		t.Fatal(err)
	}
	if len(inv.Renames) != 0 {
		t.Fatalf("限定导入不得推断改名: %#v", inv.Renames)
	}
	got := desiredByPath(inv.Desired)
	if len(inv.Desired) != 2 {
		t.Fatalf("Desired 应只含在盘旧行与指定新文件: %#v", inv.Desired)
	}
	if ep, ok := got[fx.f04]; !ok || !reflect.DeepEqual(ep, fx.existing[1]) {
		t.Fatalf("在盘旧行应原值保留（集号仍为 7）: %#v", ep)
	}
	if ep, ok := got[fx.f05]; !ok || ep.ID != 0 || ep.EpNumber != 5 {
		t.Fatalf("指定新文件应为新行第 5 集: %#v", inv.Desired)
	}
	if _, ok := got[fx.f03alt]; ok {
		t.Fatalf("未选中的可改名文件不得被认领: %#v", inv.Desired)
	}
	if _, ok := got[fx.old03]; ok {
		t.Fatalf("缺失旧行不得补进 Desired: %#v", inv.Desired)
	}
	if !reflect.DeepEqual(inv.PresentFiles, []string{fx.f03alt, fx.f04, fx.f05}) {
		t.Fatalf("PresentFiles 应为完整目录: %v", inv.PresentFiles)
	}
}

// 限定导入：缺失旧行的集号仍占用，新绑定撞号 → ErrMatchReviewRequired。
func TestFWAScopedImportMissingNumberCollisionReview(t *testing.T) {
	fx := fwaNewScopeFixture(t)
	_, err := fx.sc.ScanForAnime(fx.anime, fx.existing, nil, WithScopedImport(), WithOnlyFiles([]string{fx.f03alt}))
	if !errors.Is(err, ErrMatchReviewRequired) {
		t.Fatalf("与缺失旧行同号应 review, got %v", err)
	}
}

// 限定导入必须给出非空文件集：空集合不得退化为“不限定”。
func TestFWAScopedImportRequiresOnlyFiles(t *testing.T) {
	fx := fwaNewScopeFixture(t)
	for _, opts := range [][]ScanOption{
		{WithScopedImport()},
		{WithScopedImport(), WithOnlyFiles(nil)},
		{WithScopedImport(), WithOnlyFiles([]string{})},
	} {
		inv, err := fx.sc.ScanForAnime(fx.anime, fx.existing, nil, opts...)
		if !errors.Is(err, ErrMatchReviewRequired) {
			t.Fatalf("缺少指定文件应 review, got err=%v inv=%#v", err, inv)
		}
		if len(inv.Desired) != 0 {
			t.Fatalf("错误时不得返回 Desired: %#v", inv.Desired)
		}
	}
}

// 限定导入不因未选文件的改名身份证据阻断（普通模式会因同号无法证明作品身份而 review）。
func TestFWAScopedImportIgnoresUnselectedEvidence(t *testing.T) {
	root := t.TempDir()
	dir := "fwa-evidence"
	old03 := "[Group] Opt Show - 03 [1080p].mkv"
	foreign := "[Other] Totally Different Work - 03 [1080p].mkv"
	f05 := "[Group] Opt Show - 05 [1080p].mkv"
	writeScanVideos(t, filepath.Join(root, dir), foreign, f05)
	f := newFakeSessionProvider()
	putOptShowProvider(f, 7402, 12)
	withScanSession(t, f)
	withFileAssociated(t, func(string, string) (bool, error) { return false, nil })
	sc := newV2Scanner(t, root)
	anime := models.Anime{ID: 6, Title: "Opt Show", TitleCn: "选项番", BangumiID: 7402, EpCount: 12, FilePath: dir}
	existing := []models.Episode{{ID: 61, AnimeID: 6, EpNumber: 3, FilePath: old03}}

	if _, err := sc.ScanForAnime(anime, existing, nil, WithOnlyFiles([]string{f05})); !errors.Is(err, ErrMatchReviewRequired) {
		t.Fatalf("前置：普通模式应因同号身份无法证明而 review, got %v", err)
	}
	inv, err := sc.ScanForAnime(anime, existing, nil, WithScopedImport(), WithOnlyFiles([]string{f05}))
	if err != nil {
		t.Fatalf("限定导入不应被未选文件阻断: %v", err)
	}
	got := desiredByPath(inv.Desired)
	if len(inv.Desired) != 1 || got[f05].EpNumber != 5 {
		t.Fatalf("只应解释指定的新文件: %#v", inv.Desired)
	}
}

// WithScanContext：上下文只用于本次 openMatchingSession；已取消 → ErrMatchUpstream；nil 兼容 Background。
func TestFWAScanContextForSession(t *testing.T) {
	fx := fwaNewScopeFixture(t)
	f := newFakeSessionProvider()
	putOptShowProvider(f, 7401, 12)
	var captured []context.Context
	prev := scanSessionHook
	scanSessionHook = func(ctx context.Context, rt *MatchingRuntime) *MatchingSession {
		captured = append(captured, ctx)
		return newMatchingSessionForTest(ctx, rt, f)
	}
	t.Cleanup(func() { scanSessionHook = prev })

	type ctxKey struct{}
	ctx := context.WithValue(context.Background(), ctxKey{}, "fwa")
	if _, err := fx.sc.ScanForAnime(fx.anime, fx.existing, nil, WithScanContext(ctx), WithScopedImport(), WithOnlyFiles([]string{fx.f05})); err != nil {
		t.Fatal(err)
	}
	if len(captured) != 1 || captured[0].Value(ctxKey{}) != "fwa" {
		t.Fatalf("会话应使用传入的上下文: %#v", captured)
	}

	captured = nil
	if _, err := fx.sc.ScanForAnime(fx.anime, fx.existing, nil, WithScanContext(nil), WithScopedImport(), WithOnlyFiles([]string{fx.f05})); err != nil {
		t.Fatal(err)
	}
	if len(captured) != 1 || captured[0] == nil {
		t.Fatalf("nil 上下文应兼容为 Background: %#v", captured)
	}

	canceled, cancel := context.WithCancel(context.Background())
	cancel()
	captured = nil
	inv, err := fx.sc.ScanForAnime(fx.anime, fx.existing, nil, WithScanContext(canceled), WithScopedImport(), WithOnlyFiles([]string{fx.f05}))
	if !errors.Is(err, ErrMatchUpstream) || len(inv.Desired) != 0 {
		t.Fatalf("已取消上下文应 ErrMatchUpstream, got err=%v inv=%#v", err, inv)
	}
	if len(captured) != 0 {
		t.Fatalf("已取消时不应再打开会话: %#v", captured)
	}
}

// PresentVideoFiles 薄包装 listPresentVideoFiles：完整排序，排除非视频、目录与符号链接。
func TestFWAPresentVideoFilesSorted(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "fwa-present")
	writeScanVideos(t, dir, "b.mkv", "a.mp4", "note.txt")
	if err := os.Mkdir(filepath.Join(dir, "sub.mkv"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(dir, "a.mp4"), filepath.Join(dir, "link.mkv")); err != nil {
		t.Fatal(err)
	}
	sc := NewScannerService(root)
	got, err := sc.PresentVideoFiles("fwa-present")
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, []string{"a.mp4", "b.mkv"}) {
		t.Fatalf("PresentVideoFiles=%v", got)
	}
	empty, err := sc.PresentVideoFiles("fwa-present/sub.mkv")
	if err != nil || empty == nil || len(empty) != 0 {
		t.Fatalf("空目录应返回空切片: %v %#v", err, empty)
	}
	if _, err := sc.PresentVideoFiles("../outside"); err == nil {
		t.Fatal("越界目录应报错")
	}
}

// MissingFiles：仅明确不存在的列缺失（升序）；符号链接、无效旧名、非普通文件、目录不可读、
// 无任何仍存在的已绑定视频均拒绝；无剧集直接空。
func TestFWAMissingFilesClassifies(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "fwa-missing")
	writeScanVideos(t, dir, "04.mkv", "real.mkv")
	if err := os.Mkdir(filepath.Join(dir, "folder.mkv"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(dir, "real.mkv"), filepath.Join(dir, "link.mkv")); err != nil {
		t.Fatal(err)
	}
	sc := NewScannerService(root)
	ep := func(id int64, name string) models.Episode {
		return models.Episode{ID: id, EpNumber: int(id), FilePath: name}
	}

	got, err := sc.MissingFiles("fwa-missing", []models.Episode{ep(9, "09.mkv"), ep(4, "04.mkv"), ep(3, "03.mkv")})
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, []int64{3, 9}) {
		t.Fatalf("缺失 ID 应升序 [3 9], got %v", got)
	}

	empty, err := sc.MissingFiles("does-not-exist", nil)
	if err != nil || empty == nil || len(empty) != 0 {
		t.Fatalf("无剧集应直接空预览: %v %#v", err, empty)
	}

	rejects := map[string][]models.Episode{
		"符号链接":       {ep(4, "04.mkv"), ep(5, "link.mkv")},
		"无效旧名":       {ep(4, "04.mkv"), ep(5, "../04.mkv")},
		"反斜杠旧名":      {ep(4, "04.mkv"), ep(5, "a\\b.mkv")},
		"空旧名":        {ep(4, "04.mkv"), ep(5, "")},
		"非普通文件":      {ep(4, "04.mkv"), ep(5, "folder.mkv")},
		"无仍存在的已绑定视频": {ep(3, "03.mkv"), ep(9, "09.mkv")},
	}
	for name, eps := range rejects {
		if got, err := sc.MissingFiles("fwa-missing", eps); err == nil || got != nil {
			t.Fatalf("%s 应拒绝, got %v err=%v", name, got, err)
		}
	}
	if _, err := sc.MissingFiles("no-such-dir", []models.Episode{ep(4, "04.mkv")}); err == nil {
		t.Fatal("目录不存在应拒绝")
	}

	// 目录不可读（权限失败）：root 下权限位不生效，此时以实际可读性为准断言。
	if err := os.Chmod(dir, 0o300); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0o755) })
	_, readErr := os.ReadDir(dir)
	got, err = sc.MissingFiles("fwa-missing", []models.Episode{ep(4, "04.mkv"), ep(3, "03.mkv")})
	if readErr != nil && (err == nil || got != nil) {
		t.Fatalf("目录不可读应拒绝, got %v err=%v", got, err)
	}
	if readErr == nil && (err != nil || !reflect.DeepEqual(got, []int64{3})) {
		t.Fatalf("目录可读时应正常复核, got %v err=%v", got, err)
	}
}
