package handlers

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"

	"fan-web/database"
	"fan-web/middleware"
	"fan-web/models"
	"fan-web/services"
	"fan-web/utils"
)

// fwaLibrary 临时盘 + 真实 SQLite：Confirm Show 已有第 3 集（磁盘文件缺失，123 秒、watched=true、待同步）与第 4 集（在盘）。
type fwaLibrary struct {
	root    string
	relDir  string
	handler *AnimeHandler
	anime   *models.Anime
	ep3     models.Episode
	ep4     models.Episode
	userID  int64
}

const (
	fwaF03    = "[Group] Confirm Show - 03 [1080p].mkv"
	fwaF03Alt = "[Group] Confirm Show - 03 [720p].mkv"
	fwaF04    = "[Group] Confirm Show - 04 [1080p].mkv"
	fwaF05    = "[Group] Confirm Show - 05 [1080p].mkv"
)

func fwaSeedLibrary(t *testing.T, bangumiID int, diskFiles ...string) fwaLibrary {
	t.Helper()
	root := t.TempDir()
	lib := fwaLibrary{root: root, relDir: "fwa-lib"}
	writeVideos(t, filepath.Join(root, lib.relDir), diskFiles...)
	lib.handler = setupScanHandlerV2(t, root, confirmShowSeed(bangumiID))
	anime, err := database.CreateAnime(&models.Anime{Title: "Confirm Show", TitleCn: "确认番", BangumiID: bangumiID, EpCount: 12, FilePath: lib.relDir})
	if err != nil {
		t.Fatal(err)
	}
	lib.anime = anime
	for _, ep := range []models.Episode{
		{AnimeID: anime.ID, EpNumber: 3, Title: "三", FilePath: fwaF03, Duration: 1400},
		{AnimeID: anime.ID, EpNumber: 4, Title: "四", FilePath: fwaF04, Duration: 1410},
	} {
		ep := ep
		if err := database.CreateEpisode(&ep); err != nil {
			t.Fatal(err)
		}
	}
	eps, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil || len(eps) != 2 {
		t.Fatalf("seed: %v %#v", err, eps)
	}
	lib.ep3, lib.ep4 = eps[0], eps[1]
	if err := database.DB.QueryRow("SELECT id FROM users LIMIT 1").Scan(&lib.userID); err != nil {
		t.Fatal(err)
	}
	if err := database.UpsertProgress(lib.userID, lib.ep3.ID, 123, true); err != nil {
		t.Fatal(err)
	}
	if err := database.EnqueueBangumiOutbox(lib.userID, lib.ep3.ID); err != nil {
		t.Fatal(err)
	}
	return lib
}

func (lib fwaLibrary) episodes(t *testing.T) []models.Episode {
	t.Helper()
	eps, err := database.ListEpisodesByAnimeID(lib.anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	return eps
}

// assertEp3Intact 第 3 集整行、123 秒 watched=true 进度与待同步队列全部保留。
func (lib fwaLibrary) assertEp3Intact(t *testing.T) {
	t.Helper()
	var got *models.Episode
	for _, ep := range lib.episodes(t) {
		if ep.ID == lib.ep3.ID {
			ep := ep
			got = &ep
		}
	}
	if got == nil || *got != lib.ep3 {
		t.Fatalf("第 3 集应原值保留: want %#v got %#v", lib.ep3, got)
	}
	p, err := database.GetProgress(lib.userID, lib.ep3.ID)
	if err != nil || p.Position != 123 || !p.Watched {
		t.Fatalf("第 3 集进度应保留 123 秒 watched: %v %#v", err, p)
	}
	var pending int
	if err := database.DB.QueryRow("SELECT COUNT(*) FROM bangumi_sync_outbox WHERE episode_id = ?", lib.ep3.ID).Scan(&pending); err != nil || pending != 1 {
		t.Fatalf("第 3 集待同步应保留: %v %d", err, pending)
	}
}

type fwaScanBody struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
	Data    struct {
		Scanned  int              `json:"scanned"`
		Episodes []models.Episode `json:"episodes"`
	} `json:"data"`
}

func fwaScan(t *testing.T, handler *AnimeHandler, animeID int64) fwaScanBody {
	t.Helper()
	_, raw := postAnimeScan(t, handler, animeID)
	var body fwaScanBody
	if err := json.Unmarshal([]byte(raw), &body); err != nil {
		t.Fatalf("decode %s: %v", raw, err)
	}
	return body
}

func fwaInboxNames(t *testing.T) map[string]bool {
	t.Helper()
	items, _, err := database.ListUnidentified(1, 100)
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]bool{}
	for _, it := range items {
		out[it.FilePath+"/"+it.FileName] = true
	}
	return out
}

// 单番 v2：部分缺失靠 RemoveMissing=false 保留并计入返回；空目录保护不提交、不清收件箱；同号新文件无改名证明拒绝。
func TestFWAScanKeepsMissingAndGuardsEmptyDir(t *testing.T) {
	lib := fwaSeedLibrary(t, 8701, fwaF04)
	if err := database.ReplaceUnidentified([]models.UnidentifiedFile{
		{FilePath: lib.relDir, FileName: fwaF04, Reason: "待确认", Candidates: []models.MatchCandidate{}},
	}); err != nil {
		t.Fatal(err)
	}

	body := fwaScan(t, lib.handler, lib.anime.ID)
	if body.Code != utils.CodeSuccess || body.Data.Scanned != 2 || len(body.Data.Episodes) != 2 {
		t.Fatalf("磁盘只有第 4 集，重扫仍应返回 2 集: %#v", body)
	}
	lib.assertEp3Intact(t)
	if fwaInboxNames(t)[lib.relDir+"/"+fwaF04] {
		t.Fatalf("本次确认的第 4 集应清出收件箱")
	}

	// 空目录：已有剧集 → 9999 保护文案，零写入、不清收件箱。
	if err := database.ReplaceUnidentified([]models.UnidentifiedFile{
		{FilePath: lib.relDir, FileName: "ghost.mkv", Reason: "待确认", Candidates: []models.MatchCandidate{}},
	}); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(lib.root, lib.relDir, fwaF04)); err != nil {
		t.Fatal(err)
	}
	empty := fwaScan(t, lib.handler, lib.anime.ID)
	if empty.Code != utils.CodeInternal || empty.Message != "未扫描到有效视频，已保留原有剧集" {
		t.Fatalf("空目录应 9999 保护, got %#v", empty)
	}
	if eps := lib.episodes(t); len(eps) != 2 {
		t.Fatalf("空目录不得删除剧集: %#v", eps)
	}
	lib.assertEp3Intact(t)
	if !fwaInboxNames(t)[lib.relDir+"/ghost.mkv"] {
		t.Fatalf("空目录保护不得清收件箱")
	}

	// 同号新文件（他作品，无法证明改名）→ 拒绝，零写入。
	writeVideos(t, filepath.Join(lib.root, lib.relDir), fwaF04, "[Other] Different Work - 03 [1080p].mkv")
	rejected := fwaScan(t, lib.handler, lib.anime.ID)
	if rejected.Code == utils.CodeSuccess || !strings.Contains(rejected.Message, "未写入") {
		t.Fatalf("同号新文件无改名证明应拒绝: %#v", rejected)
	}
	if eps := lib.episodes(t); len(eps) != 2 {
		t.Fatalf("拒绝时零写入: %#v", eps)
	}
	lib.assertEp3Intact(t)
}

// Confirm 限定导入：只新增选中的第 5 集；未选的同号可改名文件不认领、不改名、不清收件箱；
// 与缺失第 3 集撞号 → review_required；已归属同目标仍在盘 → 原成功结构（无 status）。
func TestFWAConfirmScopedOnlySelected(t *testing.T) {
	lib := fwaSeedLibrary(t, 8702, fwaF03Alt, fwaF04, fwaF05)
	if err := database.ReplaceUnidentified([]models.UnidentifiedFile{
		{FilePath: lib.relDir, FileName: fwaF03Alt, Reason: "待确认", Candidates: []models.MatchCandidate{}},
		{FilePath: lib.relDir, FileName: fwaF05, Reason: "待确认", Candidates: []models.MatchCandidate{}},
	}); err != nil {
		t.Fatal(err)
	}

	data := decodeConfirmSuccess(t, postConfirm(t, lib.handler, confirmInboxRequest{
		BangumiID: 8702, FilePath: lib.relDir, FileNames: []string{fwaF05},
	}))
	if data.Created || data.Scanned != 3 || len(data.Episodes) != 3 {
		t.Fatalf("应只新增第 5 集并返回含保留项的 3 集: %#v", data)
	}
	byPath := map[string]models.Episode{}
	for _, ep := range lib.episodes(t) {
		byPath[ep.FilePath] = ep
	}
	if byPath[fwaF05].EpNumber != 5 || byPath[fwaF04] != lib.ep4 {
		t.Fatalf("第 5 集应入库、第 4 集原值保留: %#v", byPath)
	}
	if _, ok := byPath[fwaF03Alt]; ok {
		t.Fatalf("未选中的可改名文件不得被认领: %#v", byPath)
	}
	lib.assertEp3Intact(t)
	inbox := fwaInboxNames(t)
	if inbox[lib.relDir+"/"+fwaF05] || !inbox[lib.relDir+"/"+fwaF03Alt] {
		t.Fatalf("只清本次确认的文件名: %#v", inbox)
	}

	// 选中与缺失第 3 集同号的文件 → review_required，零写入。
	resp := postConfirm(t, lib.handler, confirmInboxRequest{BangumiID: 8702, FilePath: lib.relDir, FileNames: []string{fwaF03Alt}})
	if errData := decodeConfirmError(t, resp); resp.Code != utils.CodeInternal || errData.Reason != confirmReasonReviewRequired {
		t.Fatalf("撞号应 review_required: code=%d %#v", resp.Code, errData)
	}
	if eps := lib.episodes(t); len(eps) != 3 {
		t.Fatalf("撞号零写入: %#v", eps)
	}
	lib.assertEp3Intact(t)

	// 已归属同目标且仍在盘：原成功结构，绝不返回 status。
	again := postConfirm(t, lib.handler, confirmInboxRequest{BangumiID: 8702, FilePath: lib.relDir, FileNames: []string{fwaF04, fwaF05}})
	ok := decodeConfirmSuccess(t, again)
	if ok.Created || ok.Scanned != 3 || ok.Anime.ID != lib.anime.ID {
		t.Fatalf("已归属应幂等成功: %#v", ok)
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(again.Data, &raw); err != nil {
		t.Fatal(err)
	}
	if _, has := raw["status"]; has {
		t.Fatalf("Confirm 不得返回 status: %s", again.Data)
	}
}

// Confirm 缺文件优先 no_match：file_names 仅列按请求顺序去重的缺失名，新建番回滚、收件箱不动。
func TestFWAConfirmMissingFilesNoMatchFirst(t *testing.T) {
	root := t.TempDir()
	relDir := "fwa-new"
	f01 := "[Group] Confirm Show - 01 [1080p].mkv"
	writeVideos(t, filepath.Join(root, relDir), f01)
	handler := setupScanHandlerV2(t, root, confirmShowSeed(8703))
	resp := postConfirm(t, handler, confirmInboxRequest{
		BangumiID: 8703, FilePath: relDir, FileNames: []string{"ghost-b.mkv", f01, "ghost-a.mkv", "ghost-b.mkv"},
	})
	data := decodeConfirmError(t, resp)
	if resp.Code != utils.CodeInternal || data.Reason != confirmReasonNoMatch ||
		data.Message != "这些文件未能归入该条目：ghost-b.mkv、ghost-a.mkv" ||
		len(data.FileNames) != 2 || data.FileNames[0] != "ghost-b.mkv" || data.FileNames[1] != "ghost-a.mkv" {
		t.Fatalf("缺文件应 no_match 且只列缺失名: code=%d %#v", resp.Code, data)
	}
	if c := countAssistTables(t); c.animes != 0 || c.episodes != 0 {
		t.Fatalf("新建番应回滚: %#v", c)
	}
}

// Assist 预览与提交对同数据得相同可提交性结论；预览 bindings 只含本次目标文件，绝不混入旧集。
func TestFWAAssistPreviewMatchesCommit(t *testing.T) {
	f06a := "[Group] Confirm Show - 06 [A].mkv"
	f06b := "[Group] Confirm Show - 06 [B].mkv"
	lib := fwaSeedLibrary(t, 8704, fwaF03Alt, fwaF04, fwaF05, f06a, f06b)
	before := countAssistTables(t)

	preview := decodeAssistSuccess(t, postAssist(t, lib.handler, models.AssistMatchRequest{
		FilePath: lib.relDir, FileNames: []string{fwaF05}, BangumiID: 8704, AutoCommit: boolPtr(false),
	}))
	if preview.Status != "matched" || len(preview.Bindings) != 1 || preview.Bindings[0] != (models.AssistMatchBinding{FileName: fwaF05, EpNumber: 5}) {
		t.Fatalf("预览只应给出第 5 集绑定: %#v", preview)
	}
	if c := countAssistTables(t); c != before {
		t.Fatalf("预览零业务写: before=%#v after=%#v", before, c)
	}

	for name, files := range map[string][]string{
		"同号双版本":    {f06a, f06b},
		"与缺失第3集撞号": {fwaF03Alt},
	} {
		pv := decodeAssistSuccess(t, postAssist(t, lib.handler, models.AssistMatchRequest{
			FilePath: lib.relDir, FileNames: files, BangumiID: 8704, AutoCommit: boolPtr(false),
		}))
		cm := decodeAssistSuccess(t, postAssist(t, lib.handler, models.AssistMatchRequest{
			FilePath: lib.relDir, FileNames: files, BangumiID: 8704,
		}))
		if pv.Status != "review_required" || cm.Status != "review_required" {
			t.Fatalf("%s: 预览与提交都应 review_required (code=0): preview=%#v commit=%#v", name, pv, cm)
		}
		if c := countAssistTables(t); c != before {
			t.Fatalf("%s: 零写入 before=%#v after=%#v", name, before, c)
		}
	}
	lib.assertEp3Intact(t)

	committed := decodeAssistSuccess(t, postAssist(t, lib.handler, models.AssistMatchRequest{
		FilePath: lib.relDir, FileNames: []string{fwaF05}, BangumiID: 8704,
	}))
	if committed.Status != "committed" || committed.Scanned != 3 || committed.Created {
		t.Fatalf("提交应与预览一致入库第 5 集: %#v", committed)
	}
	lib.assertEp3Intact(t)
}

// 新目标预览（ID 与 title_hint 两路径）：虚拟番剧只在内存，零写库；bindings 来自最终计划。
func TestFWAAssistPreviewNewTargetZeroWrite(t *testing.T) {
	root := t.TempDir()
	relDir := "Confirm Show"
	f01 := "[Group] Confirm Show - 01 [1080p].mkv"
	f02 := "[Group] Confirm Show - 02 [1080p].mkv"
	writeVideos(t, filepath.Join(root, relDir), f01, f02)
	handler := setupScanHandlerV2(t, root, confirmShowSeed(8705))

	for _, req := range []models.AssistMatchRequest{
		{FilePath: relDir, BangumiID: 8705, AutoCommit: boolPtr(false)},
		{FilePath: relDir, TitleHint: "Confirm Show", AutoCommit: boolPtr(false)},
	} {
		data := decodeAssistSuccess(t, postAssist(t, handler, req))
		if data.Status != "matched" || len(data.Bindings) != 2 ||
			data.Bindings[0] != (models.AssistMatchBinding{FileName: f01, EpNumber: 1}) ||
			data.Bindings[1] != (models.AssistMatchBinding{FileName: f02, EpNumber: 2}) {
			t.Fatalf("新目标预览应 matched 且绑定 01/02: req=%#v data=%#v", req, data)
		}
		if c := countAssistTables(t); c != (assistTableCounts{}) {
			t.Fatalf("新目标预览零写库: %#v", c)
		}
	}

	// planInbox 对 ID=0 单独构建临时清单：不建档、不进入事务。
	plan, fail := handler.planInbox(inboxCommitRequest{
		Context: context.Background(), BangumiID: 8705, Dir: relDir, FileNames: []string{f02}, TrustedTarget: true,
	}, &models.Anime{Title: "Confirm Show", BangumiID: 8705, EpCount: 12, FilePath: relDir})
	if fail != nil {
		t.Fatalf("虚拟新番计划失败: %#v", fail)
	}
	if plan.animeID != 0 || len(plan.existing) != 0 || len(plan.inv.Desired) != 1 || plan.inv.Desired[0].FilePath != f02 || plan.inv.Desired[0].EpNumber != 2 {
		t.Fatalf("虚拟新番计划不符: %#v", plan)
	}
	if c := countAssistTables(t); c != (assistTableCounts{}) {
		t.Fatalf("planInbox 零写库: %#v", c)
	}
}

// 跨目录：目标已绑定另一目录 → 预览与提交都 9999 dir_mismatch，零写入。
func TestFWAAssistPreviewDirMismatch(t *testing.T) {
	root := t.TempDir()
	writeVideos(t, filepath.Join(root, "dir-b"), "[Group] Confirm Show - 01 [1080p].mkv")
	handler := setupScanHandlerV2(t, root, confirmShowSeed(8706))
	if _, err := database.CreateAnime(&models.Anime{Title: "Confirm Show", BangumiID: 8706, EpCount: 12, FilePath: "dir-a"}); err != nil {
		t.Fatal(err)
	}
	for _, auto := range []*bool{boolPtr(false), nil} {
		resp := postAssist(t, handler, models.AssistMatchRequest{FilePath: "dir-b", BangumiID: 8706, AutoCommit: auto})
		data := decodeConfirmError(t, resp)
		if resp.Code != utils.CodeInternal || data.Reason != confirmReasonDirMismatch {
			t.Fatalf("应 9999 dir_mismatch: auto=%v code=%d %#v", auto, resp.Code, data)
		}
	}
	if c := countAssistTables(t); c.animes != 1 || c.episodes != 0 {
		t.Fatalf("dir_mismatch 零写入: %#v", c)
	}
}

// 目标详情 404：同一缺失 ID 预览与提交都 code=0 review_required，禁止落空番。
func TestFWAAssistMissingSubjectPreviewAndCommit(t *testing.T) {
	root := t.TempDir()
	writeVideos(t, filepath.Join(root, "fwa-404"), "[Group] Confirm Show - 01 [1080p].mkv")
	handler := setupScanHandlerV2(t, root, confirmShowSeed(8707))
	for _, auto := range []*bool{boolPtr(false), nil} {
		data := decodeAssistSuccess(t, postAssist(t, handler, models.AssistMatchRequest{FilePath: "fwa-404", BangumiID: 777001, AutoCommit: auto}))
		if data.Status != "review_required" || data.Reason == "" || data.Anime != nil {
			t.Fatalf("条目 404 应 review_required: auto=%v %#v", auto, data)
		}
		if !strings.Contains(data.Reason, "目标条目不存在或不可访问") {
			t.Fatalf("预览与提交原因应一致: %q", data.Reason)
		}
	}
	if c := countAssistTables(t); c != (assistTableCounts{}) {
		t.Fatalf("禁止落空番: %#v", c)
	}
	// 原手工建番错误语义不变：Confirm 仍按上游失败处理。
	resp := postConfirm(t, handler, confirmInboxRequest{BangumiID: 777001, FilePath: "fwa-404", FileNames: []string{"[Group] Confirm Show - 01 [1080p].mkv"}})
	if data := decodeConfirmError(t, resp); resp.Code != utils.CodeInternal || data.Reason != confirmReasonUpstream {
		t.Fatalf("Confirm 建档失败应保持 upstream: code=%d %#v", resp.Code, data)
	}
}

// 请求取消：入锁后/计划中检查取消 → 9999 upstream，零写入、不建档。
func TestFWAInboxCanceledContextZeroWrite(t *testing.T) {
	lib := fwaSeedLibrary(t, 8708, fwaF04, fwaF05)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, fail := lib.handler.commitInboxFiles(inboxCommitRequest{Context: ctx, BangumiID: 8799, Dir: lib.relDir, FileNames: []string{fwaF05}})
	if fail == nil || fail.code != utils.CodeInternal || fail.reason != confirmReasonUpstream {
		t.Fatalf("取消应 upstream: %#v", fail)
	}
	if countAnimesByBangumiID(t, 8799) != 0 {
		t.Fatalf("取消不得建档")
	}
	_, fail = lib.handler.planInbox(inboxCommitRequest{Context: ctx, BangumiID: 8708, Dir: lib.relDir, FileNames: []string{fwaF05}}, lib.anime)
	if fail == nil || fail.reason != confirmReasonUpstream {
		t.Fatalf("计划阶段取消应 upstream: %#v", fail)
	}
	if eps := lib.episodes(t); len(eps) != 2 {
		t.Fatalf("取消零写入: %#v", eps)
	}
}

// legacy 单番：缺失旧行保留、在盘旧行原值保留；新增同号异名 / 同名异号整批拒绝；不再走带删除的 SyncEpisodes。
func TestFWALegacyScanKeepsMissingAndRejectsConflicts(t *testing.T) {
	root := t.TempDir()
	relDir := "fwa-legacy"
	writeVideos(t, filepath.Join(root, relDir), "ep02.mp4", "ep03.mp4", "extra-special.mkv")
	handler := setupScanHandler(t, root)
	anime, err := database.CreateAnime(&models.Anime{Title: "Legacy Show", FilePath: relDir})
	if err != nil {
		t.Fatal(err)
	}
	for _, ep := range []models.Episode{
		{AnimeID: anime.ID, EpNumber: 1, FilePath: "ep01.mp4", Duration: 1300},
		{AnimeID: anime.ID, EpNumber: 2, FilePath: "ep02.mp4", Duration: 1301},
		{AnimeID: anime.ID, EpNumber: 9, FilePath: "extra-special.mkv", Duration: 1302},
	} {
		ep := ep
		if err := database.CreateEpisode(&ep); err != nil {
			t.Fatal(err)
		}
	}
	before, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	body := fwaScan(t, handler, anime.ID)
	if body.Code != utils.CodeSuccess || body.Data.Scanned != 4 {
		t.Fatalf("legacy 应保留缺失与未选中的旧行并新增第 3 集: %#v", body)
	}
	after, err := database.ListEpisodesByAnimeID(anime.ID)
	if err != nil {
		t.Fatal(err)
	}
	byPath := map[string]models.Episode{}
	for _, ep := range after {
		byPath[ep.FilePath] = ep
	}
	for _, old := range before {
		if byPath[old.FilePath] != old {
			t.Fatalf("旧行应原值保留: want %#v got %#v", old, byPath[old.FilePath])
		}
	}
	if byPath["ep03.mp4"].EpNumber != 3 || byPath["ep03.mp4"].ID == 0 {
		t.Fatalf("应新增第 3 集: %#v", after)
	}

	// 新增同号异名（与缺失的第 1 集同号）→ 整批拒绝，零写入。
	writeVideos(t, filepath.Join(root, relDir), "ep01-new.mp4", "ep05.mp4")
	rejected := fwaScan(t, handler, anime.ID)
	if rejected.Code == utils.CodeSuccess || !strings.Contains(rejected.Message, "未写入") {
		t.Fatalf("同号异名应整批拒绝: %#v", rejected)
	}
	if eps, _ := database.ListEpisodesByAnimeID(anime.ID); len(eps) != 4 {
		t.Fatalf("拒绝零写入: %#v", eps)
	}
	if err := os.Remove(filepath.Join(root, relDir, "ep01-new.mp4")); err != nil {
		t.Fatal(err)
	}

	// 同名异号：库内 ep02.mp4 存成第 6 集，解析为第 2 集 → 整批拒绝。
	if _, err := database.DB.Exec("UPDATE episodes SET ep_number = 6 WHERE anime_id = ? AND file_path = ?", anime.ID, "ep02.mp4"); err != nil {
		t.Fatal(err)
	}
	rejected = fwaScan(t, handler, anime.ID)
	if rejected.Code == utils.CodeSuccess || !strings.Contains(rejected.Message, "未写入") {
		t.Fatalf("同名异号应整批拒绝: %#v", rejected)
	}
	if eps, _ := database.ListEpisodesByAnimeID(anime.ID); len(eps) != 4 {
		t.Fatalf("拒绝零写入: %#v", eps)
	}
}

// ---- 显式清理（独立 Gin fixture 挂 admin 路由校验业务） ----

func fwaCleanupRouter(t *testing.T, handler *AnimeHandler) (*gin.Engine, string, string, string) {
	t.Helper()
	admin, err := database.CreateUser("fwa-admin", "password", true)
	if err != nil {
		t.Fatal(err)
	}
	ordinary, err := database.CreateUser("fwa-ordinary", "password", false)
	if err != nil {
		t.Fatal(err)
	}
	auth := services.NewAuthService("fwa-secret", 24*time.Hour)
	adminToken, _, err := auth.IssueToken(*admin)
	if err != nil {
		t.Fatal(err)
	}
	ordinaryToken, _, err := auth.IssueToken(*ordinary)
	if err != nil {
		t.Fatal(err)
	}
	raw := "fw_" + strings.Repeat("cd", 32)
	sum := sha256.Sum256([]byte(raw))
	if _, err := database.CreateAPIKey("fwa-hermes", hex.EncodeToString(sum[:]), raw[:11]+"..."+raw[len(raw)-4:], admin.ID); err != nil {
		t.Fatal(err)
	}
	router := gin.New()
	api := router.Group("/api")
	protected := api.Group("")
	protected.Use(middleware.JWTAuth(auth))
	adminGroup := protected.Group("/admin")
	adminGroup.Use(middleware.RequireAdmin)
	adminGroup.GET("/animes/:id/missing", handler.PreviewMissing)
	adminGroup.POST("/animes/:id/missing/cleanup", handler.DeleteMissing)
	return router, adminToken, ordinaryToken, raw
}

func fwaMissingPath(id int64) string {
	return "/api/admin/animes/" + strconv.FormatInt(id, 10) + "/missing"
}

func fwaDecodePreview(t *testing.T, resp confirmResponse) database.MissingPreview {
	t.Helper()
	if resp.Code != utils.CodeSuccess {
		t.Fatalf("预览应成功: code=%d message=%q data=%s", resp.Code, resp.Message, resp.Data)
	}
	var preview database.MissingPreview
	if err := json.Unmarshal(resp.Data, &preview); err != nil {
		t.Fatal(err)
	}
	return preview
}

func fwaCleanupBody(t *testing.T, revision string, ids ...int64) []byte {
	t.Helper()
	if ids == nil {
		ids = []int64{}
	}
	body, err := json.Marshal(map[string]any{"revision": revision, "episode_ids": ids})
	if err != nil {
		t.Fatal(err)
	}
	return body
}

func fwaReason(t *testing.T, resp confirmResponse) string {
	t.Helper()
	var data struct {
		Reason string `json:"reason"`
	}
	_ = json.Unmarshal(resp.Data, &data)
	return data.Reason
}

// 预览只列第 3 集的行 ID 与计数；确认前文件恢复或又有进度 → conflict 零删除；
// 全批一致才删除并级联进度与队列；重放冲突；参数非法 1001；目录不可信 unavailable。
func TestFWACleanupPreviewAndDelete(t *testing.T) {
	lib := fwaSeedLibrary(t, 8709, fwaF04)
	router, adminToken, _, _ := fwaCleanupRouter(t, lib.handler)
	auth := bearer(adminToken)
	path := fwaMissingPath(lib.anime.ID)

	preview := fwaDecodePreview(t, doAssistRouteRequest(t, router, auth, "GET", path, nil))
	if preview.AnimeID != lib.anime.ID || len(preview.Items) != 1 || len(preview.Revision) != 64 ||
		preview.Items[0] != (database.MissingItem{EpisodeID: lib.ep3.ID, EpNumber: 3, FileName: fwaF03, ProgressCount: 1, PendingCount: 1}) {
		t.Fatalf("预览只应列第 3 集: %#v", preview)
	}
	if eps := lib.episodes(t); len(eps) != 2 {
		t.Fatalf("预览零写入: %#v", eps)
	}

	// 参数非法 → 1001。
	for name, body := range map[string][]byte{
		"空列表":        fwaCleanupBody(t, preview.Revision),
		"重复":         fwaCleanupBody(t, preview.Revision, lib.ep3.ID, lib.ep3.ID),
		"非正 ID":      fwaCleanupBody(t, preview.Revision, 0),
		"越界":         fwaCleanupBody(t, preview.Revision, int64(1)<<53),
		"空 revision": fwaCleanupBody(t, "", lib.ep3.ID),
		"非法 JSON":    []byte(`{"revision":`),
	} {
		if resp := doAssistRouteRequest(t, router, auth, "POST", path+"/cleanup", body); resp.Code != utils.CodeInvalidParams {
			t.Fatalf("%s 应 1001, got %d %s", name, resp.Code, resp.Message)
		}
	}
	// 额外 / 错番 / 部分 → 与最新全批不一致 → conflict。
	other, err := database.CreateAnime(&models.Anime{Title: "Other", BangumiID: 8790, EpCount: 1, FilePath: "other"})
	if err != nil {
		t.Fatal(err)
	}
	if err := database.CreateEpisode(&models.Episode{AnimeID: other.ID, EpNumber: 1, FilePath: "o.mkv"}); err != nil {
		t.Fatal(err)
	}
	otherEps, _ := database.ListEpisodesByAnimeID(other.ID)
	for name, ids := range map[string][]int64{
		"额外": {lib.ep3.ID, lib.ep4.ID},
		"错番": {otherEps[0].ID},
	} {
		resp := doAssistRouteRequest(t, router, auth, "POST", path+"/cleanup", fwaCleanupBody(t, preview.Revision, ids...))
		if resp.Code != utils.CodeInternal || fwaReason(t, resp) != "conflict" {
			t.Fatalf("%s 应 9999 conflict, got %d %s", name, resp.Code, resp.Data)
		}
	}
	lib.assertEp3Intact(t)

	// 确认前第 3 集文件恢复 → conflict、零删除。
	writeVideos(t, filepath.Join(lib.root, lib.relDir), fwaF03)
	resp := doAssistRouteRequest(t, router, auth, "POST", path+"/cleanup", fwaCleanupBody(t, preview.Revision, lib.ep3.ID))
	if resp.Code != utils.CodeInternal || fwaReason(t, resp) != "conflict" {
		t.Fatalf("文件恢复应 conflict: %d %s", resp.Code, resp.Data)
	}
	lib.assertEp3Intact(t)
	if err := os.Remove(filepath.Join(lib.root, lib.relDir, fwaF03)); err != nil {
		t.Fatal(err)
	}

	// 确认前又有进度 → conflict、零删除。
	if _, err := database.DB.Exec("UPDATE watch_progress SET position = 150 WHERE episode_id = ?", lib.ep3.ID); err != nil {
		t.Fatal(err)
	}
	resp = doAssistRouteRequest(t, router, auth, "POST", path+"/cleanup", fwaCleanupBody(t, preview.Revision, lib.ep3.ID))
	if resp.Code != utils.CodeInternal || fwaReason(t, resp) != "conflict" {
		t.Fatalf("进度变化应 conflict: %d %s", resp.Code, resp.Data)
	}
	if eps := lib.episodes(t); len(eps) != 2 {
		t.Fatalf("冲突零删除: %#v", eps)
	}

	// 重新预览后删除：只删库记录、进度和队列，磁盘不动。
	fresh := fwaDecodePreview(t, doAssistRouteRequest(t, router, auth, "GET", path, nil))
	resp = doAssistRouteRequest(t, router, auth, "POST", path+"/cleanup", fwaCleanupBody(t, fresh.Revision, lib.ep3.ID))
	if resp.Code != utils.CodeSuccess || string(resp.Data) != `{"deleted":1}` {
		t.Fatalf("应删除 1 行: %d %s %s", resp.Code, resp.Message, resp.Data)
	}
	if eps := lib.episodes(t); len(eps) != 1 || eps[0] != lib.ep4 {
		t.Fatalf("应只剩第 4 集: %#v", eps)
	}
	var progress, pending int
	_ = database.DB.QueryRow("SELECT COUNT(*) FROM watch_progress WHERE episode_id = ?", lib.ep3.ID).Scan(&progress)
	_ = database.DB.QueryRow("SELECT COUNT(*) FROM bangumi_sync_outbox WHERE episode_id = ?", lib.ep3.ID).Scan(&pending)
	if progress != 0 || pending != 0 {
		t.Fatalf("进度与队列应级联删除: %d %d", progress, pending)
	}
	if _, err := os.Stat(filepath.Join(lib.root, lib.relDir, fwaF04)); err != nil {
		t.Fatalf("磁盘文件不得改动: %v", err)
	}
	// 重放 → conflict，不二次删除。
	resp = doAssistRouteRequest(t, router, auth, "POST", path+"/cleanup", fwaCleanupBody(t, fresh.Revision, lib.ep3.ID))
	if resp.Code != utils.CodeInternal || fwaReason(t, resp) != "conflict" {
		t.Fatalf("重放应 conflict: %d %s", resp.Code, resp.Data)
	}
	if eps := lib.episodes(t); len(eps) != 1 {
		t.Fatalf("重放不得二次删除: %#v", eps)
	}

	// 目录不可信（无任何仍存在的已绑定视频 / 目录不存在）→ unavailable。
	if err := os.Remove(filepath.Join(lib.root, lib.relDir, fwaF04)); err != nil {
		t.Fatal(err)
	}
	resp = doAssistRouteRequest(t, router, auth, "GET", path, nil)
	if resp.Code != utils.CodeInternal || fwaReason(t, resp) != "unavailable" {
		t.Fatalf("目录不可信应 unavailable: %d %s", resp.Code, resp.Data)
	}
	resp = doAssistRouteRequest(t, router, auth, "POST", path+"/cleanup", fwaCleanupBody(t, fresh.Revision, lib.ep4.ID))
	if resp.Code != utils.CodeInternal || fwaReason(t, resp) != "unavailable" {
		t.Fatalf("清理时目录不可信应 unavailable: %d %s", resp.Code, resp.Data)
	}
	if eps := lib.episodes(t); len(eps) != 1 {
		t.Fatalf("unavailable 零删除: %#v", eps)
	}

	// 无剧集直接空预览；番剧不存在 1002；ID 非法 1001。
	empty, err := database.CreateAnime(&models.Anime{Title: "Empty", BangumiID: 8791, FilePath: "missing-dir"})
	if err != nil {
		t.Fatal(err)
	}
	ep := fwaDecodePreview(t, doAssistRouteRequest(t, router, auth, "GET", fwaMissingPath(empty.ID), nil))
	if ep.Items == nil || len(ep.Items) != 0 {
		t.Fatalf("无剧集应空预览: %#v", ep)
	}
	if resp := doAssistRouteRequest(t, router, auth, "GET", fwaMissingPath(999999), nil); resp.Code != utils.CodeNotFound {
		t.Fatalf("不存在应 1002: %d", resp.Code)
	}
	if resp := doAssistRouteRequest(t, router, auth, "GET", "/api/admin/animes/abc/missing", nil); resp.Code != utils.CodeInvalidParams {
		t.Fatalf("非法 ID 应 1001: %d", resp.Code)
	}
}

// 清理仅 admin JWT：普通用户 2002，API Key 与匿名 2001，均零删除。
func TestFWACleanupRejectsOrdinaryAndAPIKey(t *testing.T) {
	lib := fwaSeedLibrary(t, 8710, fwaF04)
	router, adminToken, ordinaryToken, raw := fwaCleanupRouter(t, lib.handler)
	path := fwaMissingPath(lib.anime.ID)
	preview := fwaDecodePreview(t, doAssistRouteRequest(t, router, bearer(adminToken), "GET", path, nil))
	body := fwaCleanupBody(t, preview.Revision, lib.ep3.ID)

	cases := []struct {
		name    string
		headers map[string]string
		want    int
	}{
		{"普通用户", bearer(ordinaryToken), utils.CodeForbidden},
		{"API Key", map[string]string{middleware.APIKeyHeader: raw}, utils.CodeUnauthenticated},
		{"Bearer API Key", bearer(raw), utils.CodeUnauthenticated},
		{"匿名", nil, utils.CodeUnauthenticated},
	}
	for _, tc := range cases {
		if resp := doAssistRouteRequest(t, router, tc.headers, "GET", path, nil); resp.Code != tc.want {
			t.Fatalf("%s 预览应 %d, got %d", tc.name, tc.want, resp.Code)
		}
		if resp := doAssistRouteRequest(t, router, tc.headers, "POST", path+"/cleanup", body); resp.Code != tc.want {
			t.Fatalf("%s 清理应 %d, got %d", tc.name, tc.want, resp.Code)
		}
	}
	lib.assertEp3Intact(t)
}
