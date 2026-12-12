# -*- coding: utf-8 -*-
"""
對照試聽：「一句一個請求」vs「一個請求念 N 句再依停頓切開」。
Gemini TTS 每天只有 100 次請求，批次錄可以把 10 天壓到 1～2 天，但語調可能變平，要先讓人耳比過。

用法：
  python tool/voice_batch_trial.py --dry        只列出會念哪幾句、要花幾次請求（不打 API）
  python tool/voice_batch_trial.py              實際錄（花 N+1 次 TTS 請求，N 預設 8）
  python tool/voice_batch_trial.py --n 6
  python tool/voice_batch_trial.py --batch-only 只錄批次那一次（1 次請求；單句版已有時用）

輸出：build/voice_samples/batch_trial/NN_單句_<台詞>.wav 與 NN_批次_<台詞>.wav，同號兩個一組對照聽。
不會動 assets/voice 與 tool/voice_engine.json。
"""
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_voice as gv  # noqa: E402
import voice_sample as vs  # noqa: E402

OUT = os.path.join(gv.ROOT, "build", "voice_samples", "batch_trial")
BATCH_STYLE = gv.LINE_BATCH_STYLE


def pick_lines(n: int):
    """從還沒用 Gemini 錄過的台詞裡，依長度平均挑 n 句（短句到長句都有）。"""
    done = {}
    if os.path.exists(gv.ENGINE_LOG):
        with open(gv.ENGINE_LOG, encoding="utf-8") as f:
            done = json.load(f)
    pool = [t for t in dict.fromkeys(gv.LINES)
            if gv.h(t) not in done and not t.isdigit() and len(gv.sound_key(gv.gemini_text(t)).split()) >= 2]
    pool.sort(key=lambda t: (len(t), t))
    if len(pool) <= n:
        return pool
    step = (len(pool) - 1) / (n - 1)
    return [pool[round(i * step)] for i in range(n)]


def split_n(wav_bytes: bytes, n: int):
    """切成 n 段並整理成成品（切段邏輯與正式批次錄共用 gen_voice.split_n）。"""
    raws, rate, info = gv.split_n(wav_bytes, n)
    if raws is None:
        return None, info
    return [gv._finish(x, rate) for x in raws], info


def _name(i: int, kind: str, t: str) -> str:
    return f"{i + 1:02d}_{kind}_{re.sub(r'[^0-9A-Za-z一-鿿]', '', t)[:16]}.wav"


def _save(path: str, pcm: bytes, rate: int):
    with open(path, "wb") as f:
        f.write(vs.to_wav(pcm, rate))


def main():
    n = int(sys.argv[sys.argv.index("--n") + 1]) if "--n" in sys.argv else 8
    batch_only = "--batch-only" in sys.argv
    lines = pick_lines(n)
    cost = 1 if batch_only else len(lines) + 1
    print(f"試聽台詞 {len(lines)} 句，會花 {cost} 次 TTS 請求（聽寫比對走文字模型，不算在 TTS 額度）：")
    for i, t in enumerate(lines):
        src = gv.gemini_text(t)
        print(f"  {i + 1:02d} {t}" + ("" if src == t else f"   （實際餵：{src}）"))
    if "--dry" in sys.argv:
        return
    key = vs.api_key()
    os.makedirs(OUT, exist_ok=True)

    if not batch_only:
        for i, t in enumerate(lines):
            wav = gv._synth_retry(vs, key, gv.gemini_text(t), gv.GEMINI_STYLE)
            pcm, rate, spoken = gv.trim_and_pad(wav)
            _save(os.path.join(OUT, _name(i, "單句", t)), pcm, rate)
            print(f"單句 {i + 1:02d} 完成（{spoken:.2f}s）", flush=True)

    text = "\n".join(gv.gemini_text(t) for t in lines)
    wav = gv._synth_retry(vs, key, text, BATCH_STYLE)
    with open(os.path.join(OUT, "_批次原始.wav"), "wb") as f:
        f.write(wav)  # 切失敗時還能人工聽整段
    segs, info = split_n(wav, len(lines))
    if segs is None:
        print("批次切不開：" + info + "；整段留在 _批次原始.wav")
        return
    print("批次切段：" + info)
    bad = 0
    for i, (t, (pcm, rate, spoken)) in enumerate(zip(lines, segs)):
        _save(os.path.join(OUT, _name(i, "批次", t)), pcm, rate)
        heard = gv.transcribe(key, vs.to_wav(pcm, rate))
        ok = gv.heard_ok(gv.gemini_text(t), heard)
        bad += not ok
        print(f"批次 {i + 1:02d}（{spoken:.2f}s）" + ("" if ok else f"  ⚠ 聽寫不符：「{heard}」"), flush=True)
    print(f"完成，輸出在 {OUT}；批次 {len(lines)} 段中聽寫不符 {bad} 段")


if __name__ == "__main__":
    main()
