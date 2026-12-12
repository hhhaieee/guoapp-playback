package core

import "encoding/json"

// 站源模块对演员通道的返回值历史上存在多种写法：
//   - 纯数组：[{...}, {...}]
//   - 对象包裹：{"items":[...]} / {"actresses":[...]} / {"list":[...]}
//   - 空值：null / 空串 / {}
//
// 客户端以「纯数组」为准（1.3.3 起），同时兼容对象包裹写法，避免老模块或
// 不同镜像返回格式不一致时整包解析失败、退回标题正则抓出错误文本。
// 这里用自定义 UnmarshalJSON 收敛兼容逻辑，调用链（p.call）保持不变。

func (l *jsActressList) UnmarshalJSON(data []byte) error {
	return decodeActressArray(data, &l.Items)
}

func decodeActressArray(data []byte, out *[]Actress) error {
	trimmed := trimJSON(data)
	if len(trimmed) == 0 || string(trimmed) == "null" {
		*out = nil
		return nil
	}
	// 优先按纯数组解析（1.3.3 规范）。
	var arr []Actress
	if err := json.Unmarshal(trimmed, &arr); err == nil {
		*out = arr
		return nil
	}
	// 兼容对象包裹，字段名按常见写法依次尝试。
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &obj); err != nil {
		return err
	}
	for _, key := range []string{"items", "actresses", "list", "dramas"} {
		if raw, ok := obj[key]; ok {
			var items []Actress
			if err := json.Unmarshal(raw, &items); err != nil {
				return err
			}
			*out = items
			return nil
		}
	}
	*out = nil
	return nil
}

func (p *jsActressPage) UnmarshalJSON(data []byte) error {
	trimmed := trimJSON(data)
	if len(trimmed) == 0 || string(trimmed) == "null" {
		return nil
	}

	// 演员作品页固定是对象：{items|dramas|list:[...], hasMore, ...}。
	// 个别模块可能直接返回纯数组，这里也兼容。
	var arr []Drama
	if err := json.Unmarshal(trimmed, &arr); err == nil {
		p.Items = arr
		return nil
	}

	var obj map[string]json.RawMessage
	if err := json.Unmarshal(trimmed, &obj); err != nil {
		return err
	}
	for _, key := range []string{"items", "dramas", "list"} {
		if raw, ok := obj[key]; ok {
			var items []Drama
			if err := json.Unmarshal(raw, &items); err != nil {
				return err
			}
			p.Items = items
			break
		}
	}
	if raw, ok := obj["hasMore"]; ok {
		_ = json.Unmarshal(raw, &p.HasMore)
	}
	if raw, ok := obj["warning"]; ok {
		_ = json.Unmarshal(raw, &p.Warning)
	}
	if raw, ok := obj["degraded"]; ok {
		_ = json.Unmarshal(raw, &p.Degraded)
	}
	return nil
}

func trimJSON(data []byte) []byte {
	start, end := 0, len(data)
	for start < end && (data[start] == ' ' || data[start] == '\n' || data[start] == '\r' || data[start] == '\t') {
		start++
	}
	for end > start && (data[end-1] == ' ' || data[end-1] == '\n' || data[end-1] == '\r' || data[end-1] == '\t') {
		end--
	}
	return data[start:end]
}
