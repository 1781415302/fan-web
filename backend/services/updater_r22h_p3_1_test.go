package services

import (
	"fmt"
	"net/http"
	"strings"
	"testing"
)

// ---------------------------------------------------------------------------
// R22H P3_1：Release 列表元素结构异常（assets 为 null/缺失等）必须按检查失败，
// 不得静默跳过较高版本而回落到较旧版本、误报“已是最新”（方案 4.5 / 5.9：结构错误均按检查失败）。
// ---------------------------------------------------------------------------

func r22hAssetJSON(name string) string {
	return fmt.Sprintf(`{"name":%q,"browser_download_url":"https://github.com/1781415302/fan-web/releases/download/x/%s","size":7}`, name, name)
}

// r22hCompleteRelease 结构完整的发布元素。
func r22hCompleteRelease(tag string) string {
	return fmt.Sprintf(`{"tag_name":%q,"draft":false,"prerelease":false,"body":"notes %s","assets":[%s]}`, tag, tag, r22hAssetJSON(fwuPlatformAsset()))
}

func r22hInstallList(t *testing.T, body string) *fwuRecordingTransport {
	t.Helper()
	_, dl := fwuInstall(t, map[string]fwuPage{fwuPageURL(1): {status: http.StatusOK, body: body}})
	return dl
}

// TestR22H_P3_1MalformedNewerReleaseFailsCheck 审查场景：当前 v1.7.0，列表含 assets 异常的 v2.0.0 与完整的 v1.7.0。
// 必须返回检查失败（error），不得返回 HasUpdate=false/LatestVersion=v1.7.0；执行入口共用的筛选同样失败。
func TestR22H_P3_1MalformedNewerReleaseFailsCheck(t *testing.T) {
	plat := fwuPlatformAsset()
	good := r22hAssetJSON(plat)
	cases := []struct {
		name  string
		newer string
	}{
		{"assets 为 null（审查场景）", `{"tag_name":"v2.0.0","draft":false,"prerelease":false,"body":"x","assets":null}`},
		{"assets 缺失", `{"tag_name":"v2.0.0","draft":false,"prerelease":false,"body":"x"}`},
		{"draft 为 null", `{"tag_name":"v2.0.0","draft":null,"prerelease":false,"body":"x","assets":[` + good + `]}`},
		{"prerelease 缺失", `{"tag_name":"v2.0.0","draft":false,"body":"x","assets":[` + good + `]}`},
		{"附件元素为 null", `{"tag_name":"v2.0.0","draft":false,"prerelease":false,"body":"x","assets":[null]}`},
		{"附件缺少 size", fmt.Sprintf(`{"tag_name":"v2.0.0","draft":false,"prerelease":false,"body":"x","assets":[{"name":%q,"browser_download_url":"https://github.com/a/b"}]}`, plat)},
		{"附件 name 为 null", `{"tag_name":"v2.0.0","draft":false,"prerelease":false,"body":"x","assets":[{"name":null,"browser_download_url":"https://github.com/a/b","size":7}]}`},
		{"附件缺少下载地址", fmt.Sprintf(`{"tag_name":"v2.0.0","draft":false,"prerelease":false,"body":"x","assets":[{"name":%q,"size":7}]}`, plat)},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			body := "[" + tc.newer + "," + r22hCompleteRelease("v1.7.0") + "]"
			dl := r22hInstallList(t, body)
			got, err := CheckUpdate("v1.7.0")
			if err == nil {
				t.Fatalf("结构异常必须按检查失败，got %+v err=nil", got)
			}
			if got != nil {
				t.Fatalf("检查失败不得返回结果，got %+v", got)
			}
			if !strings.Contains(err.Error(), "结构") {
				t.Fatalf("错误应指明结构异常，got %v", err)
			}
			rel, err := fwuPickServerRelease("linux", "amd64")
			if err == nil || rel != nil {
				t.Fatalf("执行入口共用的筛选也必须失败，got release=%+v err=%v", rel, err)
			}
			if calls := dl.calls(); len(calls) != 0 {
				t.Fatalf("检查失败不得下载: %v", calls)
			}
		})
	}
}

// TestR22H_P3_1WellFormedReleasesUnchanged 守卫：结构完整时有更新/已最新照旧；body 为 null 或缺失、
// assets 为空数组属合法结构（空数组发布按“缺本端产物”跳过，不报错）。
func TestR22H_P3_1WellFormedReleasesUnchanged(t *testing.T) {
	cases := []struct {
		name       string
		body       string
		wantUpdate bool
		wantLatest string
	}{
		{"有更新", "[" + r22hCompleteRelease("v2.0.0") + "," + r22hCompleteRelease("v1.7.0") + "]", true, "v2.0.0"},
		{"已是最新", "[" + r22hCompleteRelease("v1.7.0") + "]", false, "v1.7.0"},
		{"较高版本 assets 为空数组按缺产物跳过", `[{"tag_name":"v2.0.0","draft":false,"prerelease":false,"body":"x","assets":[]},` + r22hCompleteRelease("v1.7.0") + "]", false, "v1.7.0"},
		{"body 为 null 合法", `[{"tag_name":"v2.0.0","draft":false,"prerelease":false,"body":null,"assets":[` + r22hAssetJSON(fwuPlatformAsset()) + "]}]", true, "v2.0.0"},
		{"body 缺失合法", `[{"tag_name":"v2.0.0","draft":false,"prerelease":false,"assets":[` + r22hAssetJSON(fwuPlatformAsset()) + "]}]", true, "v2.0.0"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r22hInstallList(t, tc.body)
			got, err := CheckUpdate("v1.7.0")
			if err != nil {
				t.Fatalf("结构完整不应失败: %v", err)
			}
			if got.HasUpdate != tc.wantUpdate || got.LatestVersion != tc.wantLatest {
				t.Fatalf("got %+v，期望 has_update=%v latest=%q", got, tc.wantUpdate, tc.wantLatest)
			}
		})
	}
}
