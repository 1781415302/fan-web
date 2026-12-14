package services

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"strings"
	"time"
)

var ErrBangumiNotFound = errors.New("未找到该条目")
var (
	ErrBangumiUnauthorized = errors.New("Bangumi 令牌无效")
	ErrBangumiRateLimited  = errors.New("Bangumi 请求过于频繁")
	ErrBangumiBadRequest   = errors.New("Bangumi 请求无效")
)

const (
	bangumiBaseURL = "https://api.bgm.tv"
	bangumiUA      = "fan-web/1.0 (private anime library)"
	// maxBangumiResponseBytes 限制 Bangumi API 响应大小，防止异常响应无界占用内存。
	maxBangumiResponseBytes = 4 << 20 // 4 MiB
)

type BangumiSearchItem struct {
	ID       int    `json:"id"`
	Name     string `json:"name"`
	NameCn   string `json:"name_cn"`
	Summary  string `json:"summary"`
	EpsCount int    `json:"eps_count"`
	Cover    string `json:"cover"`
}

type BangumiSubjectInfo struct {
	ID            int      `json:"id"`
	Name          string   `json:"name"`
	NameCn        string   `json:"name_cn"`
	Summary       string   `json:"summary"`
	Cover         string   `json:"cover"`
	TotalEpisodes int      `json:"total_episodes"`
	Aliases       []string `json:"-"`
	Platform      string   `json:"-"`
}

type bgmSearchResponse struct {
	List []bgmSearchRaw `json:"list"`
}

type bgmSearchRaw struct {
	ID       int       `json:"id"`
	Name     string    `json:"name"`
	NameCn   string    `json:"name_cn"`
	Summary  string    `json:"summary"`
	EpsCount int       `json:"eps_count"`
	Eps      int       `json:"eps"`
	Images   bgmImages `json:"images"`
}

type bgmSubjectRaw struct {
	ID            int             `json:"id"`
	Name          string          `json:"name"`
	NameCn        string          `json:"name_cn"`
	Summary       string          `json:"summary"`
	Images        bgmImages       `json:"images"`
	TotalEpisodes int             `json:"total_episodes"`
	Eps           int             `json:"eps"`
	Infobox       json.RawMessage `json:"infobox"`
	Platform      string          `json:"platform"`
}

type bgmImages struct {
	Large  string `json:"large"`
	Common string `json:"common"`
	Medium string `json:"medium"`
	Small  string `json:"small"`
	Grid   string `json:"grid"`
}

type BangumiService struct {
	client  *http.Client
	baseURL string
}

func NewBangumiService() *BangumiService {
	return &BangumiService{
		client: &http.Client{Timeout: 10 * time.Second},
	}
}

func (s *BangumiService) Search(keyword string) ([]BangumiSearchItem, error) {
	apiURL := s.endpoint(fmt.Sprintf("/search/subject/%s?type=2&responseGroup=small",
		url.PathEscape(strings.TrimSpace(keyword))))

	var response bgmSearchResponse
	if err := s.doRequest(apiURL, &response); err != nil {
		return nil, err
	}

	items := make([]BangumiSearchItem, 0, len(response.List))
	for _, item := range response.List {
		epsCount := item.EpsCount
		if epsCount <= 0 {
			epsCount = item.Eps
		}
		items = append(items, BangumiSearchItem{
			ID:       item.ID,
			Name:     item.Name,
			NameCn:   item.NameCn,
			Summary:  item.Summary,
			EpsCount: epsCount,
			Cover:    toHTTPS(pickCover(item.Images)),
		})
	}
	return items, nil
}

func (s *BangumiService) GetSubject(id int) (*BangumiSubjectInfo, error) {
	apiURL := s.endpoint(fmt.Sprintf("/v0/subjects/%d", id))

	var subject bgmSubjectRaw
	if err := s.doRequest(apiURL, &subject); err != nil {
		return nil, err
	}

	totalEpisodes := subject.TotalEpisodes
	if totalEpisodes <= 0 {
		totalEpisodes = subject.Eps
	}
	return &BangumiSubjectInfo{
		ID:            subject.ID,
		Name:          subject.Name,
		NameCn:        subject.NameCn,
		Summary:       subject.Summary,
		Cover:         toHTTPS(pickCover(subject.Images)),
		TotalEpisodes: totalEpisodes,
		Aliases:       parseInfoboxAliases(subject.Infobox),
		Platform:      subject.Platform,
	}, nil
}

func parseInfoboxAliases(raw json.RawMessage) []string {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || bytes.Equal(raw, []byte("null")) {
		return nil
	}
	var entries []struct {
		Key   string          `json:"key"`
		Value json.RawMessage `json:"value"`
	}
	if err := json.Unmarshal(raw, &entries); err != nil {
		return nil
	}
	var aliases []string
	for _, entry := range entries {
		if entry.Key != "别名" {
			continue
		}
		aliases = append(aliases, aliasesFromInfoboxValue(entry.Value)...)
	}
	return aliases
}

func aliasesFromInfoboxValue(raw json.RawMessage) []string {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || bytes.Equal(raw, []byte("null")) {
		return nil
	}
	switch raw[0] {
	case '"':
		var s string
		if err := json.Unmarshal(raw, &s); err != nil {
			return nil
		}
		s = strings.TrimSpace(s)
		if s == "" {
			return nil
		}
		return []string{s}
	case '[':
		var objs []struct {
			V string `json:"v"`
		}
		if err := json.Unmarshal(raw, &objs); err != nil {
			return nil
		}
		out := make([]string, 0, len(objs))
		for _, obj := range objs {
			v := strings.TrimSpace(obj.V)
			if v == "" {
				continue
			}
			out = append(out, v)
		}
		if len(out) == 0 {
			return nil
		}
		return out
	default:
		return nil
	}
}

const (
	subjectEpisodePageLimit    = 200
	episodeCollectionPageLimit = 1000
	// maxBangumiPages 限制单次分页拉取的最大页数，防止上游持续返回满页时无限循环/无界分配切片。
	maxBangumiPages = 100
)

// BangumiEpisode 是上游章节（本篇 type=0）的映射字段。
type BangumiEpisode struct {
	ID   int     `json:"id"`
	Ep   float64 `json:"ep"`
	Sort float64 `json:"sort"`
}

// BangumiEpisodeCollection 是用户章节收藏行。Type 2 = 看过。
type BangumiEpisodeCollection struct {
	Episode BangumiEpisode `json:"episode"`
	Type    int            `json:"type"`
}

type bgmEpisodePage struct {
	Data []BangumiEpisode `json:"data"`
}

type bgmEpisodeCollectionPage struct {
	Data []BangumiEpisodeCollection `json:"data"`
}

// SetBaseURL 把上游指到测试服务器。生产路径保持默认 https://api.bgm.tv。
func (s *BangumiService) SetBaseURL(baseURL string) {
	s.baseURL = strings.TrimRight(strings.TrimSpace(baseURL), "/")
}

func (s *BangumiService) endpoint(path string) string {
	base := bangumiBaseURL
	if s != nil && s.baseURL != "" {
		base = s.baseURL
	}
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	return strings.TrimRight(base, "/") + path
}

func (s *BangumiService) GetMe(token string) error {
	return s.doAuthRequest(http.MethodGet, "/v0/me", token, nil, &struct{}{})
}

// bangumiRequestGuard 多请求上游函数在实际发出每个请求前调用；返回非 nil 即中止且不发该请求。
// 同步层用它在请求之间复核绑定归属（及队列行/映射），解绑或换绑后旧身份未发出的请求不再发送。
type bangumiRequestGuard func() error

// guardedAuthRequest 先执行复核钩子（nil 表示不复核），通过后再发起认证请求。
func (s *BangumiService) guardedAuthRequest(guard bangumiRequestGuard, method, path, token string, body any, target interface{}) error {
	if guard != nil {
		if err := guard(); err != nil {
			return err
		}
	}
	return s.doAuthRequest(method, path, token, body, target)
}

func (s *BangumiService) ListSubjectEpisodes(token string, subjectID int) ([]BangumiEpisode, error) {
	return s.listSubjectEpisodes(token, subjectID, nil)
}

func (s *BangumiService) listSubjectEpisodes(token string, subjectID int, guard bangumiRequestGuard) ([]BangumiEpisode, error) {
	all := make([]BangumiEpisode, 0)
	offset := 0
	fullToCap := true
	for fetchPage := 0; fetchPage < maxBangumiPages; fetchPage++ {
		path := fmt.Sprintf("/v0/episodes?subject_id=%d&type=0&limit=%d&offset=%d",
			subjectID, subjectEpisodePageLimit, offset)
		var page bgmEpisodePage
		if err := s.guardedAuthRequest(guard, http.MethodGet, path, token, nil, &page); err != nil {
			return nil, err
		}
		all = append(all, page.Data...)
		if len(page.Data) < subjectEpisodePageLimit {
			fullToCap = false
			break
		}
		offset += len(page.Data)
	}
	if fullToCap {
		log.Printf("[Bangumi] subject %d 剧集分页持续满页，已在 %d 页上限停止拉取", subjectID, maxBangumiPages)
	}
	return all, nil
}

// ListPublicSubjectEpisodes 拉取条目本篇剧集列表（/v0/episodes?type=0，分页 limit=200），
// 无认证（请求不得带 Authorization 头）。端点为 OptionalHTTPBearer：
// NSFW 条目无 token 会 404（ErrBangumiNotFound），调用方按 P3 降级放行。
// 分页取尽（与 ListSubjectEpisodes 同策略）。
func (s *BangumiService) ListPublicSubjectEpisodes(subjectID int) ([]BangumiEpisode, error) {
	all := make([]BangumiEpisode, 0)
	offset := 0
	fullToCap := true
	for fetchPage := 0; fetchPage < maxBangumiPages; fetchPage++ {
		path := fmt.Sprintf("/v0/episodes?subject_id=%d&type=0&limit=%d&offset=%d",
			subjectID, subjectEpisodePageLimit, offset)
		var page bgmEpisodePage
		if err := s.doRequest(s.endpoint(path), &page); err != nil {
			return nil, err
		}
		all = append(all, page.Data...)
		if len(page.Data) < subjectEpisodePageLimit {
			fullToCap = false
			break
		}
		offset += len(page.Data)
	}
	if fullToCap {
		log.Printf("[Bangumi] subject %d 公开剧集分页持续满页，已在 %d 页上限停止拉取", subjectID, maxBangumiPages)
	}
	return all, nil
}

func (s *BangumiService) EnsureCollection(token string, subjectID int) error {
	return s.ensureCollection(token, subjectID, nil)
}

func (s *BangumiService) ensureCollection(token string, subjectID int, guard bangumiRequestGuard) error {
	path := fmt.Sprintf("/v0/users/-/collections/%d", subjectID)
	err := s.guardedAuthRequest(guard, http.MethodGet, path, token, nil, &struct{}{})
	if err == nil {
		return nil
	}
	if !errors.Is(err, ErrBangumiNotFound) {
		return err
	}
	postErr := s.guardedAuthRequest(guard, http.MethodPost, path, token, map[string]int{"type": 3}, nil)
	if postErr == nil || errors.Is(postErr, ErrBangumiBadRequest) {
		return nil
	}
	return postErr
}

func (s *BangumiService) PatchEpisodeCollection(token string, subjectID int, episodeIDs []int) error {
	path := fmt.Sprintf("/v0/users/-/collections/%d/episodes", subjectID)
	body := map[string]interface{}{
		"episode_id": episodeIDs,
		"type":       2,
	}
	return s.doAuthRequest(http.MethodPatch, path, token, body, nil)
}

func (s *BangumiService) ListEpisodeCollection(token string, subjectID int) ([]BangumiEpisodeCollection, error) {
	return s.listEpisodeCollection(token, subjectID, nil)
}

func (s *BangumiService) listEpisodeCollection(token string, subjectID int, guard bangumiRequestGuard) ([]BangumiEpisodeCollection, error) {
	all := make([]BangumiEpisodeCollection, 0)
	offset := 0
	fullToCap := true
	for fetchPage := 0; fetchPage < maxBangumiPages; fetchPage++ {
		path := fmt.Sprintf("/v0/users/-/collections/%d/episodes?episode_type=0&limit=%d&offset=%d",
			subjectID, episodeCollectionPageLimit, offset)
		var page bgmEpisodeCollectionPage
		if err := s.guardedAuthRequest(guard, http.MethodGet, path, token, nil, &page); err != nil {
			return nil, err
		}
		all = append(all, page.Data...)
		if len(page.Data) < episodeCollectionPageLimit {
			fullToCap = false
			break
		}
		offset += len(page.Data)
	}
	if fullToCap {
		log.Printf("[Bangumi] subject %d 收藏剧集分页持续满页，已在 %d 页上限停止拉取", subjectID, maxBangumiPages)
	}
	return all, nil
}

func (s *BangumiService) doAuthRequest(method, path, token string, body any, target interface{}) error {
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, s.endpoint(path), reader)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", bangumiUA)
	req.Header.Set("Authorization", "Bearer "+token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	response, err := s.client.Do(req)
	if err != nil {
		return fmt.Errorf("请求 Bangumi API 失败: %w", err)
	}
	defer response.Body.Close()

	limited := io.LimitReader(response.Body, maxBangumiResponseBytes+1)
	raw, err := io.ReadAll(limited)
	if err != nil {
		return fmt.Errorf("读取 Bangumi API 响应失败: %w", err)
	}
	if len(raw) > maxBangumiResponseBytes {
		return fmt.Errorf("Bangumi API 响应过大，超过 %d 字节上限", maxBangumiResponseBytes)
	}

	switch response.StatusCode {
	case http.StatusOK, http.StatusCreated, http.StatusNoContent:
		if target == nil || response.StatusCode == http.StatusNoContent || len(raw) == 0 {
			return nil
		}
		if err := json.Unmarshal(raw, target); err != nil {
			return fmt.Errorf("解析 Bangumi 响应失败: %w", err)
		}
		return nil
	case http.StatusUnauthorized, http.StatusForbidden:
		return ErrBangumiUnauthorized
	case http.StatusNotFound:
		return ErrBangumiNotFound
	case http.StatusBadRequest:
		return ErrBangumiBadRequest
	case http.StatusTooManyRequests:
		return ErrBangumiRateLimited
	default:
		return fmt.Errorf("Bangumi API 返回状态码 %d", response.StatusCode)
	}
}

func (s *BangumiService) doRequest(apiURL string, target interface{}) error {
	req, err := http.NewRequest(http.MethodGet, apiURL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", bangumiUA)

	response, err := s.client.Do(req)
	if err != nil {
		return fmt.Errorf("请求 Bangumi API 失败: %w", err)
	}
	defer response.Body.Close()

	if response.StatusCode == http.StatusNotFound {
		return ErrBangumiNotFound
	}
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("Bangumi API 返回状态码 %d", response.StatusCode)
	}

	// 限制响应大小（与 updater 中 maxChecksumBytes 同思路），
	// 防止上游异常超大响应无界占用内存。
	limited := io.LimitReader(response.Body, maxBangumiResponseBytes+1)
	body, err := io.ReadAll(limited)
	if err != nil {
		return fmt.Errorf("读取 Bangumi API 响应失败: %w", err)
	}
	if len(body) > maxBangumiResponseBytes {
		return fmt.Errorf("Bangumi API 响应过大，超过 %d 字节上限", maxBangumiResponseBytes)
	}
	if err := json.Unmarshal(body, target); err != nil {
		return fmt.Errorf("解析 Bangumi 响应失败: %w", err)
	}
	return nil
}

func pickCover(images bgmImages) string {
	for _, cover := range []string{images.Large, images.Common, images.Medium, images.Small, images.Grid} {
		if cover != "" {
			return cover
		}
	}
	return ""
}

func toHTTPS(rawURL string) string {
	return strings.Replace(rawURL, "http://", "https://", 1)
}
