package core

import (
	"regexp"
	"strings"
	"unicode"
)

// 文本兜底演员提取：仅当站源模块没有提供 actresses() 数据时启用。
// 目标是在详情文本里带明确演员标注时，仍能让用户点进演员页 / 触发外部头像回退。
// 这是降级展示：id 用归一化名字，只用于展示与外部头像查询，不参与权威身份合并。
//
// 保守原则：只认带明确标注前缀的名字，或标题方括号里的短名字。
// 不从剧情标签/普通简介句子里猜名字，避免把「中出し / フェラ / 女子校生」误当演员。

var (
	// 带标注前缀，例如「出演：_rtm_」「主演 香月美」「女優:○○」「CAST: xxx」。
	actressLabelRe = regexp.MustCompile(`(?i)(?:出演者|出演|主演|女優|女优|演者|演员|演員|cast|actor)\s*[:：是为]?\s*([\p{Han}\p{Hiragana}\p{Katakana}Ａ-Ｚａ-ｚA-Za-z][\p{Han}\p{Hiragana}\p{Katakana}Ａ-Ｚａ-ｚA-Za-z・_ \t]{0,24})`)
	// 标注关键词本身，用于截断捕获串里连带的下一个标注（如「香月美 主演」）。
	actressLabelWordRe = regexp.MustCompile(`(?i)出演者|出演|主演|女優|女优|演者|演员|演員|cast|actor`)
	// 标题里的方括号短名字，例如「【香月美】」。
	actressTitleBracketRe = regexp.MustCompile(`[【\[]([\p{Han}\p{Hiragana}\p{Katakana}・]{2,10})[\]】]`)
)

// extractActressesFromDrama 从详情文本保守提取演员。返回顺序即出现顺序，去重按归一化名。
func extractActressesFromDrama(drama LibraryDrama) []Actress {
	seen := map[string]bool{}
	var out []Actress
	add := func(raw string) {
		name := strings.TrimSpace(strings.Trim(raw, "　 \t"))
		// 截断连带的下一个标注词，例如「香月美 主演」→「香月美」。
		if loc := actressLabelWordRe.FindStringIndex(name); loc != nil && loc[0] > 0 {
			name = strings.TrimSpace(name[:loc[0]])
		}
		if name == "" {
			return
		}
		key := avatarNormalize(name)
		if key == "" || seen[key] {
			return
		}
		seen[key] = true
		out = append(out, Actress{ID: key, Name: name})
	}

	// 标注前缀：简介与标题都扫一遍。
	for _, field := range []string{drama.Description, drama.Title} {
		for _, match := range actressLabelRe.FindAllStringSubmatch(field, -1) {
			if len(match) > 1 {
				add(match[1])
			}
		}
	}
	// 标题方括号。
	for _, match := range actressTitleBracketRe.FindAllStringSubmatch(drama.Title, -1) {
		if len(match) > 1 {
			add(match[1])
		}
	}
	return out
}

// isNameLikeLabel 供标签里判断是否疑似人名（当前不启用标签提取，保留给未来扩展/测试）。
// 要求 2-6 个字符且全为人名字符（汉字/假名/间隔号）。
func isNameLikeLabel(value string) bool {
	runes := []rune(strings.TrimSpace(value))
	if len(runes) < 2 || len(runes) > 6 {
		return false
	}
	for _, r := range runes {
		if !(unicode.Is(unicode.Han, r) ||
			unicode.Is(unicode.Hiragana, r) ||
			unicode.Is(unicode.Katakana, r) ||
			r == '・') {
			return false
		}
	}
	return true
}
