# AI 自动生成字幕服务端（路线 A）

App 客户端只做「提交 + 轮询 + 缓存 + 渲染」，所有语音识别都在本服务端完成。
客户端不申请麦克风/语音识别权限，也不碰播放器解码。

## 接口契约

统一鉴权：`Authorization: Bearer <SUBTITLE_TOKEN>`（口令由你自己定，与 Groq key 无关）。

### 1. `POST /subtitle` —— 提交任务

两种请求体，二选一：

**A. 在线片源（application/json）** — 服务端用 ffmpeg 拉流：

```json
{
  "video_key": "站点|番号|集数",
  "language": "ja",
  "mode": "online",
  "url": "https://.../index.m3u8",
  "headers": { "Referer": "...", "User-Agent": "...", "Cookie": "..." }
}
```

**B. 本地音轨（multipart/form-data）** — 客户端已用 AVAssetReader 抽好的 16kHz 单声道 WAV：

| 字段 | 说明 |
| --- | --- |
| `video_key` | 同上（与在线共用同一份缓存 key） |
| `language` | `ja` / `zh` / `en` / `ko` |
| `mode` | `local` |
| `file` | audio.wav |

**响应**（两种模式相同）：

- 命中缓存：`{ "cues": "<字幕 JSON 字符串>" }` —— 客户端直接显示，0 次识别。
- 新任务：`{ "task_id": "xxxx" }` —— 客户端拿它去轮询。

### 2. `GET /subtitle/{task_id}` —— 轮询进度

```json
{ "status": "pending|processing|done|failed", "progress": 0.42, "cues": "", "reason": "" }
```

- `status=done` 时 `cues` 是字幕 JSON 字符串。
- `status=failed` 时 `reason` 是失败原因。

### 字幕 JSON 格式（`cues` 字段的内容）

```json
{
  "version": 1,
  "videoId": "站点|番号|集数",
  "lang": "ja",
  "source": "whisper-large-v3-turbo",
  "createdAt": 1733558400,
  "cues": [
    { "s": 12.34, "e": 15.80, "t": "原文一行" },
    { "s": 16.00, "e": 19.00, "t": "原文一行", "tr": "中文译文" }
  ]
}
```

`s`/`e` 单位秒、相对视频起点，保留两位小数；`tr` 可选（双语时才有）。

## 服务端处理要点（已实现）

- 在线：`ffmpeg -headers` 拉 m3u8/mp4 → 16kHz 单声道 PCM WAV。
- 分段：10 分钟一段、段间 0.5 秒重叠；每段 ASR 结果加段起点偏移后合并。
- 串行上传分段（避免 429 和乱序）。
- 幻觉过滤：`no_speech_prob>0.6`、`avg_logprob<-1.0`、时长>8s 且字数<4 的条目丢弃。
- 长句在标点处断成多条 cue；相邻 cue 不重叠、最短 0.6 秒。
- 缓存 key = `sha256(video_key|language)`，在线/本地命中同一份。
- 双语：设置 `SUBTITLE_TRANSLATE_URL` 指向翻译代理后自动补 `tr` 字段。

## 部署

```bash
pip install fastapi uvicorn httpx python-multipart
# 需系统装有 ffmpeg / ffprobe

export GROQ_API_KEY=gsk_你的密钥
export SUBTITLE_TOKEN=你自己定的口令
export SUBTITLE_CACHE_DIR=./subtitle_cache

uvicorn subtitle_server:app --host 0.0.0.0 --port 8000
```

App 端填写：

- 「我的 → 播放 → AI 自动生成字幕 → 字幕服务地址」：`https://你的域名`（或 `http://服务器IP:8000`）
- 「访问口令」：与 `SUBTITLE_TOKEN` 一致

> 注意：HTTP 明文地址在 iOS 上需要服务端允许（ATS）。生产建议 HTTPS。
> 可选翻译代理 `SUBTITLE_TRANSLATE_URL` 契约：`POST {url}`，body `{"texts":[...], "from":"ja", "to":"zh"}`，返回 `{"translations":[...]}`。
