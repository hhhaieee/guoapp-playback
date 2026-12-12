package core

import "testing"

func TestParseModuleURLKeepsEncodedPath(t *testing.T) {
	cases := []struct {
		raw      string
		wantPath string
		wantDec  string
	}{
		{
			raw:      "https://www.njavtv01.com/dm64/cn/actresses/%E6%9E%AB%E3%81%B5%E3%81%86%E3%81%82",
			wantPath: "/dm64/cn/actresses/%E6%9E%AB%E3%81%B5%E3%81%86%E3%81%82",
			wantDec:  "/dm64/cn/actresses/枫ふうあ",
		},
		{
			raw:      "https://x.com/c/uuid/playlist.m3u8",
			wantPath: "/c/uuid/playlist.m3u8",
			wantDec:  "/c/uuid/playlist.m3u8",
		},
		{
			raw:      "https://x.com/cn/snos-494",
			wantPath: "/cn/snos-494",
			wantDec:  "/cn/snos-494",
		},
	}
	for _, c := range cases {
		got, err := parseModuleURL(c.raw)
		if err != nil {
			t.Fatalf("%s: %v", c.raw, err)
		}
		if got.Path != c.wantPath {
			t.Errorf("%s: Path=%q want %q", c.raw, got.Path, c.wantPath)
		}
		if got.DecodedPath != c.wantDec {
			t.Errorf("%s: DecodedPath=%q want %q", c.raw, got.DecodedPath, c.wantDec)
		}
	}
}
