package core

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestAvatarNormalize(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"  瀬戸　環奈  ", "濑户环奈"},
		{"瀬戸環奈（〇〇）", "濑户环奈"},
		{"ＡＢＣ　１２３", "abc123"},
		{"小明[特别出演]", "小明"},
		{"劉德華", "刘德华"},
		{"篠崎沙帆", "筱崎沙帆"}, // gfriends 库名(篠) 与 App 显示名(筱) 归一到同一值
		{"筱崎沙帆", "筱崎沙帆"},
		{"瀬戸環奈", "濑户环奈"}, // 日文旧字体表（OpenCC 不覆盖）
		{"楊冪", "杨幂"},       // OpenCC 全表（原手写小表之外的标准繁体字）
		{"蔡依林", "蔡依林"},   // 简体不受影响
	}
	for _, c := range cases {
		if got := avatarNormalize(c.in); got != c.want {
			t.Errorf("avatarNormalize(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

func TestAvatarCacheKeySeparatesProvider(t *testing.T) {
	f := &actorAvatarFallback{}
	base := f.cacheKey("missav", "star-1", "gfriends")
	if base == f.cacheKey("missav", "star-1", "wikipedia") {
		t.Fatal("different providers must use different cache keys")
	}
	if base == f.cacheKey("other", "star-1", "gfriends") {
		t.Fatal("different sources must use different cache keys")
	}
	if base == f.cacheKey("missav", "star-2", "gfriends") {
		t.Fatal("different actress ids must use different cache keys")
	}
	// 同一 (source,id,provider) 必须稳定。
	if base != f.cacheKey("missav", "star-1", "gfriends") {
		t.Fatal("cache key must be stable")
	}
}

func TestAvatarFallbackRateLimit(t *testing.T) {
	f := newActorAvatarFallback(t.TempDir(), nil)
	provider := "gfriends"
	if f.disabledThisSession(provider) {
		t.Fatal("no failures yet, should not be disabled")
	}
	// 4 次里 3 次失败 → 75% > 50%，本会话应跳过。
	for i := 0; i < 4; i++ {
		f.record(provider, i == 0)
	}
	if !f.disabledThisSession(provider) {
		t.Fatal("failure rate > 50% with enough samples should disable provider")
	}
	// 另一个 provider 不受影响。
	if f.disabledThisSession("wikipedia") {
		t.Fatal("other provider must not be disabled")
	}
}

func TestProviderOrder(t *testing.T) {
	want := []string{"gfriends", "wikipedia", "theporndb", "tmdb"}
	if len(actorAvatarProviders) != len(want) {
		t.Fatalf("provider count = %d, want %d", len(actorAvatarProviders), len(want))
	}
	for i := range want {
		if actorAvatarProviders[i] != want[i] {
			t.Fatalf("provider[%d] = %s, want %s (order is fixed)", i, actorAvatarProviders[i], want[i])
		}
	}
}

func TestParseGfriendsFiletree(t *testing.T) {
	// 模拟新版 Filetree.json：楓ふうあ 在多个分类重复（同一张脸），应去重为一条。
	raw := `{"Content":{
		"7-S1":{"楓ふうあ.jpg":"AI-Fix-楓ふうあ.jpg?t=1","佐々木さき.jpg":"x.jpg"},
		"0-Hand-Storage":{"楓ふうあ.jpg":"楓ふうあ.jpg?t=2"},
		"z-DMM(骑)":{"花城つき.jpg":"y.jpg"}
	}}`
	var tree struct {
		Content map[string]map[string]json.RawMessage `json:"Content"`
	}
	if err := json.Unmarshal([]byte(raw), &tree); err != nil {
		t.Fatal(err)
	}
	got := parseGfriendsFiletree(tree.Content)

	// 按名字归一化后统计楓ふうあ命中次数，应为 1。
	target := avatarNormalize("楓ふうあ")
	hits := 0
	var url string
	for _, c := range got {
		if avatarNormalize(c.Name) == target {
			hits++
			url = c.URL
		}
	}
	if hits != 1 {
		t.Fatalf("楓ふうあ candidates = %d, want 1 (dedup)", hits)
	}
	if !strings.Contains(url, "Content/0-Hand-Storage/") || !strings.HasSuffix(url, "/%E6%A5%93%E3%81%B5%E3%81%86%E3%81%82.jpg") {
		t.Fatalf("unexpected avatar URL: %s", url)
	}
	// 花城つき 也应作为一个独立候选存在。
	found := false
	for _, c := range got {
		if avatarNormalize(c.Name) == avatarNormalize("花城つき") {
			found = true
		}
	}
	if !found {
		t.Fatal("花城つき candidate missing")
	}
}
