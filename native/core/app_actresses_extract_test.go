package core

import (
	"testing"
)

func TestExtractActressesFromLabel(t *testing.T) {
	tests := []struct {
		name  string
		drama LibraryDrama
		want  []string
	}{
		{
			name:  "出演冒号",
			drama: LibraryDrama{Description: "出演：香月美优 主演", Title: "测试影片"},
			want:  []string{"香月美优"},
		},
		{
			name:  "多标注去重",
			drama: LibraryDrama{Description: "女優: 瀬戸環奈 / 出演者：瀬戸 環奈", Title: "影片"},
			want:  []string{"瀬戸環奈"},
		},
		{
			name:  "标题方括号",
			drama: LibraryDrama{Description: "一些剧情描述", Title: "【香月美】精彩合集"},
			want:  []string{"香月美"},
		},
		{
			name:  "剧情标签不误抓",
			drama: LibraryDrama{
				Description: "我拼命劝说她，因为她笑容很甜美，想跟她进行无保护性行为。",
				Title:        "正片",
				Tags:         []string{"有码", "女子校生", "学生服", "中出し", "フェラ", "電マ", "ハイビジョン", "First Star"},
			},
			want: []string{},
		},
		{
			name:  "繁简归一",
			drama: LibraryDrama{Description: "出演：瀬戸環奈", Title: "x"},
			want:  []string{"瀬戸環奈"},
		},
		{
			name:  "空文本",
			drama: LibraryDrama{},
			want:  []string{},
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := extractActressesFromDrama(tt.drama)
			if len(got) != len(tt.want) {
				t.Fatalf("want %d actresses %v, got %d %v", len(tt.want), tt.want, len(got), got)
			}
			for i := range got {
				if avatarNormalize(got[i].ID) == "" {
					t.Fatalf("empty id at %d", i)
				}
				// ID 为归一化名，Name 为原文名；这里用归一化比较期望值。
				if avatarNormalize(got[i].Name) != avatarNormalize(tt.want[i]) {
					t.Fatalf("at %d want %q, got %q (id=%q)", i, tt.want[i], got[i].Name, got[i].ID)
				}
			}
		})
	}
}

func TestFallbackActressesFillsSource(t *testing.T) {
	items := fallbackActresses(LibraryDrama{
		Source:      "mysource",
		Description: "主演：香月美",
	}, "mysource")
	if len(items) == 0 {
		t.Fatal("expected one actress")
	}
	if items[0].SourceID != "mysource" {
		t.Fatalf("want sourceId=mysource, got %q", items[0].SourceID)
	}
}
