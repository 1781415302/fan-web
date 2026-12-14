package handlers

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gin-gonic/gin"

	"fan-web/services"
	"fan-web/utils"
)

// fwuEnvelope 是统一响应信封 {code,message,data}。
type fwuEnvelope struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data"`
}

// fwuStubPerform 替换 services 入口为桩，记录调用，禁止实际下载与替换。
func fwuStubPerform(t *testing.T, ret error) *[]string {
	t.Helper()
	var calls []string
	old := fwuPerformUpdateFor
	fwuPerformUpdateFor = func(currentVersion, expectedVersion string) error {
		calls = append(calls, currentVersion+"|"+expectedVersion)
		return ret
	}
	t.Cleanup(func() { fwuPerformUpdateFor = old })
	return &calls
}

func fwuDoPerform(t *testing.T, body string, nilBody bool) fwuEnvelope {
	t.Helper()
	gin.SetMode(gin.TestMode)
	router := gin.New()
	handler := NewUpdateHandler("v1.5.0")
	router.POST("/api/admin/update/perform", handler.Perform)
	var req *http.Request
	if nilBody {
		req = httptest.NewRequest(http.MethodPost, "/api/admin/update/perform", nil)
	} else {
		req = httptest.NewRequest(http.MethodPost, "/api/admin/update/perform", strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
	}
	rec := httptest.NewRecorder()
	router.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("业务响应 HTTP 状态应为 200，got %d", rec.Code)
	}
	var env fwuEnvelope
	if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
		t.Fatalf("响应不是 JSON 信封: %v body=%s", err, rec.Body.String())
	}
	return env
}

func TestFWUPerformRequestBody(t *testing.T) {
	cases := []struct {
		name       string
		body       string
		nilBody    bool
		wantCode   int
		wantCalled string // 期望传给服务层的 "current|expected"；空表示不得调用
	}{
		{name: "无请求体（旧客户端）", nilBody: true, wantCode: utils.CodeSuccess, wantCalled: "v1.5.0|"},
		{name: "空请求体（旧客户端）", body: "", wantCode: utils.CodeSuccess, wantCalled: "v1.5.0|"},
		{name: "空白请求体", body: " \t\r\n ", wantCode: utils.CodeSuccess, wantCalled: "v1.5.0|"},
		{name: "空对象", body: "{}", wantCode: utils.CodeSuccess, wantCalled: "v1.5.0|"},
		{name: "携带确认版本", body: `{"expected_version":"v1.6.0"}`, wantCode: utils.CodeSuccess, wantCalled: "v1.5.0|v1.6.0"},
		{name: "显式 null", body: `{"expected_version":null}`, wantCode: utils.CodeInvalidParams},
		{name: "显式空串", body: `{"expected_version":""}`, wantCode: utils.CodeInvalidParams},
		{name: "未知字段", body: `{"expected_version":"v1.6.0","force":true}`, wantCode: utils.CodeInvalidParams},
		{name: "仅未知字段", body: `{"version":"v1.6.0"}`, wantCode: utils.CodeInvalidParams},
		{name: "非字符串", body: `{"expected_version":160}`, wantCode: utils.CodeInvalidParams},
		{name: "非法 tag 缺 v", body: `{"expected_version":"1.6.0"}`, wantCode: utils.CodeInvalidParams},
		{name: "非法 tag 两段", body: `{"expected_version":"v1.6"}`, wantCode: utils.CodeInvalidParams},
		{name: "非法 tag 前导零", body: `{"expected_version":"v1.06.0"}`, wantCode: utils.CodeInvalidParams},
		{name: "非法 tag 预发布后缀", body: `{"expected_version":"v1.6.0-rc1"}`, wantCode: utils.CodeInvalidParams},
		{name: "非法 tag 段超上限", body: `{"expected_version":"v2147483648.0.0"}`, wantCode: utils.CodeInvalidParams},
		{name: "JSON 格式错误", body: `{"expected_version":`, wantCode: utils.CodeInvalidParams},
		{name: "数组", body: `["v1.6.0"]`, wantCode: utils.CodeInvalidParams},
		{name: "顶层 null", body: "null", wantCode: utils.CodeInvalidParams},
		{name: "尾随数据", body: `{"expected_version":"v1.6.0"} {}`, wantCode: utils.CodeInvalidParams},
		{name: "请求体过大", body: `{"expected_version":"` + strings.Repeat("v", 5000) + `"}`, wantCode: utils.CodeInvalidParams},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			calls := fwuStubPerform(t, nil)
			env := fwuDoPerform(t, tc.body, tc.nilBody)
			if env.Code != tc.wantCode {
				t.Fatalf("期望 code=%d，got %d message=%q", tc.wantCode, env.Code, env.Message)
			}
			if tc.wantCalled == "" {
				if len(*calls) != 0 {
					t.Fatalf("参数错误不得调用更新，got %v", *calls)
				}
				if string(env.Data) != "null" {
					t.Fatalf("错误信封 data 应为 null，got %s", env.Data)
				}
				return
			}
			if len(*calls) != 1 || (*calls)[0] != tc.wantCalled {
				t.Fatalf("期望调用 %q 一次，got %v", tc.wantCalled, *calls)
			}
			var data struct {
				Message string `json:"message"`
				Hint    string `json:"hint"`
			}
			if err := json.Unmarshal(env.Data, &data); err != nil || data.Message == "" || data.Hint == "" {
				t.Fatalf("成功响应应含 message/hint，got %s err=%v", env.Data, err)
			}
		})
	}
}

func TestFWUPerformErrorEnvelope(t *testing.T) {
	cases := []struct {
		name     string
		ret      error
		wantCode int
		wantMsg  string
	}{
		{name: "过期确认（哨兵）", ret: services.ErrReleaseChanged, wantCode: utils.CodeInvalidParams, wantMsg: services.ErrReleaseChanged.Error()},
		{name: "过期确认（包装）", ret: fmt.Errorf("复核: %w", services.ErrReleaseChanged), wantCode: utils.CodeInvalidParams, wantMsg: "重新检查"},
		{name: "已是最新版本", ret: errors.New("已是最新版本"), wantCode: utils.CodeInvalidParams, wantMsg: "已是最新版本"},
		{name: "实际执行错误", ret: errors.New("下载失败: boom"), wantCode: utils.CodeInternal, wantMsg: "下载失败"},
		{name: "检查范围不足属于执行错误", ret: errors.New("检查范围不足"), wantCode: utils.CodeInternal, wantMsg: "检查范围不足"},
		{name: "更新进行中", ret: errors.New("更新已在进行中，请勿重复触发"), wantCode: utils.CodeInternal, wantMsg: "更新已在进行中"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			calls := fwuStubPerform(t, tc.ret)
			env := fwuDoPerform(t, `{"expected_version":"v1.6.0"}`, false)
			if env.Code != tc.wantCode || !strings.Contains(env.Message, tc.wantMsg) {
				t.Fatalf("期望 code=%d message 含 %q，got code=%d message=%q", tc.wantCode, tc.wantMsg, env.Code, env.Message)
			}
			if string(env.Data) != "null" {
				t.Fatalf("错误信封 data 应为 null，got %s", env.Data)
			}
			if len(*calls) != 1 {
				t.Fatalf("应调用服务层一次，got %v", *calls)
			}
		})
	}
}

func TestFWUCheckEnvelope(t *testing.T) {
	gin.SetMode(gin.TestMode)
	cases := []struct {
		name      string
		result    *services.UpdateCheckResult
		err       error
		wantError string
		wantKeys  map[string]any
	}{
		{
			name:      "检查失败放入 data.error 且不报已最新",
			err:       errors.New("最近 300 条发布中未找到当前平台的正式版本，检查范围不足"),
			wantError: "检查范围不足",
			wantKeys:  map[string]any{"has_update": false, "latest_version": "", "current_version": "v1.5.0"},
		},
		{
			name:      "限流失败",
			err:       errors.New("更新服务器返回异常: 429"),
			wantError: "429",
			wantKeys:  map[string]any{"has_update": false, "latest_version": ""},
		},
		{
			name:     "无本端发布 latest_version 为空",
			result:   &services.UpdateCheckResult{CurrentVersion: "v1.5.0"},
			wantKeys: map[string]any{"has_update": false, "latest_version": "", "stale_old": false},
		},
		{
			name:     "有更新",
			result:   &services.UpdateCheckResult{CurrentVersion: "v1.5.0", LatestVersion: "v1.6.0", HasUpdate: true, DownloadURL: "https://x/y", DownloadSize: 3},
			wantKeys: map[string]any{"has_update": true, "latest_version": "v1.6.0", "download_url": "https://x/y"},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			old := fwuCheckUpdate
			fwuCheckUpdate = func(string) (*services.UpdateCheckResult, error) { return tc.result, tc.err }
			t.Cleanup(func() { fwuCheckUpdate = old })
			router := gin.New()
			router.GET("/api/admin/update/check", NewUpdateHandler("v1.5.0").Check)
			rec := httptest.NewRecorder()
			router.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/admin/update/check", nil))
			var env struct {
				Code int            `json:"code"`
				Data map[string]any `json:"data"`
			}
			if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
				t.Fatal(err)
			}
			if env.Code != utils.CodeSuccess {
				t.Fatalf("Check 沿用 code=0 信封，got %d", env.Code)
			}
			for k, v := range tc.wantKeys {
				if env.Data[k] != v {
					t.Fatalf("data.%s 期望 %v，got %v（data=%v）", k, v, env.Data[k], env.Data)
				}
			}
			if tc.wantError != "" {
				msg, _ := env.Data["error"].(string)
				if !strings.Contains(msg, tc.wantError) {
					t.Fatalf("data.error 应含 %q，got %q", tc.wantError, msg)
				}
				if _, ok := env.Data["stale_old"]; !ok {
					t.Fatal("失败信封仍须包含 stale_old")
				}
			} else if _, ok := env.Data["error"]; ok {
				t.Fatalf("成功时不应有 data.error，got %v", env.Data["error"])
			}
		})
	}
}
