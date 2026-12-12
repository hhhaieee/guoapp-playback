package core

import (
	"encoding/json"
	"testing"
)

func TestActressListDecode(t *testing.T) {
	cases := []struct {
		name  string
		body  string
		count int
		first string // 第一个元素的 name
		id    string // 第一个元素的 id
	}{
		{
			name:  "纯数组(1.3.3规范)",
			body:  `[{"id":"actress:abc","name":"葵司","aliases":["葵つかさ"],"role":"actress","source":"missav","sourceId":"abc"}]`,
			count: 1, first: "葵司", id: "actress:abc",
		},
		{
			name:  "对象items",
			body:  `{"items":[{"id":"actress:x","name":"枫ふうあ"}],"total":1}`,
			count: 1, first: "枫ふうあ", id: "actress:x",
		},
		{
			name:  "对象actresses",
			body:  `{"actresses":[{"id":"actor:y","name":"佐々木さき","gender":"male"}]}`,
			count: 1, first: "佐々木さき", id: "actor:y",
		},
		{
			name:  "对象list",
			body:  `{"list":[{"id":"actress:z","name":"濑户环奈"}]}`,
			count: 1, first: "濑户环奈", id: "actress:z",
		},
		{
			name: "空数组", body: `[]`, count: 0,
		},
		{
			name: "null", body: `null`, count: 0,
		},
		{
			name: "空对象", body: `{}`, count: 0,
		},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			var list jsActressList
			if err := json.Unmarshal([]byte(c.body), &list); err != nil {
				t.Fatalf("unmarshal error: %v", err)
			}
			if len(list.Items) != c.count {
				t.Fatalf("count = %d, want %d (body=%s)", len(list.Items), c.count, c.body)
			}
			if c.count > 0 {
				if list.Items[0].Name != c.first {
					t.Errorf("name = %q, want %q", list.Items[0].Name, c.first)
				}
				if list.Items[0].ID != c.id {
					t.Errorf("id = %q, want %q", list.Items[0].ID, c.id)
				}
			}
		})
	}
}

func TestActressListDecodeRealModuleSample(t *testing.T) {
	// 直接采用模块 1.3.3 的真实返回样例，确认无关字段(role/gender/url/title)
	// 不影响 Actress 关键字段解析，aliases 能带上。
	body := `[
		{
			"id": "actress:%E8%91%B5%E5%8F%B8",
			"actressId": "actress:%E8%91%B5%E5%8F%B8",
			"slug": "%E8%91%B5%E5%8F%B8",
			"name": "葵司",
			"title": "葵司",
			"aliases": ["葵つかさ"],
			"role": "actress",
			"gender": "female",
			"avatarUrl": "",
			"url": "https://example.invalid/cn/actresses/abc",
			"source": "missav",
			"sourceId": "abc"
		},
		{
			"id": "actor:%E6%9D%B1%E4%BA%AC",
			"name": "东京热男优",
			"role": "actor",
			"gender": "male",
			"sourceId": "def"
		}
	]`
	var list jsActressList
	if err := json.Unmarshal([]byte(body), &list); err != nil {
		t.Fatalf("unmarshal error: %v", err)
	}
	if len(list.Items) != 2 {
		t.Fatalf("count = %d, want 2", len(list.Items))
	}
	if list.Items[0].Name != "葵司" || list.Items[0].ID != "actress:%E8%91%B5%E5%8F%B8" {
		t.Errorf("first actress mismatch: %+v", list.Items[0])
	}
	if len(list.Items[0].Aliases) != 1 || list.Items[0].Aliases[0] != "葵つかさ" {
		t.Errorf("aliases mismatch: %+v", list.Items[0].Aliases)
	}
	if list.Items[1].Name != "东京热男优" || list.Items[1].ID != "actor:%E6%9D%B1%E4%BA%AC" {
		t.Errorf("second actress mismatch: %+v", list.Items[1])
	}
}

func TestDecodeActressArrayRaw(t *testing.T) {
	// 直接验证底层防御：空串/空白/空字节都当空数组，不报错。
	for _, raw := range []string{"", "   ", "\n\t"} {
		var out []Actress
		if err := decodeActressArray([]byte(raw), &out); err != nil {
			t.Errorf("raw %q: unexpected error %v", raw, err)
		}
		if len(out) != 0 {
			t.Errorf("raw %q: want empty, got %d", raw, len(out))
		}
	}
}

func TestActressPageDecode(t *testing.T) {
	body := `{"items":[{"id":"missav:snos-494","title":"作品一"}],"dramas":[{"id":"ignored"}],"hasMore":true,"page":1,"totalPages":5}`
	var page jsActressPage
	if err := json.Unmarshal([]byte(body), &page); err != nil {
		t.Fatalf("unmarshal error: %v", err)
	}
	if len(page.Items) != 1 || page.Items[0].ID != "missav:snos-494" {
		t.Fatalf("items mismatch: %+v", page.Items)
	}
	if !page.HasMore {
		t.Error("hasMore should be true")
	}

	// dramas 兜底字段名
	body2 := `{"dramas":[{"id":"missav:idpc-028","title":"作品二"}],"hasMore":false}`
	var page2 jsActressPage
	if err := json.Unmarshal([]byte(body2), &page2); err != nil {
		t.Fatalf("unmarshal error: %v", err)
	}
	if len(page2.Items) != 1 || page2.Items[0].ID != "missav:idpc-028" {
		t.Fatalf("dramas fallback mismatch: %+v", page2.Items)
	}

	// 纯数组兜底
	body3 := `[{"id":"missav:abc","title":"作品三"}]`
	var page3 jsActressPage
	if err := json.Unmarshal([]byte(body3), &page3); err != nil {
		t.Fatalf("unmarshal error: %v", err)
	}
	if len(page3.Items) != 1 {
		t.Fatalf("array fallback mismatch: %+v", page3.Items)
	}
}
