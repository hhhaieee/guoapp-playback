package core

import (
	"net/url"
	"strings"
)

// normalizeActressForWorks 在调用模块 actressWorks 前规范化演员身份字段。
//
// 多数站源模块用 URL 路径里的 percent 编码 slug 作为演员 id（如
// actress:%E8%8A%B1%E5%9F%8E...）。当演员数据来自旧版本解析或旧缓存时，
// slug 可能已被解码成中文/日文原文（actress:花城つき），模块按
// /^(?:[A-Za-z0-9._~-]|%[0-9A-Fa-f]{2})+$/ 校验会拒绝，报「演员信息无效」，
// 作品页随之降级为「该源暂不支持按演员浏览」。
//
// 这里只对「含非 ASCII 且不是合法 percent 编码」的 slug 做确定性编码，
// 幂等：已是 %XX 编码或纯 ASCII 的 slug 原样返回。名字只用于显示，不参与。
func normalizeActressForWorks(actress Actress) Actress {
	actress.ID = normalizeActressSlugField(actress.ID)
	actress.SourceID = normalizeActressSlugField(actress.SourceID)
	return actress
}

func normalizeActressSlugField(value string) string {
	if value == "" {
		return value
	}
	prefix := ""
	rest := value
	if i := strings.IndexByte(rest, ':'); i > 0 {
		head := strings.ToLower(rest[:i])
		switch head {
		case "actress", "actresses", "actor", "actors":
			prefix = rest[:i+1]
			rest = rest[i+1:]
		}
	}
	// slug 可能带查询串，只编码路径主体。
	path, suffix := rest, ""
	if q := strings.IndexByte(rest, '?'); q >= 0 {
		path, suffix = rest[:q], rest[q:]
	}
	if isPercentEncodedSlug(path) {
		return value // 已编码或纯 ASCII，保持不变（幂等）。
	}
	return prefix + url.QueryEscape(path) + suffix
}

// isPercentEncodedSlug 判断 slug 是否只由 unreserved 字符与合法 %XX 组成。
func isPercentEncodedSlug(slug string) bool {
	for i := 0; i < len(slug); i++ {
		c := slug[i]
		switch {
		case c >= 'A' && c <= 'Z', c >= 'a' && c <= 'z', c >= '0' && c <= '9',
			c == '.', c == '_', c == '-', c == '~':
			continue
		case c == '%':
			if i+2 >= len(slug) || !isHex(slug[i+1]) || !isHex(slug[i+2]) {
				return false
			}
			i += 2
			continue
		default:
			return false
		}
	}
	return true
}

func isHex(c byte) bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}
