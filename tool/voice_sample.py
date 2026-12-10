# -*- coding: utf-8 -*-
"""
Gemini TTS 語音試聽：同一段台詞用多個聲音各念一次，輸出到 build/voice_samples/<聲音>.wav。
用來挑 App 念台詞的聲音（做法沿用 yt-dataviz 的 Interactions API 路徑）。

用法：python tool/voice_sample.py [聲音 ...]
金鑰：環境變數 GEMINI_API_KEY，沒設就讀 tool/secrets.env。免費層每分鐘 3 次，所以每次請求間隔 21 秒。
"""
import base64
import json
import os
import re
import struct
import sys
import time
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "build", "voice_samples")
URL = "https://generativelanguage.googleapis.com/v1beta/interactions"
MODELS = ["gemini-3.8-flash-tts", "gemini-3.8-flash-lite-tts"]
GAP_SEC = 21

# 語氣指示：對幼兒說話的老師，不是播報員。
STYLE = ("A warm, cheerful kindergarten teacher talking to a five-year-old child in "
         "Taiwanese Mandarin: bright, friendly and playful, clearly articulated, "
         "slightly slow, with natural rising intonation on questions. Not a news read.")
TEXT = "嗨！我是企企，一起來玩吧！四十七加二十五，等於多少？七乘以八，等於多少？答對了！你好厲害！"
VOICES = ["Leda", "Zephyr", "Aoede", "Sulafat", "Achernar", "Autonoe",
          "Despina", "Laomedeia", "Callirrhoe"]


def api_key() -> str:
    if os.environ.get("GEMINI_API_KEY"):  # 環境變數優先（臨時換金鑰用）
        return os.environ["GEMINI_API_KEY"]
    with open(os.path.join(ROOT, "tool", "secrets.env"), encoding="utf-8") as f:
        for line in f:
            if line.startswith("GEMINI_API_KEY="):
                return line.split("=", 1)[1].strip()
    raise SystemExit("tool/secrets.env 沒有 GEMINI_API_KEY")


def to_wav(buf: bytes, rate: int = 24000) -> bytes:
    if buf[:4] == b"RIFF":
        return buf
    header = b"RIFF" + struct.pack("<I", 36 + len(buf)) + b"WAVEfmt " + struct.pack(
        "<IHHIIHH", 16, 1, 1, rate, rate * 2, 2, 16) + b"data" + struct.pack("<I", len(buf))
    return header + buf


def synth(key: str, model: str, voice: str, text: str, style: str) -> bytes:
    body = {
        "model": model,
        "input": [{"type": "user_input", "content": [{
            "type": "text", "text": text,
            "annotations": [{"type": "speech_metadata", "style": style}],
        }]}],
        "response_format": {"type": "audio"},
        "generation_config": {"speech_config": [{"voice": voice}]},
    }
    req = urllib.request.Request(URL, data=json.dumps(body).encode("utf-8"), method="POST", headers={
        "Content-Type": "application/json", "x-goog-api-key": key})
    with urllib.request.urlopen(req, timeout=120) as res:
        data = json.loads(res.read())
    for step in data.get("steps") or []:
        for c in step.get("content") or []:
            if c.get("type") == "audio" and c.get("data"):
                return to_wav(base64.b64decode(c["data"]))
    raise RuntimeError("回應沒有 audio 區塊：" + json.dumps(data)[:300])


def main():
    voices = sys.argv[1:] or VOICES
    os.makedirs(OUT, exist_ok=True)
    key = api_key()
    models = list(MODELS)
    last = 0.0
    for v in voices:
        path = os.path.join(OUT, v + ".wav")
        if os.path.exists(path) and os.path.getsize(path) > 1000:
            print("已有", v)
            continue
        while models:
            wait = last + GAP_SEC - time.time()
            if wait > 0:
                time.sleep(wait)
            last = time.time()
            try:
                wav = synth(key, models[0], v, TEXT, STYLE)
                with open(path, "wb") as f:
                    f.write(wav)
                print(f"完成 {v}（{models[0]}，{(len(wav) - 44) / 48000:.1f} 秒）")
                break
            except urllib.error.HTTPError as e:
                msg = re.sub(r"\s+", " ", e.read().decode("utf-8", "replace"))[:300]
                print(f"{models[0]} {v} 失敗 {e.code}: {msg}")
                if e.code in (429, 503, 404):
                    models.pop(0)  # 額度用完或模型不可用 → 換下一個模型
                else:
                    break
        if not models:
            print("所有模型都不可用（多半是今日免費額度用完），停止")
            break


if __name__ == "__main__":
    main()
