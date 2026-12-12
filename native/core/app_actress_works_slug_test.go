package core

import (
	"net/url"
	"testing"
)

func TestNormalizeActressSlugField(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want string
	}{
		{
			name: "空值",
			in:   "",
			want: "",
		},
		{
			name: "纯ASCII保持不变",
			in:   "actress:snos-494",
			want: "actress:snos-494",
		},
		{
			name: "已编码保持不变_幂等",
			in:   "actress:%E8%8A%B1%E5%9F%8E%E3%81%A4%E3%81%8D",
			want: "actress:%E8%8A%B1%E5%9F%8E%E3%81%A4%E3%81%8D",
		},
		{
			name: "解码中文编码",
			in:   "actress:花城つき",
			want: "actress:" + url.QueryEscape("花城つき"),
		},
		{
			name: "裸解码slug编码",
			in:   "楓ふうあ",
			want: url.QueryEscape("楓ふうあ"),
		},
		{
			name: "带查询串只编码路径",
			in:   "actress:花城つき?page=2",
			want: "actress:" + url.QueryEscape("花城つき") + "?page=2",
		},
		{
			name: "非法百分号转义重新编码",
			in:   "actress:abc%ZZ",
			want: "actress:" + url.QueryEscape("abc%ZZ"),
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := normalizeActressSlugField(tc.in); got != tc.want {
				t.Fatalf("normalizeActressSlugField(%q) = %q, want %q", tc.in, got, tc.want)
			}
		})
	}
}

func TestNormalizeActressForWorksIdempotent(t *testing.T) {
	decoded := Actress{ID: "actress:佐々木さき", SourceID: "佐々木さき", Name: "佐々木さき"}
	once := normalizeActressForWorks(decoded)
	twice := normalizeActressForWorks(once)
	if once.ID != twice.ID || once.SourceID != twice.SourceID {
		t.Fatalf("not idempotent: once=%+v twice=%+v", once, twice)
	}
	if once.Name != decoded.Name {
		t.Fatalf("name must not change: got %q", once.Name)
	}
	if !isPercentEncodedSlug(stringsTrimPrefix(once.ID, "actress:")) {
		t.Fatalf("id not percent-encoded: %q", once.ID)
	}
}

func stringsTrimPrefix(s, prefix string) string {
	if len(s) >= len(prefix) && s[:len(prefix)] == prefix {
		return s[len(prefix):]
	}
	return s
}
