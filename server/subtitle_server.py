"""
AI 自动生成字幕服务端（路线 A）。

客户端只请求两个接口：
  POST /subtitle           提交任务（JSON=在线片源 / multipart=本地音频）
  GET  /subtitle/{task_id} 轮询进度与结果

识别用 Groq whisper-large-v3-turbo（带 segment 时间戳）。
所有 ffmpeg / ASR 都在服务端完成，iOS 客户端不碰解码、不需要任何麦克风权限。

运行：
  pip install fastapi uvicorn httpx python-multipart
  GROQ_API_KEY=gsk_xxx SUBTITLE_TOKEN=你的口令 uvicorn subtitle_server:app --host 0.0.0.0 --port 8000
"""

import asyncio
import hashlib
import json
import os
import re
import shutil
import tempfile
import time
import uuid
from pathlib import Path

import httpx
from fastapi import FastAPI, Header, HTTPException, Request

# ---------------------------------------------------------------------------
# 配置（用环境变量，不要把密钥写进代码或客户端）
# ---------------------------------------------------------------------------
GROQ_API_KEY = os.environ.get("GROQ_API_KEY", "")
SUBTITLE_TOKEN = os.environ.get("SUBTITLE_TOKEN", "")
GROQ_URL = "https://api.groq.com/openai/v1/audio/transcriptions"
MODEL = "whisper-large-v3-turbo"

# 服务端自己的 sourceId 白名单（不在 App 包里，改了不用重新打包 App）。
# 逗号分隔，例如 "missav,javdb"。为空时一律拒绝——绝不靠客户端藏按钮。
ENABLED_SUBTITLE_SOURCES = {
    s.strip() for s in os.environ.get("ENABLED_SUBTITLE_SOURCES", "").split(",")
    if s.strip()
}

CACHE_DIR = Path(os.environ.get("SUBTITLE_CACHE_DIR", "./subtitle_cache"))
CACHE_DIR.mkdir(parents=True, exist_ok=True)

# 每段音频长度（秒）。16k 单声道 PCM ≈ 1.9MB/分钟，10 分钟约 19MB，低于 25MB 上限。
SEGMENT_SECONDS = 600
OVERLAP_SECONDS = 0.5
UPLOAD_TIMEOUT = 180

app = FastAPI(title="星星夜剧 字幕服务")

# task_id -> {status, progress, cues, reason, key}
TASKS: dict[str, dict] = {}


# ---------------------------------------------------------------------------
# 鉴权
# ---------------------------------------------------------------------------
def _auth(authorization: str | None):
    if not SUBTITLE_TOKEN:
        # 未配置口令时不校验（本地调试用）。生产务必设置 SUBTITLE_TOKEN。
        return
    expected = f"Bearer {SUBTITLE_TOKEN}"
    if authorization != expected:
        raise HTTPException(status_code=401, detail="unauthorized")


# ---------------------------------------------------------------------------
# 缓存
# ---------------------------------------------------------------------------
def _cache_path(video_key: str, language: str, source_id: str = "") -> Path:
    # video_key 本身已含 sourceId，这里再显式带上，确保换镜像域名仍命中同一份。
    digest = hashlib.sha256(
        f"{source_id}|{video_key}|{language}".encode("utf-8")
    ).hexdigest()
    return CACHE_DIR / f"{digest}.json"


def _read_cache(video_key: str, language: str, source_id: str = "") -> str | None:
    path = _cache_path(video_key, language, source_id)
    if not path.exists():
        return None
    try:
        return path.read_text(encoding="utf-8")
    except OSError:
        return None


def _write_cache(video_key: str, language: str, cues_json: str, source_id: str = "") -> None:
    try:
        _cache_path(video_key, language, source_id).write_text(cues_json, encoding="utf-8")
    except OSError:
        pass


# ---------------------------------------------------------------------------
# ffmpeg：拉流 / 转码为 16kHz 单声道 PCM WAV，并按段切片
# ---------------------------------------------------------------------------
def _ffmpeg() -> str:
    exe = shutil.which("ffmpeg")
    if not exe:
        raise RuntimeError("服务端未安装 ffmpeg")
    return exe


def _extract_online(url: str, headers: dict[str, str], workdir: Path) -> Path:
    """用 ffmpeg -headers 拉 m3u8/mp4，直接输出 16k 单声道 wav。"""
    header_lines = "".join(f"{k}: {v}\r\n" for k, v in (headers or {}).items())
    out = workdir / "audio.wav"
    cmd = [
        _ffmpeg(), "-y", "-loglevel", "error",
    ]
    if header_lines:
        cmd += ["-headers", header_lines]
    cmd += [
        "-i", url,
        "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
        str(out),
    ]
    import subprocess
    subprocess.run(cmd, check=True, timeout=UPLOAD_TIMEOUT)
    return out


def _slice_wav(wav: Path, workdir: Path) -> list[Path]:
    """按 10 分钟切片，段间 0.5 秒重叠。返回按顺序排列的片段路径。"""
    import subprocess
    # 用 ffprobe 拿总时长
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "default=nw=1:nk=1", str(wav)],
        check=True, capture_output=True, text=True,
    )
    duration = float(probe.stdout.strip() or 0)
    if duration <= 0:
        raise RuntimeError("片源音轨时长为 0")

    segments: list[Path] = []
    start = 0.0
    index = 0
    while start < duration:
        length = min(SEGMENT_SECONDS, duration - start)
        out = workdir / f"seg_{index:04d}.wav"
        cmd = [
            _ffmpeg(), "-y", "-loglevel", "error",
            "-ss", f"{start:.3f}", "-i", str(wav),
            "-t", f"{length:.3f}",
            "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
            str(out),
        ]
        subprocess.run(cmd, check=True, timeout=UPLOAD_TIMEOUT)
        segments.append(out)
        index += 1
        # 下一段起点回退重叠，避免断句断在词中间
        start += SEGMENT_SECONDS - OVERLAP_SECONDS
        if length < SEGMENT_SECONDS:
            break
    return segments


# ---------------------------------------------------------------------------
# ASR + 幻觉过滤 + 时间轴偏移合并
# ---------------------------------------------------------------------------
async def _transcribe_segment(client: httpx.AsyncClient, segment: Path, language: str) -> list[dict]:
    """单段送 Groq whisper，返回该段内的 segments（相对本段时间）。"""
    prompt = (
        "以下是一段视频对白，请使用简体中文转写。"
        if language == "zh"
        else "以下是一段外语视频对白，请保留原文。"
    )
    with segment.open("rb") as fh:
        files = {"file": (segment.name, fh, "audio/wav")}
        data = {
            "model": MODEL,
            "response_format": "verbose_json",
            "timestamp_granularities[]": "segment",
            "language": language,
            "prompt": prompt,
        }
        resp = await client.post(
            GROQ_URL,
            headers={"Authorization": f"Bearer {GROQ_API_KEY}"},
            files=files,
            data=data,
            timeout=UPLOAD_TIMEOUT,
        )
    if resp.status_code != 200:
        raise RuntimeError(f"ASR HTTP {resp.status_code}: {resp.text[:200]}")
    body = resp.json()
    out = []
    for seg in body.get("segments", []):
        # 幻觉过滤：no_speech_prob 高、时长>8s 且字数<4、平均对数概率过低
        if float(seg.get("no_speech_prob") or 0) > 0.6:
            continue
        avg = seg.get("avg_logprob")
        if avg is not None and float(avg) < -1.0:
            continue
        start = float(seg.get("start") or 0)
        end = float(seg.get("end") or 0)
        text = (seg.get("text") or "").strip()
        if end <= start or not text:
            continue
        if end - start > 8 and len(text) < 4:
            continue
        out.append({"s": start, "e": end, "t": text})
    return out


def _split_long(text: str, limit: int = 20) -> list[str]:
    """单行超过 limit 个全角字符时，在标点处断行。"""
    if len(text) <= limit:
        return [text]
    parts: list[str] = []
    buf = ""
    for ch in text:
        buf += ch
        if ch in "，。！？、,.!?;；" and len(buf) >= limit * 0.6:
            parts.append(buf.strip())
            buf = ""
        elif len(buf) >= limit:
            parts.append(buf.strip())
            buf = ""
    if buf.strip():
        parts.append(buf.strip())
    return parts


def _merge_cues(
    per_segment: list[tuple[float, list[dict]]], language: str
) -> list[dict]:
    """给每段加时间偏移，跨段去重，拆长句，保证不重叠。"""
    all_cues: list[dict] = []
    for offset, segments in per_segment:
        for seg in segments:
            start = round(seg["s"] + offset, 2)
            end = round(seg["e"] + offset, 2)
            for piece in _split_long(seg["t"]):
                if len(piece) < 1:
                    continue
                all_cues.append({"s": start, "e": end, "t": piece})

    all_cues.sort(key=lambda c: (c["s"], c["e"]))
    merged: list[dict] = []
    for cue in all_cues:
        if cue["e"] - cue["s"] < 0.6:
            cue["e"] = round(cue["s"] + 0.6, 2)
        if merged and cue["s"] < merged[-1]["e"]:
            # 重叠：合并进上一条（去重 + 避免闪）
            if cue["t"] == merged[-1]["t"]:
                continue
            merged[-1]["t"] += " " + cue["t"]
            merged[-1]["e"] = max(merged[-1]["e"], cue["e"])
        else:
            merged.append(cue)

    # 双语：如配置了翻译代理则补 tr 字段（此处留接口，默认原文单语）
    if os.environ.get("SUBTITLE_TRANSLATE_URL"):
        merged = _translate(merged, language)

    return merged


def _translate(cues: list[dict], language: str) -> list[dict]:
    """可选：调用翻译代理把原文译成中文，写入 tr 字段。"""
    url = os.environ["SUBTITLE_TRANSLATE_URL"]
    try:
        texts = "\n".join(c["t"] for c in cues)
        resp = httpx.post(
            url, json={"texts": texts.split("\n"), "from": language, "to": "zh"},
            timeout=UPLOAD_TIMEOUT,
        )
        if resp.status_code == 200:
            translations = resp.json().get("translations", [])
            if len(translations) == len(cues):
                for cue, tr in zip(cues, translations):
                    cue["tr"] = tr
    except Exception:
        pass
    return cues


async def _run_task(task_id: str, *, video_key: str, source_id: str, language: str,
                    url: str | None, headers: dict[str, str],
                    local_audio: Path | None) -> None:
    task = TASKS[task_id]
    try:
        task["status"] = "processing"
        task["progress"] = 0.05

        with tempfile.TemporaryDirectory(prefix="subtitle_") as tmp:
            workdir = Path(tmp)
            if local_audio is not None:
                shutil.copy(local_audio, workdir / "audio.wav")
                wav = workdir / "audio.wav"
            else:
                wav = _extract_online(url or "", headers, workdir)

            segments = _slice_wav(wav, workdir)
            if not segments:
                raise RuntimeError("没有可识别的音轨")

            # 每段起点偏移：第 i 段的 ASR 时间要加上 i*(SEGMENT_SECONDS-OVERLAP)
            offsets = [i * (SEGMENT_SECONDS - OVERLAP_SECONDS) for i in range(len(segments))]
            task["progress"] = 0.15

            async with httpx.AsyncClient() as client:
                per_segment: list[tuple[float, list[dict]]] = []
                for idx, (seg, offset) in enumerate(zip(segments, offsets)):
                    # 串行处理，避免并发打接口导致 429 和返回乱序
                    result = await _transcribe_segment(client, seg, language)
                    per_segment.append((offset, result))
                    task["progress"] = 0.15 + 0.8 * (idx + 1) / len(segments)

            cues = _merge_cues(per_segment, language)
            if not cues:
                raise RuntimeError("没有识别到有效字幕")

            payload = {
                "version": 1,
                "videoId": video_key,
                "lang": language,
                "source": MODEL,
                "createdAt": int(time.time()),
                "cues": cues,
            }
            cues_json = json.dumps(payload, ensure_ascii=False)
            _write_cache(video_key, language, cues_json, source_id)
            task["cues"] = cues_json
            task["status"] = "done"
            task["progress"] = 1.0
    except Exception as exc:  # noqa: BLE001
        task["status"] = "failed"
        task["reason"] = str(exc)[:300]


def _check_source(source_id: str) -> None:
    """服务端自己挡：不命中白名单一律 403，不抽音轨、不生成、不占缓存。"""
    raw = (source_id or "").strip().lower()
    if ":" in raw:
        raw = raw.split(":", 1)[1]
    if not raw or raw not in ENABLED_SUBTITLE_SOURCES:
        raise HTTPException(status_code=403, detail="source not enabled for subtitle")


# ---------------------------------------------------------------------------
# 接口
# ---------------------------------------------------------------------------
@app.post("/subtitle")
async def submit_subtitle(request: Request):
    auth = request.headers.get("authorization")
    _auth(auth)
    content_type = request.headers.get("content-type", "")

    # multipart：本地客户端已抽好的音轨
    if content_type.startswith("multipart/form-data"):
        form = await request.form()
        video_key = str(form.get("video_key") or "")
        source_id = str(form.get("source_id") or "")
        language = str(form.get("language") or "ja")
        upload = form.get("file")
        if not video_key or upload is None:
            raise HTTPException(status_code=400, detail="missing video_key or file")
        _check_source(source_id)  # 服务端白名单拦截，不靠客户端藏按钮
        cached = _read_cache(video_key, language, source_id)
        if cached:
            return {"cues": cached}
        task_id = uuid.uuid4().hex
        TASKS[task_id] = {"status": "pending", "progress": 0, "cues": "", "reason": ""}
        with tempfile.NamedTemporaryFile(delete=False, suffix=".wav") as tmp:
            data = await upload.read()
            tmp.write(data)
            tmp_path = Path(tmp.name)
        asyncio.create_task(
            _run_task(task_id, video_key=video_key, source_id=source_id,
                      language=language, url=None, headers={}, local_audio=tmp_path)
        )
        return {"task_id": task_id}

    # JSON：在线片源，服务端用 ffmpeg 拉流
    try:
        body = await request.json()
    except Exception:
        raise HTTPException(status_code=400, detail="invalid json")
    video_key = str(body.get("video_key") or "")
    source_id = str(body.get("source_id") or "")
    language = str(body.get("language") or "ja")
    url = str(body.get("url") or "")
    headers = body.get("headers") or {}
    if not video_key or not url:
        raise HTTPException(status_code=400, detail="missing video_key or url")
    _check_source(source_id)  # 服务端白名单拦截，不靠客户端藏按钮
    cached = _read_cache(video_key, language, source_id)
    if cached:
        return {"cues": cached}
    task_id = uuid.uuid4().hex
    TASKS[task_id] = {"status": "pending", "progress": 0, "cues": "", "reason": ""}
    asyncio.create_task(
        _run_task(task_id, video_key=video_key, source_id=source_id,
                  language=language, url=url, headers=headers, local_audio=None)
    )
    return {"task_id": task_id}


@app.get("/subtitle/{task_id}")
async def get_subtitle(task_id: str, authorization: str | None = Header(default=None)):
    _auth(authorization)
    task = TASKS.get(task_id)
    if not task:
        raise HTTPException(status_code=404, detail="unknown task")
    return {
        "status": task["status"],
        "progress": task["progress"],
        "cues": task.get("cues", ""),
        "reason": task.get("reason", ""),
    }


@app.get("/health")
async def health():
    return {"ok": True, "model": MODEL, "groq_configured": bool(GROQ_API_KEY)}
