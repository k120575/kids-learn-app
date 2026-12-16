# -*- coding: utf-8 -*-
"""
難錄的算式片段重錄：每輪把還缺的句子 5 句一批各錄一次，連錄幾輪，
每段從所有合格的錄音裡挑「長度最接近正常」的那次（單句重試到過關很燒額度）。

用法：python tool/voice_retake.py [輪數] [請求上限] [清單.json]
清單：{"pieces": ["算式:加53", …], "median": {"加|2": 1.23, …}}，指定已錄過但要重錄的片段；
錄成的會從清單移除，中位數固定用清單裡的（避免越錄越短、標準一直變）。沒給清單就只補還沒錄的。
"""
import json
import os
import sys
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_voice as g  # noqa: E402
import voice_sample as vs  # noqa: E402

MAX_RATIO = 1.15   # 採用上限：同類中位數的倍數（Kevin 嫌長的片段多在 1.2 倍以上）
GOOD_RATIO = 1.10  # 已有這麼好的一次就不用再錄（同 gen_voice 的檢查標準）
MIN_RATIO = 0.65   # 短過這個可能是字被切掉
TARGET = 0.95      # Kevin 2026-12-16 說可以的片段大多落在中位數略短
STYLE = (g.GEMINI_STYLE.replace("at a relaxed, unhurried pace (a little slower than normal conversation)",
                                "at a normal conversational pace")
         + " Leave a clear silence of about half a second at every comma. Say each number and each operator crisply: end every "
         "syllable promptly, never stretch the last syllable before a comma, and never pause inside a "
         "number or between the operator and its number.")


def main():
    rounds = int(sys.argv[1]) if len(sys.argv) > 1 else 5
    g._budget["left"] = int(sys.argv[2]) if len(sys.argv) > 2 else 12
    g.PIECE_MAX_RATIO = 99  # 長度改由這裡挑，gen_voice 的檢查只留「中間有空隙」
    key = vs.api_key()
    with open(g.ENGINE_LOG, encoding="utf-8") as f:
        done = json.load(f)
    tag = f"{g.GEMINI_MODEL}/{g.GEMINI_VOICE}"
    g._piece_bad("算式:加50", (b"\x00\x10" * 24000, 24000, 0.5))  # 載入各類中位數
    med = g._piece_median
    list_path = sys.argv[3] if len(sys.argv) > 3 else None
    todo = None
    if list_path:
        with open(list_path, encoding="utf-8") as f:
            todo = json.load(f)
        for c, v in todo["median"].items():
            op, size = c.split("|")
            med[(op, int(size))] = v
    split3 = g.split3
    # 停頓短一點也能切，但要比句內其他空隙長很多才算數
    g.split3 = lambda w: next((r for r in (split3(w), split3(w, 7, 2.5)) if r[0]), split3(w))

    items = []
    for n in range(1, g.MATH_MAX + 1):
        for op in ("加", "減", "乘以"):
            keep = {1: f"算式:{op}{n}"}
            if op == "加":
                keep[0] = f"算式:{n}"
            keep = {i: k for i, k in keep.items() if k in g.MATH_PIECES
                    and (k in todo["pieces"] if todo else g.h(k) not in done)}
            if keep:
                items.append((n, op, keep))

    def ratio(piece):
        m = med.get(g._piece_class(piece[0]))
        return piece[3] / m if m else 1.0

    best = {}

    def job(group):
        text = "\n".join(f"{g.zh_num(n)}，{op}{g.zh_num(n)}，等於多少？" for n, op, _ in group)
        style = STYLE + g.BATCH_STYLE.format(gap="two full seconds")
        raws, rate, info = g.split_n(g._synth_retry(vs, key, text, style), len(group))
        if raws is None:
            return [], [info]
        got, notes = [], []
        for (n, op, keep), x in zip(group, raws):
            wav = g._raw_wav(vs, x, rate)
            for i, k in keep.items():  # 分開檢查：數字段壞了不連累運算段
                p, why = g._math_pieces(vs, key, wav, n, op, {i: k})
                got += p
                if why:
                    notes.append(f"{k[3:]}（{why}）")
        return got, notes

    saved = set()

    def save():
        for k, p in best.items():  # 每輪都存：中斷時已錄好的不用重錄
            if ratio(p) > MAX_RATIO:
                continue
            g.to_mp3(p[1], p[2], os.path.join(g.OUT, g.h(k) + ".mp3"))
            done[g.h(k)] = {"engine": tag, "text": k, "sec": round(p[3], 2)}
            saved.add(k)
        g._save_log(done)
        g.write_manifest([g.h(t) for t in list(g.LINES) + g.MATH_PIECES])
        if todo:
            left = [k for k in todo["pieces"] if k not in saved]
            with open(list_path, "w", encoding="utf-8") as f:
                json.dump({"pieces": left, "median": todo["median"]}, f, ensure_ascii=False)

    for r in range(rounds):
        pend = [it for it in items if g._budget["left"] > 0 and any(k not in best or ratio(best[k]) > GOOD_RATIO for k in it[2].values())]
        if not pend:
            break
        pend = pend[r % len(pend):] + pend[:r % len(pend)]  # 換順序，避免每次同一句排在最後
        with ThreadPoolExecutor(max_workers=2) as ex:
            futs = [ex.submit(job, pend[i:i + 5]) for i in range(0, len(pend), 5)]
            for f in futs:
                try:
                    got, notes = f.result()
                except (g.BudgetDone, RuntimeError) as e:
                    print("  停止：", repr(e)[:200], flush=True)
                    continue
                for p in got:
                    if ratio(p) < MIN_RATIO:
                        continue
                    if p[0] not in best or abs(ratio(p) - TARGET) < abs(ratio(best[p[0]]) - TARGET):
                        best[p[0]] = p
                print(f"第 {r + 1} 輪：" + "、".join(f"{p[0][3:]} {ratio(p):.2f}" for p in got)
                      + ("  ⚠ " + "；".join(notes) if notes else ""), flush=True)

        save()
    missing = [k[3:] for it in items for k in it[2].values() if k not in saved]
    print(f"用了 {g._budget['used']} 次請求，換上 {len(saved)} 段，還缺 {len(missing)} 段：" + "、".join(missing))


if __name__ == "__main__":
    main()
