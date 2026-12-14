package handlers

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"

	"github.com/gin-gonic/gin"

	"fan-web/services"
	"fan-web/utils"
)

// fwuCheckUpdate / fwuPerformUpdateFor 指向 services 的更新入口；测试替换为桩以禁止真实网络与替换。
var (
	fwuCheckUpdate      = services.CheckUpdate
	fwuPerformUpdateFor = services.PerformUpdateFor
)

// fwuMaxPerformBodyBytes 限制 Perform 请求体大小；合法请求体只含一个版本号字段。
const fwuMaxPerformBodyBytes = 4 << 10

// fwuExpectedTagPattern 与服务端发布筛选一致的标准标签 vX.Y.Z（每段 0 或非 0 开头的十进制）。
var fwuExpectedTagPattern = regexp.MustCompile(`^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$`)

type UpdateHandler struct {
	version func() string
}

func NewUpdateHandler(version string) *UpdateHandler {
	v := version
	if v == "" {
		v = "dev"
	}
	return &UpdateHandler{version: func() string { return v }}
}

func NewUpdateHandlerWithFunc(fn func() string) *UpdateHandler {
	if fn == nil {
		fn = func() string { return "dev" }
	}
	return &UpdateHandler{version: fn}
}

func (h *UpdateHandler) currentVersion() string {
	if h.version == nil {
		return "dev"
	}
	return h.version()
}

func (h *UpdateHandler) Check(c *gin.Context) {
	cv := h.currentVersion()
	result, err := fwuCheckUpdate(cv)
	if err != nil {
		// 检查失败（含限流、结构错误、检查范围不足）统一放进 data.error，绝不误报已最新。
		c.JSON(http.StatusOK, gin.H{
			"code":    0,
			"message": "ok",
			"data": gin.H{
				"has_update":      false,
				"current_version": cv,
				"latest_version":  "",
				"release_notes":   "",
				"error":           fwuCheckErrorMessage(err),
				"stale_old":       services.HasStaleUpdateBackup(),
			},
		})
		return
	}
	utils.Success(c, result)
}

// alreadyLatestMsg 与 services.PerformUpdate 返回的“已是最新版本”措辞保持一致。
// 若将来 services 改为返回哨兵错误（如 services.ErrAlreadyLatest），
// 此处应改用 errors.Is(err, services.ErrAlreadyLatest) 以彻底解耦，避免措辞漂移。
const alreadyLatestMsg = "已是最新版本"

// fwuCheckErrorMessage 把检查失败转换为 data.error 文案，保留服务层的具体原因。
func fwuCheckErrorMessage(err error) string {
	msg := strings.TrimSpace(err.Error())
	if msg == "" {
		return "无法连接更新服务器"
	}
	return msg
}

// fwuValidExpectedTag 校验确认版本为标准 vX.Y.Z 且每段不超过 2147483647。
func fwuValidExpectedTag(tag string) bool {
	m := fwuExpectedTagPattern.FindStringSubmatch(tag)
	if m == nil {
		return false
	}
	for _, part := range m[1:] {
		if _, err := strconv.ParseInt(part, 10, 32); err != nil {
			return false
		}
	}
	return true
}

// fwuParseExpectedVersion 解析 Perform 请求体：空体（或 {}）返回空串表示旧客户端；
// 只允许 {expected_version:string}，显式 null/空串、未知字段、非法 tag 或非单个 JSON 对象均报错。
func fwuParseExpectedVersion(c *gin.Context) (string, error) {
	if c.Request.Body == nil {
		return "", nil
	}
	data, err := io.ReadAll(io.LimitReader(c.Request.Body, fwuMaxPerformBodyBytes+1))
	if err != nil {
		return "", fmt.Errorf("读取请求体失败")
	}
	if len(data) > fwuMaxPerformBodyBytes {
		return "", fmt.Errorf("请求体过大")
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return "", nil
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	var fields map[string]json.RawMessage
	if err := dec.Decode(&fields); err != nil || fields == nil {
		return "", fmt.Errorf("请求体格式错误")
	}
	if _, err := dec.Token(); err != io.EOF {
		return "", fmt.Errorf("请求体格式错误")
	}
	for key := range fields {
		if key != "expected_version" {
			return "", fmt.Errorf("不支持的字段: %s", key)
		}
	}
	raw, ok := fields["expected_version"]
	if !ok {
		return "", nil
	}
	if strings.TrimSpace(string(raw)) == "null" {
		return "", fmt.Errorf("expected_version 不能为空")
	}
	var expected string
	if err := json.Unmarshal(raw, &expected); err != nil {
		return "", fmt.Errorf("expected_version 必须为字符串")
	}
	if expected == "" {
		return "", fmt.Errorf("expected_version 不能为空")
	}
	if !fwuValidExpectedTag(expected) {
		return "", fmt.Errorf("expected_version 不是合法的版本号")
	}
	return expected, nil
}

func (h *UpdateHandler) Perform(c *gin.Context) {
	expected, err := fwuParseExpectedVersion(c)
	if err != nil {
		utils.Error(c, utils.CodeInvalidParams, err.Error())
		return
	}
	cv := h.currentVersion()
	if err := fwuPerformUpdateFor(cv, expected); err != nil {
		// 过期确认（目标版本变更或已无候选）属于需重新检查的参数类错误，与实际执行失败区分。
		if errors.Is(err, services.ErrReleaseChanged) {
			utils.Error(c, utils.CodeInvalidParams, err.Error())
			return
		}
		msg := strings.TrimSpace(err.Error())
		if msg == alreadyLatestMsg {
			utils.Error(c, utils.CodeInvalidParams, err.Error())
			return
		}
		utils.Error(c, utils.CodeInternal, err.Error())
		return
	}
	utils.Success(c, gin.H{
		"message": "更新完成，正在重启...",
		"hint":    "如果未使用进程管理器（systemd/nohup），请手动重启服务",
	})
}

func (h *UpdateHandler) Version(c *gin.Context) {
	utils.Success(c, gin.H{"version": h.currentVersion()})
}
