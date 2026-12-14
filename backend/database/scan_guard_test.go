package database

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"path/filepath"
	"testing"

	"fan-web/models"
)

// fwaGuardFixture 临时库：番剧 Show 有第 3 集（文件已缺失，123 秒、watched=true、待同步）与第 4 集（在盘，50 秒进度）。
type fwaGuardFixture struct {
	userID int64
	anime  models.Anime
	eps    []models.Episode
	ep3    models.Episode
	ep4    models.Episode
}

func fwaNewGuardFixture(t *testing.T) fwaGuardFixture {
	t.Helper()
	if err := Init(filepath.Join(t.TempDir(), "scan-guard.db")); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		reconcileCommitHook = nil
		missingDeleteHook = nil
		if DB != nil {
			_ = DB.Close()
			DB = nil
		}
	})
	if _, err := DB.Exec(`INSERT INTO users (username, password, is_admin) VALUES (?, ?, ?)`, "fwa-user", "x", 0); err != nil {
		t.Fatal(err)
	}
	user, err := GetUserByUsername("fwa-user")
	if err != nil {
		t.Fatal(err)
	}
	anime, err := CreateAnime(&models.Anime{Title: "Show", BangumiID: 4101, EpCount: 12, FilePath: "Show"})
	if err != nil {
		t.Fatal(err)
	}
	for _, ep := range []models.Episode{
		{AnimeID: anime.ID, EpNumber: 3, Title: "三", FilePath: "03.mkv", Duration: 1400},
		{AnimeID: anime.ID, EpNumber: 4, Title: "四", FilePath: "04.mkv", Duration: 1410},
	} {
		ep := ep
		if err := CreateEpisode(&ep); err != nil {
			t.Fatal(err)
		}
	}
	eps, err := ListEpisodesByAnimeID(anime.ID)
	if err != nil || len(eps) != 2 {
		t.Fatalf("seed eps: %v %#v", err, eps)
	}
	fx := fwaGuardFixture{userID: user.ID, anime: *anime, eps: eps, ep3: findEpByPath(eps, "03.mkv"), ep4: findEpByPath(eps, "04.mkv")}
	if err := UpsertProgress(user.ID, fx.ep3.ID, 123, true); err != nil {
		t.Fatal(err)
	}
	if err := EnqueueBangumiOutbox(user.ID, fx.ep3.ID); err != nil {
		t.Fatal(err)
	}
	if err := UpsertProgress(user.ID, fx.ep4.ID, 50, false); err != nil {
		t.Fatal(err)
	}
	return fx
}

func fwaCount(t *testing.T, query string, args ...any) int {
	t.Helper()
	var n int
	if err := DB.QueryRow(query, args...).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

// ValidateEpisodePlan 与 ReconcileEpisodes 共用校验：结论一致、零写入、跳过提交钩子。
func TestFWAValidateEpisodePlanSharesChecksWithoutWrites(t *testing.T) {
	fx := fwaNewGuardFixture(t)
	hookCalls := 0
	reconcileCommitHook = func() error {
		hookCalls++
		return nil
	}

	valid := EpisodeReconcileInput{
		ExpectedAnime: fx.anime,
		Expected:      fx.eps,
		Desired:       []models.Episode{fx.ep4, {FilePath: "05.mkv", EpNumber: 5}},
		PresentFiles:  []string{"04.mkv", "05.mkv"},
		RemoveMissing: false,
	}
	if err := ValidateEpisodePlan(fx.anime.ID, valid); err != nil {
		t.Fatalf("合法计划预检应通过: %v", err)
	}
	if hookCalls != 0 {
		t.Fatalf("预检不得调用提交钩子, got %d", hookCalls)
	}
	if n := fwaCount(t, "SELECT COUNT(*) FROM episodes WHERE anime_id = ?", fx.anime.ID); n != 2 {
		t.Fatalf("预检不得写入, episodes=%d", n)
	}

	staleAnime := fx.anime
	staleAnime.EpCount = 24
	staleEps := append([]models.Episode{}, fx.eps...)
	staleEps[0].EpNumber = 9
	collide := valid
	collide.Desired = []models.Episode{fx.ep4, {FilePath: "03v2.mkv", EpNumber: 3}}
	collide.PresentFiles = []string{"03v2.mkv", "04.mkv"}

	other, err := CreateAnime(&models.Anime{Title: "Other", BangumiID: 4102, EpCount: 1, FilePath: "Show"})
	if err != nil {
		t.Fatal(err)
	}
	if err := CreateEpisode(&models.Episode{AnimeID: other.ID, EpNumber: 1, FilePath: "06.mkv"}); err != nil {
		t.Fatal(err)
	}
	cross := valid
	cross.Desired = []models.Episode{fx.ep4, {FilePath: "06.mkv", EpNumber: 6}}
	cross.PresentFiles = []string{"04.mkv", "06.mkv"}

	cases := []struct {
		name  string
		input EpisodeReconcileInput
		want  error
	}{
		{"番剧快照变化", func() EpisodeReconcileInput { in := valid; in.ExpectedAnime = staleAnime; return in }(), ErrEpisodeSnapshotChanged},
		{"剧集快照变化", func() EpisodeReconcileInput { in := valid; in.Expected = staleEps; return in }(), ErrEpisodeSnapshotChanged},
		{"新文件占用缺失旧行集号", collide, ErrEpisodeIdentityConflict},
		{"跨番认领", cross, ErrEpisodeIdentityConflict},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			vErr := ValidateEpisodePlan(fx.anime.ID, tc.input)
			if !errors.Is(vErr, tc.want) {
				t.Fatalf("预检 want %v, got %v", tc.want, vErr)
			}
			rErr := ReconcileEpisodes(fx.anime.ID, tc.input)
			if !errors.Is(rErr, tc.want) {
				t.Fatalf("提交应与预检同结论 want %v, got %v", tc.want, rErr)
			}
		})
	}
	if hookCalls != 0 {
		t.Fatalf("失败路径不得到达提交钩子, got %d", hookCalls)
	}
	if err := ValidateEpisodePlan(0, valid); err == nil {
		t.Fatal("无效番剧 ID 应报错")
	}

	// 提交：缺失旧行（第 3 集）随 RemoveMissing=false 保留，其进度与队列不受影响。
	if err := ReconcileEpisodes(fx.anime.ID, valid); err != nil {
		t.Fatal(err)
	}
	if hookCalls != 1 {
		t.Fatalf("提交应经过钩子一次, got %d", hookCalls)
	}
	after, err := ListEpisodesByAnimeID(fx.anime.ID)
	if err != nil || len(after) != 3 || findEpByPath(after, "03.mkv").ID != fx.ep3.ID {
		t.Fatalf("应保留第 3 集并新增第 5 集: %v %#v", err, after)
	}
	if p, err := GetProgress(fx.userID, fx.ep3.ID); err != nil || p.Position != 123 || !p.Watched {
		t.Fatalf("第 3 集进度应保留: %v %#v", err, p)
	}
}

// 提交钩子故障：认领事务整体回滚。
func TestFWAReconcileFaultRollsBack(t *testing.T) {
	fx := fwaNewGuardFixture(t)
	boom := errors.New("fwa boom")
	reconcileCommitHook = func() error { return boom }
	err := ReconcileEpisodes(fx.anime.ID, EpisodeReconcileInput{
		ExpectedAnime: fx.anime,
		Expected:      fx.eps,
		Desired:       []models.Episode{fx.ep4, {FilePath: "05.mkv", EpNumber: 5}},
		PresentFiles:  []string{"04.mkv", "05.mkv"},
	})
	if !errors.Is(err, boom) {
		t.Fatalf("want boom, got %v", err)
	}
	if n := fwaCount(t, "SELECT COUNT(*) FROM episodes WHERE anime_id = ?", fx.anime.ID); n != 2 {
		t.Fatalf("故障应回滚, episodes=%d", n)
	}
}

// PreviewMissing：读事务复核，只列缺失行的计数；revision 为固定字段顺序 JSON 的 SHA-256。
func TestFWAPreviewMissingCountsAndRevision(t *testing.T) {
	fx := fwaNewGuardFixture(t)
	preview, err := PreviewMissing(fx.anime, fx.eps, []int64{fx.ep3.ID})
	if err != nil {
		t.Fatal(err)
	}
	if preview.AnimeID != fx.anime.ID || len(preview.Items) != 1 {
		t.Fatalf("预览只应列第 3 集: %#v", preview)
	}
	item := preview.Items[0]
	want := MissingItem{EpisodeID: fx.ep3.ID, EpNumber: 3, FileName: "03.mkv", ProgressCount: 1, PendingCount: 1}
	if item != want {
		t.Fatalf("item=%#v want %#v", item, want)
	}

	// 按契约字段顺序独立重算摘要。
	var progressID, outboxID int64
	var updatedAt string
	if err := DB.QueryRow("SELECT id, CAST(updated_at AS TEXT) FROM watch_progress WHERE episode_id = ?", fx.ep3.ID).Scan(&progressID, &updatedAt); err != nil {
		t.Fatal(err)
	}
	if err := DB.QueryRow("SELECT id FROM bangumi_sync_outbox WHERE episode_id = ?", fx.ep3.ID).Scan(&outboxID); err != nil {
		t.Fatal(err)
	}
	payload := fmt.Sprintf(`{"anime":{"id":%d,"file_path":"Show","bangumi_id":4101,"ep_count":12},`+
		`"episodes":[{"id":%d,"anime_id":%d,"ep_number":3,"title":"三","file_path":"03.mkv","duration":1400},`+
		`{"id":%d,"anime_id":%d,"ep_number":4,"title":"四","file_path":"04.mkv","duration":1410}],`+
		`"missing":[%d],`+
		`"progress":[{"id":%d,"user_id":%d,"episode_id":%d,"position":123,"watched":true,"updated_at":"%s"}],`+
		`"queue":[{"id":%d,"user_id":%d,"episode_id":%d}]}`,
		fx.anime.ID, fx.ep3.ID, fx.anime.ID, fx.ep4.ID, fx.anime.ID, fx.ep3.ID,
		progressID, fx.userID, fx.ep3.ID, normalizeRevisionTime(updatedAt),
		outboxID, fx.userID, fx.ep3.ID)
	sum := sha256.Sum256([]byte(payload))
	if preview.Revision != hex.EncodeToString(sum[:]) {
		t.Fatalf("revision 与契约摘要不符: %s", preview.Revision)
	}

	again, err := PreviewMissing(fx.anime, fx.eps, []int64{fx.ep3.ID})
	if err != nil || again.Revision != preview.Revision {
		t.Fatalf("同一状态 revision 应稳定: %v %s", err, again.Revision)
	}
	// 非缺失集的进度变化不影响摘要；缺失集进度变化则改变摘要。
	if err := UpsertProgress(fx.userID, fx.ep4.ID, 60, false); err != nil {
		t.Fatal(err)
	}
	if p, _ := PreviewMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}); p.Revision != preview.Revision {
		t.Fatalf("非缺失集进度不应影响摘要")
	}
	if err := UpsertProgress(fx.userID, fx.ep3.ID, 200, true); err != nil {
		t.Fatal(err)
	}
	if p, _ := PreviewMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}); p.Revision == preview.Revision {
		t.Fatalf("缺失集进度变化应改变摘要")
	}

	emptyPreview, err := PreviewMissing(fx.anime, fx.eps, nil)
	if err != nil || emptyPreview.Items == nil || len(emptyPreview.Items) != 0 || emptyPreview.Revision == "" {
		t.Fatalf("无缺失应为空预览: %v %#v", err, emptyPreview)
	}

	staleEps := []models.Episode{fx.ep4}
	if _, err := PreviewMissing(fx.anime, staleEps, []int64{}); !errors.Is(err, ErrEpisodeSnapshotChanged) {
		t.Fatalf("剧集快照不一致应 ErrEpisodeSnapshotChanged, got %v", err)
	}
	for name, missing := range map[string][]int64{"非本番 ID": {999999}, "重复 ID": {fx.ep3.ID, fx.ep3.ID}, "非正 ID": {0}} {
		if _, err := PreviewMissing(fx.anime, fx.eps, missing); err == nil || errors.Is(err, ErrEpisodeSnapshotChanged) {
			t.Fatalf("%s 应为参数错误, got %v", name, err)
		}
	}
}

// DeleteMissing：摘要一致才删，级联进度与队列；重放冲突不二次删除。
func TestFWADeleteMissingCascadeAndReplay(t *testing.T) {
	fx := fwaNewGuardFixture(t)
	preview, err := PreviewMissing(fx.anime, fx.eps, []int64{fx.ep3.ID})
	if err != nil {
		t.Fatal(err)
	}
	n, err := DeleteMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}, preview.Revision)
	if err != nil || n != 1 {
		t.Fatalf("应删除 1 行: n=%d err=%v", n, err)
	}
	if c := fwaCount(t, "SELECT COUNT(*) FROM episodes WHERE id = ?", fx.ep3.ID); c != 0 {
		t.Fatalf("第 3 集应删除")
	}
	if c := fwaCount(t, "SELECT COUNT(*) FROM watch_progress WHERE episode_id = ?", fx.ep3.ID); c != 0 {
		t.Fatalf("第 3 集进度应级联删除")
	}
	if c := fwaCount(t, "SELECT COUNT(*) FROM bangumi_sync_outbox WHERE episode_id = ?", fx.ep3.ID); c != 0 {
		t.Fatalf("第 3 集同步队列应级联删除")
	}
	if p, err := GetProgress(fx.userID, fx.ep4.ID); err != nil || p.Position != 50 {
		t.Fatalf("第 4 集及进度应保留: %v %#v", err, p)
	}

	n, err = DeleteMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}, preview.Revision)
	if !errors.Is(err, ErrEpisodeSnapshotChanged) || n != 0 {
		t.Fatalf("重放应冲突且零删除: n=%d err=%v", n, err)
	}
	if c := fwaCount(t, "SELECT COUNT(*) FROM episodes WHERE anime_id = ?", fx.anime.ID); c != 1 {
		t.Fatalf("重放不得二次删除, episodes=%d", c)
	}
}

// DeleteMissing：确认前进度/队列/元数据变化或 revision 不符 → 冲突零删除；故障整批回滚。
func TestFWADeleteMissingConflictAndFaultZeroDelete(t *testing.T) {
	fx := fwaNewGuardFixture(t)
	preview, err := PreviewMissing(fx.anime, fx.eps, []int64{fx.ep3.ID})
	if err != nil {
		t.Fatal(err)
	}
	assertIntact := func(label string) {
		t.Helper()
		if c := fwaCount(t, "SELECT COUNT(*) FROM episodes WHERE anime_id = ?", fx.anime.ID); c != 2 {
			t.Fatalf("%s: 不得删除任何剧集, episodes=%d", label, c)
		}
		if c := fwaCount(t, "SELECT COUNT(*) FROM watch_progress WHERE episode_id = ?", fx.ep3.ID); c != 1 {
			t.Fatalf("%s: 进度不得删除", label)
		}
	}

	if n, err := DeleteMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}, "deadbeef"); !errors.Is(err, ErrEpisodeSnapshotChanged) || n != 0 {
		t.Fatalf("revision 不符应冲突: n=%d err=%v", n, err)
	}
	assertIntact("revision 不符")

	boom := errors.New("fwa delete boom")
	missingDeleteHook = func() error { return boom }
	if n, err := DeleteMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}, preview.Revision); !errors.Is(err, boom) || n != 0 {
		t.Fatalf("故障应回滚: n=%d err=%v", n, err)
	}
	missingDeleteHook = nil
	assertIntact("故障回滚")

	if err := UpsertProgress(fx.userID, fx.ep3.ID, 150, true); err != nil {
		t.Fatal(err)
	}
	if n, err := DeleteMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}, preview.Revision); !errors.Is(err, ErrEpisodeSnapshotChanged) || n != 0 {
		t.Fatalf("确认前进度变化应冲突: n=%d err=%v", n, err)
	}
	assertIntact("进度变化")

	fresh, err := PreviewMissing(fx.anime, fx.eps, []int64{fx.ep3.ID})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec("DELETE FROM bangumi_sync_outbox WHERE episode_id = ?", fx.ep3.ID); err != nil {
		t.Fatal(err)
	}
	if n, err := DeleteMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}, fresh.Revision); !errors.Is(err, ErrEpisodeSnapshotChanged) || n != 0 {
		t.Fatalf("确认前队列变化应冲突: n=%d err=%v", n, err)
	}
	assertIntact("队列变化")

	fresh, err = PreviewMissing(fx.anime, fx.eps, []int64{fx.ep3.ID})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := DB.Exec("UPDATE animes SET ep_count = 24 WHERE id = ?", fx.anime.ID); err != nil {
		t.Fatal(err)
	}
	if n, err := DeleteMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}, fresh.Revision); !errors.Is(err, ErrEpisodeSnapshotChanged) || n != 0 {
		t.Fatalf("番剧元数据变化应冲突: n=%d err=%v", n, err)
	}
	assertIntact("元数据变化")

	if _, err := DeleteMissing(fx.anime, fx.eps, nil, fresh.Revision); err == nil {
		t.Fatal("空缺失列表应拒绝")
	}
	if _, err := DeleteMissing(fx.anime, fx.eps, []int64{fx.ep3.ID}, ""); err == nil {
		t.Fatal("空 revision 应拒绝")
	}
	assertIntact("参数非法")
}
