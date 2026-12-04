package core

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	hongguoSuggestBase    = "https://hongguoduanju.com/incent_resource/suggestion"
	hongguoSuggestAppID   = "8662"
	hongguoSuggestLimit   = 10
	hongguoSuggestTimeout = 5 * time.Second
	hongguoSuggestMaxBody = 256 << 10
)

var hongguoSuggestUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"

// 红果搜索联想兜底：直接请求红果网页版联想接口，不依赖站源脚本是否声明 suggestions 能力。
// 返回按接口顺序去重的剧名，与官方搜索页展示的联想词一致。
func nativeHongguoSuggestions(ctx context.Context, client *http.Client, query string) ([]string, error) {
	return hongguoSuggestionsAt(ctx, client, hongguoSuggestBase, query)
}

func hongguoSuggestionsAt(ctx context.Context, client *http.Client, base, query string) ([]string, error) {
	keyword := strings.TrimSpace(query)
	if keyword == "" {
		return []string{}, nil
	}
	if len([]rune(keyword)) > 100 {
		keyword = string([]rune(keyword)[:100])
	}
	endpoint := base + "?" + url.Values{
		"app_id": {hongguoSuggestAppID},
		"query":  {keyword},
		"count":  {strconv.Itoa(hongguoSuggestLimit)},
	}.Encode()
	ctx, cancel := context.WithTimeout(ctx, hongguoSuggestTimeout)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", hongguoSuggestUA)
	request.Header.Set("Referer", "https://hongguoduanju.com/")
	request.Header.Set("Accept", "application/json")
	request.Header.Set("Accept-Language", "zh-CN,zh;q=0.9")

	if client == nil {
		client = http.DefaultClient
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, errors.New("红果搜索联想请求失败")
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, hongguoSuggestMaxBody+1))
	if err != nil {
		return nil, err
	}
	if len(body) > hongguoSuggestMaxBody {
		return nil, errors.New("红果搜索联想响应过大")
	}
	var payload struct {
		SuggestList []struct {
			Name string `json:"name"`
		} `json:"suggest_list"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, errors.New("红果搜索联想数据无效")
	}

	names := make([]string, 0, hongguoSuggestLimit)
	seen := make(map[string]struct{}, hongguoSuggestLimit)
	for _, item := range payload.SuggestList {
		name := strings.TrimSpace(item.Name)
		if name == "" || len([]rune(name)) > 100 {
			continue
		}
		key := strings.ToLower(name)
		if _, exists := seen[key]; exists {
			continue
		}
		seen[key] = struct{}{}
		names = append(names, name)
		if len(names) == hongguoSuggestLimit {
			break
		}
	}
	return names, nil
}

func (engine *nativeEngine) suggestions(ctx context.Context, source, query string) ([]string, error) {
	if strings.TrimSpace(query) == "" {
		return []string{}, nil
	}
	p, ok := engine.downloader.provider(source)
	if !ok {
		return nil, errors.New("请选择有效站源")
	}
	if source == "hongguo" {
		// 优先用站源脚本自身的联想能力；为空或失败时回退到原生接口，保证联想词始终可用。
		if suggester, ok := providerAs[Suggester](p); ok {
			if items, err := suggester.Suggestions(ctx, query); err == nil && len(items) > 0 {
				return items, nil
			}
		}
		return nativeHongguoSuggestions(ctx, engine.downloader.client, query)
	}
	suggester, ok := providerAs[Suggester](p)
	if !ok {
		return []string{}, nil
	}
	return suggester.Suggestions(ctx, query)
}
