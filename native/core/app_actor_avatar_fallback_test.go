package core

import (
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
