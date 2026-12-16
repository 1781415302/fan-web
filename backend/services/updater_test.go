package services

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestIsNewerVersion(t *testing.T) {
	cases := []struct {
		current string
		latest  string
		want    bool
	}{
		{"v1.0.0", "v1.0.1", true},
		{"v1.0.0", "v1.1.0", true},
		{"v1.0.0", "v2.0.0", true},
		{"v1.1.0", "v1.1.0", false},
		{"v1.2.0", "v1.1.0", false},
		{"v1.10.0", "v1.9.0", false},
		{"v1.9.0", "v1.10.0", true},
		{"v1.0.0", "v1.0.0", false},
		{"dev", "v1.0.0", true},
		{"v1.0.0", "dev", false},
		{"1.0.0", "1.0.1", true},
		{"v1.0", "v1.0.1", true},
	}
	for _, c := range cases {
		got := IsNewerVersion(c.current, c.latest)
		if got != c.want {
			t.Errorf("IsNewerVersion(%q, %q) = %v, want %v", c.current, c.latest, got, c.want)
		}
	}
}

func TestCheckWritableOnRunningExecutable(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "fan-web-server")
	if err := os.WriteFile(path, []byte("#!/bin/sh\necho hi\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	// 曾有的回归：checkWritable 用 os.OpenFile(path, O_WRONLY) 检测写权限，
	// 对"运行中的可执行文件"会触发 Linux 的 ETXTBSY（text file busy），
	// 导致自更新永远报"文件不可写"。现在只检查目录可写，运行中的二进制也应通过。
	if err := checkWritable(path); err != nil {
		t.Fatalf("checkWritable(%q) on a running-style executable dir should succeed, got: %v", path, err)
	}

	// 目录不可写时应报错（真正限制替换的是目录权限，因为替换走 os.Rename）。
	// 用不存在的父目录触发，跨平台可控：避免依赖 os.Chmod 在非管理员/Windows
	// 环境下不生效导致本用例误红。
	unwritable := filepath.Join(dir, "does-not-exist", "fan-web-server")
	if err := checkWritable(unwritable); err == nil {
		t.Fatal("checkWritable should fail when directory is not writable")
	}
}

func writeTestBinary(t *testing.T, data []byte) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "server.bin")
	if err := os.WriteFile(path, data, 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestVerifySHA256(t *testing.T) {
	assetName := "fan-web-server-linux-amd64"
	content := []byte("fan-web test binary content")
	sum := sha256.Sum256(content)
	gotHash := hex.EncodeToString(sum[:])

	cases := []struct {
		name       string
		checksum   string
		status     int
		assetName  string
		wantErr    bool
		errKeyword string
	}{
		{
			name:      "correct hash passes",
			checksum:  fmt.Sprintf("%s  %s\n", gotHash, assetName),
			status:    http.StatusOK,
			assetName: assetName,
		},
		{
			name:       "hash mismatch fails",
			checksum:   fmt.Sprintf("%s  %s\n", strings.Repeat("0", 64), assetName),
			status:     http.StatusOK,
			assetName:  assetName,
			wantErr:    true,
			errKeyword: "SHA256",
		},
		{
			name:       "missing target record fails",
			checksum:   fmt.Sprintf("%s  some-other-file\n", gotHash),
			status:     http.StatusOK,
			assetName:  assetName,
			wantErr:    true,
			errKeyword: "未找到",
		},
		{
			name:       "illegal hash length fails",
			checksum:   fmt.Sprintf("%s  %s\n", strings.Repeat("a", 32), assetName),
			status:     http.StatusOK,
			assetName:  assetName,
			wantErr:    true,
			errKeyword: "非法",
		},
		{
			name:       "non-hex hash fails",
			checksum:   fmt.Sprintf("%s  %s\n", strings.Repeat("z", 64), assetName),
			status:     http.StatusOK,
			assetName:  assetName,
			wantErr:    true,
			errKeyword: "非法",
		},
		{
			name:       "http 404 fails",
			checksum:   "",
			status:     http.StatusNotFound,
			assetName:  assetName,
			wantErr:    true,
			errKeyword: "状态码",
		},
		{
			name:       "sha256sum binary star suffix passes",
			checksum:   fmt.Sprintf("%s *%s\n", gotHash, assetName),
			status:     http.StatusOK,
			assetName:  assetName,
			errKeyword: "",
		},
	}

	for i := range cases {
		tc := cases[i]
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.status != http.StatusOK {
					w.WriteHeader(tc.status)
					return
				}
				_, _ = w.Write([]byte(tc.checksum))
			}))
			defer server.Close()

			filePath := writeTestBinary(t, content)
			err := verifySHA256(filePath, tc.assetName, server.URL+"/SHA256SUMS.txt")
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error, got nil")
				}
				if tc.errKeyword != "" && !strings.Contains(err.Error(), tc.errKeyword) {
					t.Fatalf("expected error containing %q, got: %v", tc.errKeyword, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("expected success, got: %v", err)
			}
		})
	}
}

func TestVerifySHA256ConnectionFailureFailsClosed(t *testing.T) {
	// 用一个不会被监听的地址模拟连接失败，校验必须失败而非放行。
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	url := server.URL
	server.Close()

	filePath := writeTestBinary(t, []byte("content"))
	err := verifySHA256(filePath, "fan-web-server-linux-amd64", url+"/SHA256SUMS.txt")
	if err == nil {
		t.Fatal("连接失败时 verifySHA256 必须返回错误（失败关闭）")
	}
}

// TestReplaceExecutablePreservesOldBackup 是自更新回滚安全的核心回归：
// 替换成功后必须保留 .old 回滚副本，不能在此时删除（旧实现替换后立即 os.Remove
// 会导致新版起不来时无回滚）。.old 改由新版本启动后 CleanupUpdateBackup 清理。
func TestReplaceExecutablePreservesOldBackup(t *testing.T) {
	dir := t.TempDir()
	execPath := filepath.Join(dir, "fan-web-server")
	tmpPath := execPath + ".new"
	if err := os.WriteFile(execPath, []byte("current"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(tmpPath, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}

	if _, err := replaceExecutable(execPath, tmpPath); err != nil {
		t.Fatalf("replaceExecutable 失败: %v", err)
	}

	// 新版本已就位。
	if data, err := os.ReadFile(execPath); err != nil || string(data) != "new" {
		t.Fatalf("期望 execPath 为新二进制，got data=%q err=%v", data, err)
	}
	// .old 回滚副本必须保留（本次修复的核心）。
	if _, err := os.Lstat(execPath + ".old"); err != nil {
		t.Fatalf("期望 .old 回滚副本保留，got err=%v", err)
	}
	// tmpPath 已被 rename 消费。
	if _, err := os.Lstat(tmpPath); !os.IsNotExist(err) {
		t.Fatalf("期望 tmpPath 已移走，got err=%v", err)
	}
	// .old 内容应为旧版本。
	if data, err := os.ReadFile(execPath + ".old"); err != nil || string(data) != "current" {
		t.Fatalf("期望 .old 为旧二进制，got data=%q err=%v", data, err)
	}
}

// TestReplaceExecutableFailsWhenBackupExists 验证残留 .old 时拒绝覆盖，保护唯一回滚副本。
func TestReplaceExecutableFailsWhenBackupExists(t *testing.T) {
	dir := t.TempDir()
	execPath := filepath.Join(dir, "fan-web-server")
	tmpPath := execPath + ".new"
	if err := os.WriteFile(execPath, []byte("current"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(tmpPath, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(execPath+".old", []byte("older"), 0o755); err != nil {
		t.Fatal(err)
	}

	_, err := replaceExecutable(execPath, tmpPath)
	if !errors.Is(err, errUpdateBackupExists) {
		t.Fatalf("期望 errUpdateBackupExists，got %v", err)
	}
	// 现场不被破坏：当前二进制与残留 .old 都还在，tmpPath 被清理。
	if data, _ := os.ReadFile(execPath); string(data) != "current" {
		t.Fatal("当前二进制不应被改动")
	}
	if data, _ := os.ReadFile(execPath + ".old"); string(data) != "older" {
		t.Fatal("残留 .old 不应被改动")
	}
	if _, err := os.Lstat(tmpPath); !os.IsNotExist(err) {
		t.Fatal("tmpPath 应被清理")
	}
}

// TestReplaceExecutableRollsBackOnFailure 验证第二步 rename 失败时回滚到旧版本。
// 用一个不存在的 tmpPath 触发 os.Rename(tmpPath, execPath) 失败。
func TestReplaceExecutableRollsBackOnFailure(t *testing.T) {
	dir := t.TempDir()
	execPath := filepath.Join(dir, "fan-web-server")
	// tmpPath 不存在 -> 第一步 backup 成功，第二步 rename tmpPath->execPath 失败。
	tmpPath := execPath + ".new"
	if err := os.WriteFile(execPath, []byte("current"), 0o755); err != nil {
		t.Fatal(err)
	}

	_, err := replaceExecutable(execPath, tmpPath)
	if err == nil {
		t.Fatal("期望替换失败")
	}
	// 旧版本应被回滚恢复。
	if data, _ := os.ReadFile(execPath); string(data) != "current" {
		t.Fatalf("期望回滚后 execPath 仍为旧二进制，got %q", data)
	}
}

func TestCleanupUpdateBackupRemovesStaleOld(t *testing.T) {
	dir := t.TempDir()
	execPath := filepath.Join(dir, "fan-web-server")
	if err := os.WriteFile(execPath, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(execPath+".old", []byte("old"), 0o755); err != nil {
		t.Fatal(err)
	}

	cleanupUpdateBackupAt(execPath)

	if _, err := os.Lstat(execPath + ".old"); !os.IsNotExist(err) {
		t.Fatalf("期望 .old 已晋升消失，got err=%v", err)
	}
	if data, err := os.ReadFile(execPath + ".prev"); err != nil || string(data) != "old" {
		t.Fatalf("期望 .prev 为旧二进制，got data=%q err=%v", data, err)
	}
	// 当前可执行文件不受影响。
	if _, err := os.Lstat(execPath); err != nil {
		t.Fatalf("可执行文件不应被误删: %v", err)
	}
}

func TestCleanupUpdateBackupNoOpWithoutOld(t *testing.T) {
	dir := t.TempDir()
	execPath := filepath.Join(dir, "fan-web-server")
	if err := os.WriteFile(execPath, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}
	// 无 .old，应无副作用。
	cleanupUpdateBackupAt(execPath)
	if _, err := os.Lstat(execPath); err != nil {
		t.Fatalf("可执行文件不应被误删: %v", err)
	}
}

func TestCleanupUpdateBackupLeavesPrevWhenNoOld(t *testing.T) {
	dir := t.TempDir()
	execPath := filepath.Join(dir, "fan-web-server")
	if err := os.WriteFile(execPath, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(execPath+".prev", []byte("prev-bytes"), 0o755); err != nil {
		t.Fatal(err)
	}

	cleanupUpdateBackupAt(execPath)

	if data, err := os.ReadFile(execPath + ".prev"); err != nil || string(data) != "prev-bytes" {
		t.Fatalf("无 .old 时 .prev 字节应不变，got data=%q err=%v", data, err)
	}
	if _, err := os.Lstat(execPath + ".old"); !os.IsNotExist(err) {
		t.Fatalf("不应凭空造出 .old，got err=%v", err)
	}
}

func TestCleanupUpdateBackupPromotesOldOverPrev(t *testing.T) {
	dir := t.TempDir()
	execPath := filepath.Join(dir, "fan-web-server")
	if err := os.WriteFile(execPath, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(execPath+".old", []byte("old-bytes"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(execPath+".prev", []byte("prev-bytes"), 0o755); err != nil {
		t.Fatal(err)
	}

	cleanupUpdateBackupAt(execPath)

	if _, err := os.Lstat(execPath + ".old"); !os.IsNotExist(err) {
		t.Fatalf("期望 .old 已晋升消失，got err=%v", err)
	}
	if data, err := os.ReadFile(execPath + ".prev"); err != nil || string(data) != "old-bytes" {
		t.Fatalf("期望 .prev 为原 .old 字节，got data=%q err=%v", data, err)
	}
}

func TestReplaceExecutableFailsWhenOldAndPrevExist(t *testing.T) {
	dir := t.TempDir()
	execPath := filepath.Join(dir, "fan-web-server")
	tmpPath := execPath + ".new"
	if err := os.WriteFile(execPath, []byte("current"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(tmpPath, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(execPath+".old", []byte("older"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(execPath+".prev", []byte("prev-bytes"), 0o755); err != nil {
		t.Fatal(err)
	}

	_, err := replaceExecutable(execPath, tmpPath)
	if !errors.Is(err, errUpdateBackupExists) {
		t.Fatalf("期望 errUpdateBackupExists，got %v", err)
	}
	if data, _ := os.ReadFile(execPath); string(data) != "current" {
		t.Fatal("当前二进制不应被改动")
	}
	if data, _ := os.ReadFile(execPath + ".old"); string(data) != "older" {
		t.Fatal("残留 .old 不应被改动")
	}
	if data, _ := os.ReadFile(execPath + ".prev"); string(data) != "prev-bytes" {
		t.Fatal("残留 .prev 不应被改动")
	}
	if _, err := os.Lstat(tmpPath); !os.IsNotExist(err) {
		t.Fatal("tmpPath 应被清理")
	}
}

func TestReplaceExecutableDeletesPrevThenBacksUp(t *testing.T) {
	dir := t.TempDir()
	execPath := filepath.Join(dir, "fan-web-server")
	tmpPath := execPath + ".new"
	if err := os.WriteFile(execPath, []byte("current"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(tmpPath, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(execPath+".prev", []byte("prev-bytes"), 0o755); err != nil {
		t.Fatal(err)
	}

	if _, err := replaceExecutable(execPath, tmpPath); err != nil {
		t.Fatalf("replaceExecutable 失败: %v", err)
	}

	if data, err := os.ReadFile(execPath); err != nil || string(data) != "new" {
		t.Fatalf("期望 execPath 为新二进制，got data=%q err=%v", data, err)
	}
	if data, err := os.ReadFile(execPath + ".old"); err != nil || string(data) != "current" {
		t.Fatalf("期望 .old 为旧二进制，got data=%q err=%v", data, err)
	}
	if _, err := os.Lstat(execPath + ".prev"); !os.IsNotExist(err) {
		t.Fatalf("期望 .prev 已删除，got err=%v", err)
	}
	if _, err := os.Lstat(tmpPath); !os.IsNotExist(err) {
		t.Fatalf("期望 tmpPath 已移走，got err=%v", err)
	}
}

func TestRejectStaleUpdateBackupBeforeDownload(t *testing.T) {
	execPath, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	oldPath := execPath + ".old"
	if err := os.WriteFile(oldPath, []byte("stale-old"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = os.Remove(oldPath)
	})

	if !HasStaleUpdateBackup() {
		t.Fatal("expected HasStaleUpdateBackup after creating .old")
	}
	err = rejectStaleUpdateBackup()
	if !errors.Is(err, errUpdateBackupExists) {
		t.Fatalf("expected errUpdateBackupExists before download, got %v", err)
	}
	if !strings.Contains(err.Error(), "检测到更新残留备份") {
		t.Fatalf("expected user-facing stale backup message, got %v", err)
	}

	if err := os.Remove(oldPath); err != nil {
		t.Fatal(err)
	}
	if err := rejectStaleUpdateBackup(); err != nil {
		t.Fatalf("no .old must allow update to proceed to download, got %v", err)
	}
}

// ---- FWU：服务端更新筛选（§5.9 T5 Go 部分） ----

// fwuPage 是测试本地传输为某一页返回的固定响应。
type fwuPage struct {
	status int
	body   string
	link   string
}

// fwuListTransport 拦截固定的 GitHub Releases 列表 URL，记录请求；未登记的 URL 一律失败。
type fwuListTransport struct {
	mu       sync.Mutex
	pages    map[string]fwuPage
	requests []string
	headers  []http.Header
	block    bool
}

func (f *fwuListTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	f.mu.Lock()
	f.requests = append(f.requests, req.URL.String())
	f.headers = append(f.headers, req.Header.Clone())
	page, ok := f.pages[req.URL.String()]
	block := f.block
	f.mu.Unlock()
	if block {
		<-req.Context().Done()
		return nil, req.Context().Err()
	}
	if !ok {
		return nil, fmt.Errorf("测试传输未登记的 URL: %s", req.URL.String())
	}
	header := make(http.Header)
	if page.link != "" {
		header.Set("Link", page.link)
	}
	return &http.Response{
		StatusCode: page.status,
		Header:     header,
		Body:       io.NopCloser(strings.NewReader(page.body)),
		Request:    req,
	}, nil
}

func (f *fwuListTransport) calls() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.requests...)
}

// fwuRecordingTransport 记录下载/校验请求并一律失败，保证测试绝不实际下载。
type fwuRecordingTransport struct {
	mu   sync.Mutex
	urls []string
}

func (f *fwuRecordingTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	f.mu.Lock()
	f.urls = append(f.urls, req.URL.String())
	f.mu.Unlock()
	return nil, errors.New("测试禁止实际下载")
}

func (f *fwuRecordingTransport) calls() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.urls...)
}

func fwuPageURL(page int) string {
	return fmt.Sprintf("https://api.github.com/repos/1781415302/fan-web/releases?per_page=100&page=%d", page)
}

const fwuNextLink = `<https://api.github.com/repositories/1/releases?per_page=100&page=4>; rel="next", <https://api.github.com/repositories/1/releases?per_page=100&page=9>; rel="last"`

// fwuInstall 用测试本地传输替换列表客户端与下载传输，测试结束后恢复。
func fwuInstall(t *testing.T, pages map[string]fwuPage) (*fwuListTransport, *fwuRecordingTransport) {
	t.Helper()
	list := &fwuListTransport{pages: pages}
	dl := &fwuRecordingTransport{}
	oldClient, oldDL, oldBudget := httpClient, fwuDownloadTransport, fwuListBudget
	httpClient = &http.Client{Transport: list, Timeout: 10 * time.Second}
	fwuDownloadTransport = dl
	t.Cleanup(func() {
		httpClient, fwuDownloadTransport, fwuListBudget = oldClient, oldDL, oldBudget
	})
	return list, dl
}

func fwuAsset(name string) githubAsset {
	return githubAsset{Name: name, BrowserDownloadURL: "https://github.com/1781415302/fan-web/releases/download/x/" + name, Size: 7}
}

func fwuRel(tag string, assets ...string) githubRelease {
	r := githubRelease{TagName: tag, Body: "notes " + tag}
	for _, a := range assets {
		r.Assets = append(r.Assets, fwuAsset(a))
	}
	return r
}

func fwuJSON(t *testing.T, releases []githubRelease) string {
	t.Helper()
	data, err := json.Marshal(releases)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// fwuFiller 生成 n 条不含任何服务器产物的正式发布，用于凑满分页。
func fwuFiller(start, n int) []githubRelease {
	out := make([]githubRelease, 0, n)
	for i := 0; i < n; i++ {
		out = append(out, fwuRel(fmt.Sprintf("v0.%d.0", start+i), "fan-web-app-v0.0.0.apk"))
	}
	return out
}

const (
	fwuLinux = "fan-web-server-linux-amd64"
	fwuWin   = "fan-web-server-windows-amd64.exe"
	fwuAPK   = "fan-web-app-v1.5.5.apk"
	fwuSums  = "SHA256SUMS.txt"
)

func TestFWUSelectServerRelease(t *testing.T) {
	dup := fwuRel("v1.2.0", fwuLinux, fwuSums)
	dupChanged := fwuRel("v1.2.0", fwuLinux, fwuSums)
	dupChanged.Body = "changed"
	pre := fwuRel("v2.0.0", fwuLinux, fwuSums)
	pre.Prerelease = true
	draft := fwuRel("v1.9.0", fwuLinux, fwuSums)
	draft.Draft = true
	emptyURL := fwuRel("v1.3.0", fwuLinux)
	emptyURL.Assets[0].BrowserDownloadURL = ""
	httpURL := fwuRel("v1.3.0", fwuLinux)
	httpURL.Assets[0].BrowserDownloadURL = "http://github.com/x/" + fwuLinux

	cases := []struct {
		name     string
		releases []githubRelease
		goos     string
		goarch   string
		wantTag  string
		wantErr  string
	}{
		{name: "空列表", releases: nil, goos: "linux", goarch: "amd64"},
		{name: "无本端：仅 APK", releases: []githubRelease{fwuRel("v1.5.5", fwuAPK, fwuSums)}, goos: "linux", goarch: "amd64"},
		{name: "仅另一端：只有 Windows 产物", releases: []githubRelease{fwuRel("v1.6.0", fwuWin, fwuSums)}, goos: "linux", goarch: "amd64"},
		{name: "仅另一端：其他架构", releases: []githubRelease{fwuRel("v1.6.0", "fan-web-server-linux-arm64")}, goos: "linux", goarch: "amd64"},
		{
			name:     "混发：v1.6.0 仅服务端、v1.5.5 仅 APK",
			releases: []githubRelease{fwuRel("v1.6.0", fwuLinux, fwuSums), fwuRel("v1.5.5", fwuAPK, fwuSums)},
			goos:     "linux", goarch: "amd64", wantTag: "v1.6.0",
		},
		{
			name:     "较高 tag 只有 APK 不挡住较低服务端版本",
			releases: []githubRelease{fwuRel("v1.7.0", "fan-web-app-v1.7.0.apk"), fwuRel("v1.6.0", fwuLinux)},
			goos:     "linux", goarch: "amd64", wantTag: "v1.6.0",
		},
		{
			name:     "乱序：v1.9.9 在前、v1.10.0 在后按数值取最高",
			releases: []githubRelease{fwuRel("v1.9.9", fwuLinux), fwuRel("v1.10.0", fwuLinux), fwuRel("v1.2.0", fwuLinux)},
			goos:     "linux", goarch: "amd64", wantTag: "v1.10.0",
		},
		{
			name:     "预发布与草稿被排除",
			releases: []githubRelease{pre, draft, fwuRel("v1.0.0", fwuLinux)},
			goos:     "linux", goarch: "amd64", wantTag: "v1.0.0",
		},
		{
			name: "非标准标签被排除",
			releases: []githubRelease{
				fwuRel("v1.2", fwuLinux), fwuRel("1.3.0", fwuLinux), fwuRel("v01.2.3", fwuLinux),
				fwuRel("v1.2.3-beta", fwuLinux), fwuRel("v1.2.3+build", fwuLinux), fwuRel("v2147483648.0.0", fwuLinux),
				fwuRel("V9.0.0", fwuLinux), fwuRel("v0.0.1", fwuLinux),
			},
			goos: "linux", goarch: "amd64", wantTag: "v0.0.1",
		},
		{
			name:     "每段上限 2147483647 合法",
			releases: []githubRelease{fwuRel("v2147483647.0.0", fwuLinux), fwuRel("v1.0.0", fwuLinux)},
			goos:     "linux", goarch: "amd64", wantTag: "v2147483647.0.0",
		},
		{
			name:     "非 Windows 不接受 .exe 回退",
			releases: []githubRelease{fwuRel("v1.6.0", fwuLinux+".exe")},
			goos:     "linux", goarch: "amd64",
		},
		{
			name:     "Windows 仅接受 .exe",
			releases: []githubRelease{fwuRel("v1.7.0", "fan-web-server-windows-amd64"), fwuRel("v1.6.0", fwuWin)},
			goos:     "windows", goarch: "amd64", wantTag: "v1.6.0",
		},
		{
			name:     "目标附件重复报异常",
			releases: []githubRelease{fwuRel("v1.6.0", fwuLinux, fwuLinux)},
			goos:     "linux", goarch: "amd64", wantErr: "重复的更新包",
		},
		{name: "下载地址为空报异常", releases: []githubRelease{emptyURL}, goos: "linux", goarch: "amd64", wantErr: "HTTPS"},
		{name: "非 HTTPS 下载地址报异常", releases: []githubRelease{httpURL}, goos: "linux", goarch: "amd64", wantErr: "HTTPS"},
		{
			name:     "校验和文件重复报异常",
			releases: []githubRelease{fwuRel("v1.6.0", fwuLinux, "SHA256SUMS.txt", "sha256sums")},
			goos:     "linux", goarch: "amd64", wantErr: "重复的校验和",
		},
		{
			name:     "同 tag 跨页重复且内容相同去重",
			releases: []githubRelease{dup, fwuRel("v1.1.0", fwuLinux), dup},
			goos:     "linux", goarch: "amd64", wantTag: "v1.2.0",
		},
		{
			name:     "同 tag 重复但内容不同要求重查",
			releases: []githubRelease{dup, dupChanged},
			goos:     "linux", goarch: "amd64", wantErr: "重新检查",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := selectServerRelease(tc.releases, tc.goos, tc.goarch)
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("期望错误含 %q，got release=%v err=%v", tc.wantErr, got, err)
				}
				if got != nil {
					t.Fatalf("出错时不应返回发布: %+v", got)
				}
				return
			}
			if err != nil {
				t.Fatalf("意外错误: %v", err)
			}
			if tc.wantTag == "" {
				if got != nil {
					t.Fatalf("期望无匹配 nil，got %s", got.TagName)
				}
				return
			}
			if got == nil || got.TagName != tc.wantTag {
				t.Fatalf("期望选中 %s，got %+v", tc.wantTag, got)
			}
		})
	}
}

func TestFWUFetchReleaseListPagination(t *testing.T) {
	ok := http.StatusOK
	cases := []struct {
		name      string
		pages     func(t *testing.T) map[string]fwuPage
		wantCalls int
		wantTag   string
		wantErr   string
	}{
		{
			name: "首页短页即停止",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{fwuPageURL(1): {status: ok, body: fwuJSON(t, []githubRelease{fwuRel("v1.6.0", fwuLinux)})}}
			},
			wantCalls: 1, wantTag: "v1.6.0",
		},
		{
			name: "满页翻到第二页短页，候选在第二页",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{
					fwuPageURL(1): {status: ok, body: fwuJSON(t, fwuFiller(0, 100)), link: fwuNextLink},
					fwuPageURL(2): {status: ok, body: fwuJSON(t, []githubRelease{fwuRel("v0.200.0", fwuLinux)})},
				}
			},
			wantCalls: 2, wantTag: "v0.200.0",
		},
		{
			name: "第二页为空数组也停止",
			pages: func(t *testing.T) map[string]fwuPage {
				p1 := append(fwuFiller(0, 99), fwuRel("v1.0.0", fwuLinux))
				return map[string]fwuPage{
					fwuPageURL(1): {status: ok, body: fwuJSON(t, p1), link: fwuNextLink},
					fwuPageURL(2): {status: ok, body: "[]"},
				}
			},
			wantCalls: 2, wantTag: "v1.0.0",
		},
		{
			name: "三页满且仍有 next，窗口内有候选按最高处理且不读第四页",
			pages: func(t *testing.T) map[string]fwuPage {
				p2 := append(fwuFiller(100, 99), fwuRel("v1.1.0", fwuLinux))
				p3 := append(fwuFiller(200, 99), fwuRel("v1.0.0", fwuLinux))
				return map[string]fwuPage{
					fwuPageURL(1): {status: ok, body: fwuJSON(t, fwuFiller(0, 100)), link: fwuNextLink},
					fwuPageURL(2): {status: ok, body: fwuJSON(t, p2), link: fwuNextLink},
					fwuPageURL(3): {status: ok, body: fwuJSON(t, p3), link: fwuNextLink},
				}
			},
			wantCalls: 3, wantTag: "v1.1.0",
		},
		{
			name: "三页满且仍有 next，无候选报检查范围不足",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{
					fwuPageURL(1): {status: ok, body: fwuJSON(t, fwuFiller(0, 100)), link: fwuNextLink},
					fwuPageURL(2): {status: ok, body: fwuJSON(t, fwuFiller(100, 100)), link: fwuNextLink},
					fwuPageURL(3): {status: ok, body: fwuJSON(t, fwuFiller(200, 100)), link: fwuNextLink},
				}
			},
			wantCalls: 3, wantErr: "检查范围不足",
		},
		{
			name: "三页满但无 next，无候选视为无本端发布",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{
					fwuPageURL(1): {status: ok, body: fwuJSON(t, fwuFiller(0, 100)), link: fwuNextLink},
					fwuPageURL(2): {status: ok, body: fwuJSON(t, fwuFiller(100, 100)), link: fwuNextLink},
					fwuPageURL(3): {status: ok, body: fwuJSON(t, fwuFiller(200, 100))},
				}
			},
			wantCalls: 3,
		},
		{
			name: "第二页失败不使用第一页的部分结果",
			pages: func(t *testing.T) map[string]fwuPage {
				p1 := append(fwuFiller(0, 99), fwuRel("v1.0.0", fwuLinux))
				return map[string]fwuPage{
					fwuPageURL(1): {status: ok, body: fwuJSON(t, p1), link: fwuNextLink},
					fwuPageURL(2): {status: http.StatusInternalServerError, body: "oops"},
				}
			},
			wantCalls: 2, wantErr: "500",
		},
		{
			name: "限流 403",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{fwuPageURL(1): {status: http.StatusForbidden, body: `{"message":"API rate limit exceeded"}`}}
			},
			wantCalls: 1, wantErr: "403",
		},
		{
			name: "限流 429",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{fwuPageURL(1): {status: http.StatusTooManyRequests, body: "[]"}}
			},
			wantCalls: 1, wantErr: "429",
		},
		{
			name: "非数组响应",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{fwuPageURL(1): {status: ok, body: `{"tag_name":"v9.0.0"}`}}
			},
			wantCalls: 1, wantErr: "解析更新信息失败",
		},
		{
			name: "顶层 null",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{fwuPageURL(1): {status: ok, body: "null"}}
			},
			wantCalls: 1, wantErr: "解析更新信息失败",
		},
		{
			name: "条目结构错误（null 元素）",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{fwuPageURL(1): {status: ok, body: "[null]"}}
			},
			wantCalls: 1, wantErr: "结构异常",
		},
		{
			name: "条目字段类型错误",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{fwuPageURL(1): {status: ok, body: `[{"tag_name":"v1.0.0","assets":"bad"}]`}}
			},
			wantCalls: 1, wantErr: "解析更新信息失败",
		},
		{
			name: "缺少版本号",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{fwuPageURL(1): {status: ok, body: `[{"draft":false}]`}}
			},
			wantCalls: 1, wantErr: "缺少版本号",
		},
		{
			name: "body 为 null 合法",
			pages: func(t *testing.T) map[string]fwuPage {
				return map[string]fwuPage{fwuPageURL(1): {status: ok, body: `[{"tag_name":"v1.0.0","draft":false,"prerelease":false,"body":null,"assets":[{"name":"fan-web-server-linux-amd64","browser_download_url":"https://github.com/a/b","size":3}]}]`}}
			},
			wantCalls: 1, wantTag: "v1.0.0",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			list, _ := fwuInstall(t, tc.pages(t))
			got, err := fwuPickServerRelease("linux", "amd64")
			calls := list.calls()
			if len(calls) != tc.wantCalls {
				t.Fatalf("期望 %d 次列表请求，got %d: %v", tc.wantCalls, len(calls), calls)
			}
			for i, u := range calls {
				if u != fwuPageURL(i+1) {
					t.Fatalf("第 %d 次请求 URL 应为 %s，got %s", i+1, fwuPageURL(i+1), u)
				}
				if list.headers[i].Get("User-Agent") != "fan-web-updater" || list.headers[i].Get("Accept") != "application/vnd.github+json" {
					t.Fatalf("请求头未沿用 User-Agent/Accept: %v", list.headers[i])
				}
			}
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("期望错误含 %q，got release=%+v err=%v", tc.wantErr, got, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("意外错误: %v", err)
			}
			if tc.wantTag == "" {
				if got != nil {
					t.Fatalf("期望无本端发布，got %s", got.TagName)
				}
				return
			}
			if got == nil || got.TagName != tc.wantTag {
				t.Fatalf("期望 %s，got %+v", tc.wantTag, got)
			}
		})
	}
}

// TestFWUFetchCancelledByBudget 覆盖取消：列表请求超出总预算即按检查失败处理。
func TestFWUFetchCancelledByBudget(t *testing.T) {
	list, _ := fwuInstall(t, map[string]fwuPage{})
	list.block = true
	fwuListBudget = 50 * time.Millisecond
	start := time.Now()
	got, err := fwuPickServerRelease("linux", "amd64")
	if err == nil || got != nil {
		t.Fatalf("超出预算必须失败，got release=%+v err=%v", got, err)
	}
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("期望包装 context.DeadlineExceeded，got %v", err)
	}
	if elapsed := time.Since(start); elapsed > 5*time.Second {
		t.Fatalf("总预算未生效，耗时 %v", elapsed)
	}
	if _, err := CheckUpdate("v1.0.0"); err == nil {
		t.Fatal("CheckUpdate 在取消时必须返回错误")
	}
}

func fwuPlatformAsset() string {
	return fwuServerAssetName(runtime.GOOS, runtime.GOARCH)
}

func TestFWUCheckUpdate(t *testing.T) {
	plat := fwuPlatformAsset()
	cases := []struct {
		name       string
		current    string
		releases   []githubRelease
		wantUpdate bool
		wantLatest string
		wantErr    string
	}{
		{name: "有更新", current: "v1.5.4", releases: []githubRelease{fwuRel("v1.6.0", plat, fwuSums), fwuRel("v1.5.5", fwuAPK, fwuSums)}, wantUpdate: true, wantLatest: "v1.6.0"},
		{name: "相同版本不提示", current: "v1.6.0", releases: []githubRelease{fwuRel("v1.6.0", plat, fwuSums)}, wantLatest: "v1.6.0"},
		{name: "较旧发布不提示", current: "v1.7.0", releases: []githubRelease{fwuRel("v1.6.0", plat, fwuSums)}, wantLatest: "v1.6.0"},
		{name: "无本端发布 latest 为空", current: "v1.5.4", releases: []githubRelease{fwuRel("v1.5.5", fwuAPK, fwuSums)}, wantLatest: ""},
		{name: "缺校验和仍显示目标版本", current: "v1.5.4", releases: []githubRelease{fwuRel("v1.6.0", plat)}, wantUpdate: true, wantLatest: "v1.6.0"},
		{name: "dev 版本有更新", current: "dev", releases: []githubRelease{fwuRel("v1.6.0", plat)}, wantUpdate: true, wantLatest: "v1.6.0"},
		{name: "重复资产报错", current: "v1.5.4", releases: []githubRelease{fwuRel("v1.6.0", plat, plat)}, wantErr: "重复"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fwuInstall(t, map[string]fwuPage{fwuPageURL(1): {status: http.StatusOK, body: fwuJSON(t, tc.releases)}})
			got, err := CheckUpdate(tc.current)
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("期望错误含 %q，got %+v %v", tc.wantErr, got, err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if got.HasUpdate != tc.wantUpdate || got.LatestVersion != tc.wantLatest || got.CurrentVersion != tc.current {
				t.Fatalf("got %+v，期望 has_update=%v latest=%q", got, tc.wantUpdate, tc.wantLatest)
			}
			if tc.wantLatest == "" && got.ReleaseNotes != "" {
				t.Fatalf("无本端发布时 release_notes 应为空，got %q", got.ReleaseNotes)
			}
			if tc.wantLatest != "" && got.ReleaseNotes != "notes "+tc.wantLatest {
				t.Fatalf("release_notes 应来自同一 Release，got %q", got.ReleaseNotes)
			}
			if tc.wantUpdate {
				if got.DownloadURL != fwuAsset(plat).BrowserDownloadURL || got.DownloadSize != 7 {
					t.Fatalf("下载信息应来自本端资产，got %+v", got)
				}
			} else if got.DownloadURL != "" {
				t.Fatalf("无更新时不应返回下载地址，got %q", got.DownloadURL)
			}
		})
	}
}

// TestFWUPerformUpdateFor 覆盖执行前复核：所有用例都在下载前返回或只命中拦截传输，绝不实际下载或替换。
func TestFWUPerformUpdateFor(t *testing.T) {
	plat := fwuPlatformAsset()
	isWindows := runtime.GOOS == "windows"
	cases := []struct {
		name         string
		current      string
		expected     string
		releases     []githubRelease
		wantIs       error
		wantErr      string
		wantDownload bool
	}{
		{name: "检查后换版：确认 v1.6.0 但列表已是 v1.7.0", current: "v1.5.0", expected: "v1.6.0", releases: []githubRelease{fwuRel("v1.7.0", plat, fwuSums), fwuRel("v1.6.0", plat, fwuSums)}, wantIs: ErrReleaseChanged},
		{name: "确认后已无候选", current: "v1.5.0", expected: "v1.6.0", releases: []githubRelease{fwuRel("v1.6.0", fwuAPK, fwuSums)}, wantIs: ErrReleaseChanged},
		{name: "确认版本被撤为预发布", current: "v1.5.0", expected: "v1.6.0", releases: func() []githubRelease {
			r := fwuRel("v1.6.0", plat, fwuSums)
			r.Prerelease = true
			return []githubRelease{r, fwuRel("v1.5.5", plat, fwuSums)}
		}(), wantIs: ErrReleaseChanged},
		{name: "空确认旧请求无候选", current: "v1.5.0", releases: []githubRelease{fwuRel("v1.6.0", fwuAPK)}, wantErr: "未找到适用于当前平台"},
		{name: "相同版本", current: "v1.6.0", expected: "v1.6.0", releases: []githubRelease{fwuRel("v1.6.0", plat, fwuSums)}, wantErr: "已是最新版本"},
		{name: "较旧版本（旧请求）", current: "v1.7.0", releases: []githubRelease{fwuRel("v1.6.0", plat, fwuSums)}, wantErr: "已是最新版本"},
		{name: "重复资产", current: "v1.5.0", expected: "v1.6.0", releases: []githubRelease{fwuRel("v1.6.0", plat, plat, fwuSums)}, wantErr: "重复的更新包"},
		{name: "缺校验和在下载前拒绝", current: "v1.5.0", expected: "v1.6.0", releases: []githubRelease{fwuRel("v1.6.0", plat)}, wantErr: "SHA256SUMS"},
		{name: "确认一致进入下载（拦截）", current: "v1.5.0", expected: "v1.6.0", releases: []githubRelease{fwuRel("v1.6.0", plat, fwuSums)}, wantErr: "下载失败", wantDownload: true},
		{name: "空确认旧请求重新选择后进入下载（拦截）", current: "v1.5.0", releases: []githubRelease{fwuRel("v1.6.0", plat, fwuSums), fwuRel("v1.6.1", fwuAPK)}, wantErr: "下载失败", wantDownload: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, dl := fwuInstall(t, map[string]fwuPage{fwuPageURL(1): {status: http.StatusOK, body: fwuJSON(t, tc.releases)}})
			err := PerformUpdateFor(tc.current, tc.expected)
			if err == nil {
				t.Fatal("测试场景均不应成功替换")
			}
			reachedDownloadStage := tc.wantDownload || tc.wantErr == "SHA256SUMS"
			switch {
			case tc.wantIs != nil:
				if !errors.Is(err, tc.wantIs) {
					t.Fatalf("期望 %v，got %v", tc.wantIs, err)
				}
			case isWindows && reachedDownloadStage:
				// Windows 禁自替换保留：不下载即返回。
				if !strings.Contains(err.Error(), "Windows") {
					t.Fatalf("Windows 应拒绝自动更新，got %v", err)
				}
			default:
				if !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("期望错误含 %q，got %v", tc.wantErr, err)
				}
			}
			calls := dl.calls()
			if tc.wantDownload && !isWindows {
				if len(calls) != 1 || calls[0] != fwuAsset(plat).BrowserDownloadURL {
					t.Fatalf("应只请求同一 Release 的本端资产一次，got %v", calls)
				}
			} else if len(calls) != 0 {
				t.Fatalf("该分支不得进入下载，got %v", calls)
			}
			if execPath, err := os.Executable(); err == nil {
				if _, err := os.Lstat(execPath + ".new"); !os.IsNotExist(err) {
					t.Fatalf("不应残留 .new 临时文件，got %v", err)
				}
				if _, err := os.Lstat(execPath + ".old"); !os.IsNotExist(err) {
					t.Fatalf("测试不得实际替换可执行文件，got %v", err)
				}
			}
		})
	}
}

// TestFWUPerformUpdateLegacyDelegates 旧入口 PerformUpdate 等价于空确认：同样重新选择并复核。
func TestFWUPerformUpdateLegacyDelegates(t *testing.T) {
	_, dl := fwuInstall(t, map[string]fwuPage{fwuPageURL(1): {status: http.StatusOK, body: fwuJSON(t, []githubRelease{fwuRel("v1.6.0", fwuPlatformAsset(), fwuSums)})}})
	if err := PerformUpdate("v1.6.0"); err == nil || !strings.Contains(err.Error(), "已是最新版本") {
		t.Fatalf("期望已是最新版本，got %v", err)
	}
	if len(dl.calls()) != 0 {
		t.Fatalf("不应下载，got %v", dl.calls())
	}
}

// TestFWUPerformUpdateForBusy 已有更新进行中时立即失败，不读取列表。
func TestFWUPerformUpdateForBusy(t *testing.T) {
	list, _ := fwuInstall(t, map[string]fwuPage{})
	if !performUpdateMu.TryLock() {
		t.Fatal("测试前锁不应被占用")
	}
	defer performUpdateMu.Unlock()
	if err := PerformUpdateFor("v1.0.0", "v1.6.0"); err == nil || !strings.Contains(err.Error(), "更新已在进行中") {
		t.Fatalf("期望更新已在进行中，got %v", err)
	}
	if len(list.calls()) != 0 {
		t.Fatalf("持锁失败时不应读取列表，got %v", list.calls())
	}
}

func TestFWUServerAssetName(t *testing.T) {
	cases := map[[2]string]string{
		{"linux", "amd64"}:   "fan-web-server-linux-amd64",
		{"linux", "arm64"}:   "fan-web-server-linux-arm64",
		{"darwin", "arm64"}:  "fan-web-server-darwin-arm64",
		{"windows", "amd64"}: "fan-web-server-windows-amd64.exe",
	}
	for in, want := range cases {
		if got := fwuServerAssetName(in[0], in[1]); got != want {
			t.Fatalf("fwuServerAssetName(%s,%s)=%s want %s", in[0], in[1], got, want)
		}
	}
}

// TestFWUVerifySHA256UsesInterceptedTransport 校验和与二进制共用下载拦截传输：
// 获取失败即失败关闭，且测试中绝不发起真实网络请求。
func TestFWUVerifySHA256UsesInterceptedTransport(t *testing.T) {
	_, dl := fwuInstall(t, map[string]fwuPage{})
	filePath := writeTestBinary(t, []byte("x"))
	err := verifySHA256(filePath, fwuLinux, "https://github.com/1781415302/fan-web/releases/download/v1.6.0/SHA256SUMS.txt")
	if err == nil {
		t.Fatal("校验和获取失败必须失败关闭")
	}
	if len(dl.calls()) != 1 {
		t.Fatalf("校验和请求应走拦截传输，got %v", dl.calls())
	}
}
