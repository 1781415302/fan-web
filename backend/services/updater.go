package services

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"reflect"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	githubOwner = "1781415302"
	githubRepo  = "fan-web"
	// githubAPI 是 Releases 列表端点；分页参数由 fwuReleasesPageURL 拼接（§5.9：每页 100，最多 3 页）。
	githubAPI = "https://api.github.com/repos/" + githubOwner + "/" + githubRepo + "/releases"
)

const (
	// fwuReleasesPerPage 每页条数；短页即停止翻页。
	fwuReleasesPerPage = 100
	// fwuReleasesMaxPages 最多读取的页数，即只比较最近 300 条发布。
	fwuReleasesMaxPages = 3
	// fwuMaxReleasesPageBytes 单页响应读取上限，防止异常响应无界占用内存。
	fwuMaxReleasesPageBytes = 16 << 20 // 16 MiB
)

// fwuListBudget 是读取整个 Releases 列表（全部分页）的总预算，适配 Web 端 10s 请求超时。
// 测试可临时缩短以覆盖取消/超时分支。
var fwuListBudget = 8 * time.Second

// fwuDownloadTransport 供测试拦截二进制与校验和下载；nil 时使用默认传输。
var fwuDownloadTransport http.RoundTripper

// fwuStandardTagPattern 标准发布标签 vX.Y.Z：每段为 0 或非 0 开头的十进制数。
var fwuStandardTagPattern = regexp.MustCompile(`^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$`)

// errReleaseWindowExhausted 最近 300 条发布内没有本平台候选且列表仍有下一页，无法断定是否已是最新。
var errReleaseWindowExhausted = errors.New("最近 300 条发布中未找到当前平台的正式版本，检查范围不足，请到 GitHub Releases 手动确认")

type githubRelease struct {
	TagName    string        `json:"tag_name"`
	Body       string        `json:"body"`
	Assets     []githubAsset `json:"assets"`
	Draft      bool          `json:"draft"`
	Prerelease bool          `json:"prerelease"`
}

type githubAsset struct {
	Name               string `json:"name"`
	BrowserDownloadURL string `json:"browser_download_url"`
	Size               int64  `json:"size"`
}

type UpdateCheckResult struct {
	HasUpdate      bool   `json:"has_update"`
	CurrentVersion string `json:"current_version"`
	LatestVersion  string `json:"latest_version"`
	ReleaseNotes   string `json:"release_notes"`
	DownloadURL    string `json:"download_url,omitempty"`
	DownloadSize   int64  `json:"download_size,omitempty"`
	StaleOld       bool   `json:"stale_old"`
}

var httpClient = &http.Client{Timeout: 10 * time.Second}

// performUpdateMu 串行化自更新全过程（下载+校验+替换+重启）。
// 并发触发会互相截断下载文件、覆盖 .old 回滚备份，最坏情况下把替换后已上线的
// 二进制写坏。CheckUpdate 只读远端信息，不需要此锁。
var performUpdateMu sync.Mutex

// ErrReleaseChanged 用户确认的目标版本与执行时重新选择的版本不一致（或已无候选），
// 未进入下载，需重新检查更新（契约 4.5）。
var ErrReleaseChanged = errors.New("目标版本已变更，请重新检查更新")

// errUpdateBackupExists 表示替换前检测到残留的 .old 回滚副本，拒绝覆盖以免丢失回滚。
var errUpdateBackupExists = errors.New("update backup already exists")

func IsNewerVersion(current, latest string) bool {
	normalize := func(v string) []int {
		v = strings.TrimSpace(strings.TrimPrefix(v, "v"))
		if v == "" || v == "dev" {
			return []int{0, 0, 0}
		}
		parts := strings.Split(v, ".")
		nums := make([]int, 0, len(parts))
		for _, p := range parts {
			p = strings.SplitN(p, "-", 2)[0]
			p = strings.SplitN(p, "+", 2)[0]
			n, err := strconv.Atoi(strings.TrimSpace(p))
			if err != nil {
				n = 0
			}
			nums = append(nums, n)
		}
		return nums
	}
	c := normalize(current)
	l := normalize(latest)
	maxLen := len(c)
	if len(l) > maxLen {
		maxLen = len(l)
	}
	for i := 0; i < maxLen; i++ {
		cv, lv := 0, 0
		if i < len(c) {
			cv = c[i]
		}
		if i < len(l) {
			lv = l[i]
		}
		if lv > cv {
			return true
		}
		if lv < cv {
			return false
		}
	}
	return false
}

// fwuParseStandardTag 解析标准 vX.Y.Z 标签，每段 ≤ 2147483647；非标准返回 ok=false。
func fwuParseStandardTag(tag string) ([3]int64, bool) {
	var parts [3]int64
	m := fwuStandardTagPattern.FindStringSubmatch(tag)
	if m == nil {
		return parts, false
	}
	for i := 0; i < 3; i++ {
		n, err := strconv.ParseInt(m[i+1], 10, 32)
		if err != nil {
			return parts, false
		}
		parts[i] = n
	}
	return parts, true
}

// fwuCompareTags 按三段数值比较两个已校验的标准标签，返回 -1/0/1。
func fwuCompareTags(a, b [3]int64) int {
	for i := 0; i < 3; i++ {
		if a[i] > b[i] {
			return 1
		}
		if a[i] < b[i] {
			return -1
		}
	}
	return 0
}

func fwuReleasesPageURL(page int) string {
	return fmt.Sprintf("%s?per_page=%d&page=%d", githubAPI, fwuReleasesPerPage, page)
}

// fwuLinkHasNext 判断 GitHub 分页 Link 头是否仍含 rel="next"。
func fwuLinkHasNext(link string) bool {
	for _, part := range strings.Split(link, ",") {
		segs := strings.Split(part, ";")
		for _, seg := range segs[1:] {
			if strings.ReplaceAll(strings.TrimSpace(seg), " ", "") == `rel="next"` {
				return true
			}
		}
	}
	return false
}

// fwuFetchReleasesPage 读取一页 Releases 列表；非 2xx、非数组或结构错误均返回错误。
func fwuFetchReleasesPage(ctx context.Context, page int) ([]githubRelease, bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, fwuReleasesPageURL(page), nil)
	if err != nil {
		return nil, false, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "fan-web-updater")
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, false, fmt.Errorf("无法连接更新服务器: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return nil, false, fmt.Errorf("更新服务器返回异常: %d", resp.StatusCode)
	}
	var raw []json.RawMessage
	if err := json.NewDecoder(io.LimitReader(resp.Body, fwuMaxReleasesPageBytes)).Decode(&raw); err != nil {
		return nil, false, fmt.Errorf("解析更新信息失败: %w", err)
	}
	if raw == nil {
		// 顶层 null 不是数组。
		return nil, false, fmt.Errorf("解析更新信息失败: 发布列表不是数组")
	}
	releases := make([]githubRelease, 0, len(raw))
	for _, item := range raw {
		trimmed := strings.TrimSpace(string(item))
		if !strings.HasPrefix(trimmed, "{") {
			return nil, false, fmt.Errorf("解析更新信息失败: 发布条目结构异常")
		}
		var release githubRelease
		if err := json.Unmarshal(item, &release); err != nil {
			return nil, false, fmt.Errorf("解析更新信息失败: %w", err)
		}
		if release.TagName == "" {
			return nil, false, fmt.Errorf("更新信息异常: 缺少版本号")
		}
		if err := fwuCheckReleaseShape(item); err != nil {
			return nil, false, err
		}
		releases = append(releases, release)
	}
	return releases, fwuLinkHasNext(resp.Header.Get("Link")), nil
}

// fwuIsAbsent 字段缺失或为 JSON null。
func fwuIsAbsent(v json.RawMessage) bool {
	return len(v) == 0 || string(v) == "null"
}

// fwuCheckReleaseShape 补足 encoding/json 对缺失/null 字段的宽松处理（缺失或 null 会静默成零值），
// 与移动端 _parseRelease 一致按契约 4.5 列表元素结构校验：draft、prerelease、assets 必须存在且非 null，
// assets 每项必须为对象且 name、browser_download_url、size 非 null；body 可为 null 或缺失。字段类型错误已由 json.Unmarshal 报错。
func fwuCheckReleaseShape(item json.RawMessage) error {
	var shape struct {
		Draft      json.RawMessage   `json:"draft"`
		Prerelease json.RawMessage   `json:"prerelease"`
		Assets     []json.RawMessage `json:"assets"`
	}
	if err := json.Unmarshal(item, &shape); err != nil {
		return fmt.Errorf("解析更新信息失败: %w", err)
	}
	if fwuIsAbsent(shape.Draft) || fwuIsAbsent(shape.Prerelease) || shape.Assets == nil {
		return fmt.Errorf("更新信息异常: Release 结构错误")
	}
	for _, raw := range shape.Assets {
		var asset struct {
			Name               json.RawMessage `json:"name"`
			BrowserDownloadURL json.RawMessage `json:"browser_download_url"`
			Size               json.RawMessage `json:"size"`
		}
		if fwuIsAbsent(raw) {
			return fmt.Errorf("更新信息异常: 附件结构错误")
		}
		if err := json.Unmarshal(raw, &asset); err != nil {
			return fmt.Errorf("解析更新信息失败: %w", err)
		}
		if fwuIsAbsent(asset.Name) || fwuIsAbsent(asset.BrowserDownloadURL) || fwuIsAbsent(asset.Size) {
			return fmt.Errorf("更新信息异常: 附件结构错误")
		}
	}
	return nil
}

// fwuFetchReleaseList 在总预算内按页读取最近至多 300 条发布。短页停止；
// truncated 表示第三页已满且 Link 仍有下一页。任一页失败即整体失败，绝不使用部分结果。
func fwuFetchReleaseList() (releases []githubRelease, truncated bool, err error) {
	ctx, cancel := context.WithTimeout(context.Background(), fwuListBudget)
	defer cancel()
	all := make([]githubRelease, 0, fwuReleasesPerPage)
	for page := 1; page <= fwuReleasesMaxPages; page++ {
		items, hasNext, err := fwuFetchReleasesPage(ctx, page)
		if err != nil {
			return nil, false, err
		}
		all = append(all, items...)
		if len(items) < fwuReleasesPerPage {
			return all, false, nil
		}
		if page == fwuReleasesMaxPages {
			return all, hasNext, nil
		}
	}
	return all, false, nil
}

// fwuServerAssetName 按 goos/goarch 生成本端服务器产物的精确文件名：Windows 仅 .exe，其余无后缀。
// 选择器与实际下载共用此函数。
func fwuServerAssetName(goos, goarch string) string {
	name := fmt.Sprintf("fan-web-server-%s-%s", goos, goarch)
	if goos == "windows" {
		name += ".exe"
	}
	return name
}

// findServerAsset 按精确名称查找本端产物：无匹配返回 nil,nil；
// 同名附件重复、下载地址为空或非 HTTPS 返回错误。
func findServerAsset(assets []githubAsset, goos, goarch string) (*githubAsset, error) {
	name := fwuServerAssetName(goos, goarch)
	var found *githubAsset
	for i := range assets {
		if assets[i].Name != name {
			continue
		}
		if found != nil {
			return nil, fmt.Errorf("发布中存在重复的更新包 %s，已取消", name)
		}
		found = &assets[i]
	}
	if found == nil {
		return nil, nil
	}
	u, err := url.Parse(found.BrowserDownloadURL)
	if found.BrowserDownloadURL == "" || err != nil || u.Scheme != "https" || u.Host == "" {
		return nil, fmt.Errorf("更新包 %s 的下载地址无效（必须为 HTTPS），已取消", name)
	}
	return found, nil
}

// fwuCountSHA256Assets 统计精确匹配 SHA256SUMS.txt / SHA256SUMS（大小写不敏感）的附件数。
func fwuCountSHA256Assets(assets []githubAsset) int {
	count := 0
	for i := range assets {
		if findSHA256Asset(assets[i:i+1]) != nil {
			count++
		}
	}
	return count
}

// selectServerRelease 从 Releases 列表中选出 goos/goarch 的目标版本（契约 4.5）：
// 排除 draft/prerelease、非标准标签与缺本端产物的发布，按三段数值取最高；无匹配返回 nil,nil。
// 同 tag 重复且内容相同去重，不同则要求重查；目标附件重复、地址非法或校验和重复报错。
func selectServerRelease(releases []githubRelease, goos, goarch string) (*githubRelease, error) {
	type candidate struct {
		release githubRelease
		version [3]int64
	}
	byTag := make(map[string]int)
	candidates := make([]candidate, 0, len(releases))
	name := fwuServerAssetName(goos, goarch)
	for _, r := range releases {
		if r.Draft || r.Prerelease {
			continue
		}
		version, ok := fwuParseStandardTag(r.TagName)
		if !ok {
			continue
		}
		if idx, seen := byTag[r.TagName]; seen {
			if !reflect.DeepEqual(candidates[idx].release, r) {
				return nil, fmt.Errorf("发布 %s 在列表中出现多次且内容不一致，请重新检查更新", r.TagName)
			}
			continue
		}
		byTag[r.TagName] = len(candidates)
		candidates = append(candidates, candidate{release: r, version: version})
	}
	var best *candidate
	for i := range candidates {
		hasAsset := false
		for _, asset := range candidates[i].release.Assets {
			if asset.Name == name {
				hasAsset = true
				break
			}
		}
		if !hasAsset {
			continue
		}
		if best == nil || fwuCompareTags(candidates[i].version, best.version) > 0 {
			best = &candidates[i]
		}
	}
	if best == nil {
		return nil, nil
	}
	if _, err := findServerAsset(best.release.Assets, goos, goarch); err != nil {
		return nil, err
	}
	if fwuCountSHA256Assets(best.release.Assets) > 1 {
		return nil, fmt.Errorf("发布 %s 中存在重复的校验和文件，已取消", best.release.TagName)
	}
	selected := best.release
	return &selected, nil
}

// fwuPickServerRelease 读取 Releases 列表并为 goos/goarch 选择目标版本；Check 与 Perform 共用。
// 窗口内无候选且列表仍有下一页时报检查范围不足，禁止误报已最新。
func fwuPickServerRelease(goos, goarch string) (*githubRelease, error) {
	releases, truncated, err := fwuFetchReleaseList()
	if err != nil {
		return nil, err
	}
	selected, err := selectServerRelease(releases, goos, goarch)
	if err != nil {
		return nil, err
	}
	if selected == nil && truncated {
		return nil, errReleaseWindowExhausted
	}
	return selected, nil
}

func findSHA256Asset(assets []githubAsset) *githubAsset {
	for i := range assets {
		n := strings.ToLower(assets[i].Name)
		// 仅精确匹配校验和文件名，避免 sha256-evil.txt 之类宽松前缀命中错误/恶意文件。
		// 内容仍来自 GitHub 且随后做 SHA 比对，影响有限，但收紧匹配更稳妥。
		if n == "sha256sums.txt" || n == "sha256sums" {
			return &assets[i]
		}
	}
	return nil
}

// staleOldAt 报告 execPath+".old" 是否存在（残留回滚闸）。
func staleOldAt(execPath string) bool {
	_, err := os.Lstat(execPath + ".old")
	return err == nil
}

// HasStaleUpdateBackup 探测当前可执行文件旁是否残留 .old。
// CheckUpdate 成功路径与 Check 在 GitHub 失败时的手写 gin.H 共用，禁止写死 false。
func HasStaleUpdateBackup() bool {
	execPath, err := os.Executable()
	if err != nil {
		return false
	}
	return staleOldAt(execPath)
}

// rejectStaleUpdateBackup 在下载前拦截残留 .old，避免无谓下载后才发现无法替换。
func rejectStaleUpdateBackup() error {
	if !HasStaleUpdateBackup() {
		return nil
	}
	execPath, err := os.Executable()
	backupPath := ".old"
	if err == nil {
		backupPath = execPath + ".old"
	}
	return fmt.Errorf("检测到更新残留备份 %s，请确认现场后手动删除该文件再重试: %w", backupPath, errUpdateBackupExists)
}

func CheckUpdate(currentVersion string) (*UpdateCheckResult, error) {
	release, err := fwuPickServerRelease(runtime.GOOS, runtime.GOARCH)
	if err != nil {
		return nil, err
	}
	result := &UpdateCheckResult{
		CurrentVersion: currentVersion,
		LatestVersion:  "",
		ReleaseNotes:   "",
		HasUpdate:      false,
		StaleOld:       HasStaleUpdateBackup(),
	}
	// 服务器端与移动端共用同一个 Release 版本号，但只在列表中挑选附带当前平台
	// 服务器二进制的正式发布；没有本端发布时 latest_version 为空串、has_update=false，
	// 这样纯移动端发布不会触发服务器更新提示，也不会被渲染为“已是最新”。
	if release == nil {
		return result, nil
	}
	result.LatestVersion = release.TagName
	result.ReleaseNotes = release.Body
	if IsNewerVersion(currentVersion, release.TagName) {
		asset, err := findServerAsset(release.Assets, runtime.GOOS, runtime.GOARCH)
		if err != nil {
			return nil, err
		}
		result.HasUpdate = true
		result.DownloadURL = asset.BrowserDownloadURL
		result.DownloadSize = asset.Size
	}
	return result, nil
}

// PerformUpdateFor 按用户确认的 expectedVersion 执行更新：在 TryLock 内重新选择本平台版本并比较，
// 不一致（或已无候选）返回 ErrReleaseChanged 且不下载；expectedVersion 为空仅用于旧客户端，
// 此时按当前列表重新选择（契约 4.5）。
func PerformUpdateFor(currentVersion, expectedVersion string) error {
	// 用 TryLock 而非 Lock：已在更新时第二个请求直接失败返回，
	// 而不是阻塞到进程被重启（阻塞中的 HTTP 请求会随进程退出而连接断开）。
	if !performUpdateMu.TryLock() {
		return fmt.Errorf("更新已在进行中，请勿重复触发")
	}
	defer performUpdateMu.Unlock()

	release, err := fwuPickServerRelease(runtime.GOOS, runtime.GOARCH)
	if err != nil {
		return err
	}
	if expectedVersion != "" && (release == nil || release.TagName != expectedVersion) {
		return ErrReleaseChanged
	}
	if release == nil {
		return fmt.Errorf("未找到适用于当前平台(%s/%s)的更新包", runtime.GOOS, runtime.GOARCH)
	}
	if !IsNewerVersion(currentVersion, release.TagName) {
		return fmt.Errorf("已是最新版本")
	}
	asset, err := findServerAsset(release.Assets, runtime.GOOS, runtime.GOARCH)
	if err != nil {
		return err
	}
	if asset == nil {
		return fmt.Errorf("未找到适用于当前平台(%s/%s)的更新包", runtime.GOOS, runtime.GOARCH)
	}
	if runtime.GOOS == "windows" {
		// Windows 下正在运行的可执行文件被加载器独占锁定（未以 FILE_SHARE_DELETE
		// 方式打开），os.Rename 无法将其改名备份，替换必然失败。直接返回明确提示
		// 让用户手动替换，避免无谓的完整下载与校验耗时。
		return fmt.Errorf("Windows 平台暂不支持自动更新，请到 GitHub Releases 手动下载 %s 并替换可执行文件", asset.Name)
	}

	if err := rejectStaleUpdateBackup(); err != nil {
		return err
	}

	execPath, err := os.Executable()
	if err != nil {
		return fmt.Errorf("获取可执行文件路径失败: %w", err)
	}

	if err := checkWritable(execPath); err != nil {
		return err
	}

	tmpPath := execPath + ".new"
	shaAsset := findSHA256Asset(release.Assets)
	if shaAsset == nil {
		return fmt.Errorf("发布缺少 SHA256SUMS.txt，已取消更新")
	}

	// 清理上次中断可能残留的下载文件（downloadFile 用 O_EXCL 创建，目标已存在会失败）。
	os.Remove(tmpPath)
	if err := downloadFile(asset.BrowserDownloadURL, tmpPath); err != nil {
		os.Remove(tmpPath)
		return fmt.Errorf("下载失败: %w", err)
	}

	// 校验二进制大小与 GitHub 资产声明一致。
	if asset.Size > 0 {
		info, err := os.Stat(tmpPath)
		if err != nil {
			os.Remove(tmpPath)
			return fmt.Errorf("读取下载文件大小失败: %w", err)
		}
		if info.Size() != asset.Size {
			os.Remove(tmpPath)
			return fmt.Errorf("下载文件大小不匹配（期望 %d 字节，实际 %d 字节），已取消更新", asset.Size, info.Size())
		}
	}

	if err := verifySHA256(tmpPath, asset.Name, shaAsset.BrowserDownloadURL); err != nil {
		os.Remove(tmpPath)
		return err
	}

	if err := os.Chmod(tmpPath, 0o755); err != nil {
		os.Remove(tmpPath)
		return fmt.Errorf("设置权限失败: %w", err)
	}

	backupPath, err := replaceExecutable(execPath, tmpPath)
	if err != nil {
		if errors.Is(err, errUpdateBackupExists) {
			return fmt.Errorf("检测到更新残留备份 %s，请确认现场后手动删除该文件再重试", backupPath)
		}
		return err
	}
	// .old 回滚副本在此刻意保留：新版尚未启动，删除它会丧失回滚能力。
	// 由新版本成功启动（绑定端口）后通过 CleanupUpdateBackup 清理。

	// 自重启：替换二进制后给进程发 SIGINT/SIGKILL 并退出。
	// 前置条件：部署需配合进程监管（systemd / 容器 restart=always 等），
	// 否则新二进制不会被自动拉起，服务将下线。若优雅关闭未能在 1.3s 内完成，
	// 仍强制 Kill+Exit，可能中断在途请求/写盘，属有意为之的兜底。
	go func() {
		time.Sleep(500 * time.Millisecond)
		p, _ := os.FindProcess(os.Getpid())
		if p != nil {
			_ = p.Signal(os.Interrupt)
			time.Sleep(800 * time.Millisecond)
			_ = p.Signal(os.Kill)
		}
		os.Exit(0)
	}()

	return nil
}

// PerformUpdate 是旧客户端（空请求体）的入口：不携带确认版本，按当前列表重新选择后执行。
func PerformUpdate(currentVersion string) error {
	return PerformUpdateFor(currentVersion, "")
}

// replaceExecutable 用 tmpPath（已下载校验的新二进制）替换 execPath：先把当前二进制
// 改名为 .old 作为回滚备份，再把新二进制改名为 execPath。
//
// 关键：替换成功后保留 .old，不在此处删除——由新版本成功启动后通过 CleanupUpdateBackup
// 清理。这样若新版因数据库迁移失败、配置错误等起不来，旧版二进制仍在，可手动回滚。
// 替换前若已存在 .old（上一次更新的新版本未成功启动、未晋升为 .prev），拒绝覆盖以免丢失
// 唯一回滚副本。任一步失败均清理 tmpPath 并尝试回滚到旧版本，保证现场不被写坏。
func replaceExecutable(execPath, tmpPath string) (string, error) {
	backupPath := execPath + ".old"
	if _, err := os.Lstat(backupPath); err == nil {
		os.Remove(tmpPath)
		return backupPath, errUpdateBackupExists
	}
	// .prev 是已成功交接的上一版，不挡更新；造新 .old 之前先删掉，避免残留两份旧二进制。
	prevPath := execPath + ".prev"
	if _, err := os.Lstat(prevPath); err == nil {
		if err := os.Remove(prevPath); err != nil {
			os.Remove(tmpPath)
			return backupPath, fmt.Errorf("清理上一版本备份失败: %w", err)
		}
	}
	if err := os.Rename(execPath, backupPath); err != nil {
		os.Remove(tmpPath)
		return backupPath, fmt.Errorf("备份旧版本失败: %w", err)
	}
	if err := os.Rename(tmpPath, execPath); err != nil {
		_ = os.Rename(backupPath, execPath) // 回滚到旧版本
		os.Remove(tmpPath)
		return backupPath, fmt.Errorf("替换二进制失败: %w", err)
	}
	return backupPath, nil
}

// CleanupUpdateBackup 将自更新留下的上一版本回滚副本（<可执行文件>.old）
// 晋升为 .prev。由新版本在成功启动（绑定端口）后调用：只有新版本确认能正常
// 运行时才交接回滚闸。成功路径把 .old rename 为 .prev（已有 .prev 则先删除），
// 不 os.Remove(.old)。无 .old 时不碰已有 .prev。失败仅记录日志，不影响启动。
func CleanupUpdateBackup() {
	execPath, err := os.Executable()
	if err != nil {
		return
	}
	cleanupUpdateBackupAt(execPath)
}

// cleanupUpdateBackupAt 将 execPath 同目录下的 .old 晋升为 .prev；无 .old 则无操作。
// 拆出便于测试（不依赖 os.Executable）。
func cleanupUpdateBackupAt(execPath string) {
	oldPath := execPath + ".old"
	prevPath := execPath + ".prev"
	if _, err := os.Lstat(oldPath); err != nil {
		return
	}
	if _, err := os.Lstat(prevPath); err == nil {
		if err := os.Remove(prevPath); err != nil {
			log.Printf("清理上一版本备份 %s 失败: %v（可手动删除）", prevPath, err)
			return
		}
	}
	if err := os.Rename(oldPath, prevPath); err != nil {
		log.Printf("晋升上一版本备份 %s → %s 失败: %v（可手动处理）", oldPath, prevPath, err)
		return
	}
	log.Printf("已将上一版本备份 %s 晋升为 %s", oldPath, prevPath)
}

func checkWritable(path string) error {
	// 注意：不要用 os.OpenFile(path, O_WRONLY) 去测可写性。
	// 目标是"正在运行的可执行文件"时，Linux 会返回 ETXTBSY（text file busy），
	// 导致自更新永远误报失败。实际替换走 os.Rename，只依赖目录写权限，
	// 因此这里只检查目录是否可写即可。
	dir := path
	if idx := strings.LastIndex(path, string(os.PathSeparator)); idx >= 0 {
		dir = path[:idx]
		if dir == "" {
			dir = "."
		}
	}
	return checkDirWritable(dir)
}

func checkDirWritable(dir string) error {
	tmp := dir + string(os.PathSeparator) + ".fan-web-write-test"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		if os.IsPermission(err) {
			return fmt.Errorf("无写入权限，请检查目录权限")
		}
		return fmt.Errorf("目录不可写: %w", err)
	}
	f.Close()
	os.Remove(tmp)
	return nil
}

func downloadFile(url, dest string) error {
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "fan-web-updater")
	client := &http.Client{Timeout: 120 * time.Second, Transport: fwuDownloadTransport}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("下载失败，状态码 %d", resp.StatusCode)
	}
	// O_EXCL：目标文件已存在（并发请求或残留文件）时直接失败，
	// 防止两个请求用 O_TRUNC 互相截断同一个下载文件。
	out, err := os.OpenFile(dest, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o755)
	if err != nil {
		return err
	}
	defer out.Close()
	if _, err := io.Copy(out, resp.Body); err != nil {
		return err
	}
	return nil
}

// maxChecksumBytes 限制 checksum 响应大小，防止异常响应无界占用内存。
const maxChecksumBytes = 1 << 20 // 1 MiB

func verifySHA256(filePath, assetName, shaURL string) error {
	req, err := http.NewRequest(http.MethodGet, shaURL, nil)
	if err != nil {
		return fmt.Errorf("创建校验请求失败: %w", err)
	}
	req.Header.Set("User-Agent", "fan-web-updater")
	client := &http.Client{Timeout: 15 * time.Second, Transport: fwuDownloadTransport}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("下载校验文件失败: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("下载校验文件失败，状态码 %d", resp.StatusCode)
	}

	limited := io.LimitReader(resp.Body, maxChecksumBytes)
	expected := ""
	scanner := bufio.NewScanner(limited)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		hash := fields[0]
		name := strings.TrimSpace(fields[1])
		name = strings.TrimPrefix(name, "*")
		if name == assetName {
			expected = strings.ToLower(hash)
			break
		}
	}
	if err := scanner.Err(); err != nil {
		return fmt.Errorf("解析校验文件失败: %w", err)
	}
	if expected == "" {
		return fmt.Errorf("校验文件中未找到 %s 的摘要，已取消更新", assetName)
	}
	if len(expected) != 64 || !isHex(expected) {
		return fmt.Errorf("校验摘要格式非法，已取消更新")
	}

	f, err := os.Open(filePath)
	if err != nil {
		return fmt.Errorf("打开下载文件校验失败: %w", err)
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return fmt.Errorf("计算校验值失败: %w", err)
	}
	actual := hex.EncodeToString(h.Sum(nil))
	if actual != expected {
		return fmt.Errorf("SHA256 校验失败，文件可能已损坏或被篡改")
	}
	return nil
}

func isHex(s string) bool {
	for _, r := range s {
		if !((r >= '0' && r <= '9') || (r >= 'a' && r <= 'f') || (r >= 'A' && r <= 'F')) {
			return false
		}
	}
	return true
}
