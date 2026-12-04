# -*- coding: utf-8 -*-
"""
把彩色 emoji 字型 NotoColorEmoji subset 成「只留 emoji、拿掉 ASCII」。

背景：App 用 NotoColorEmoji 當全域字型 fallback（assets/fonts/NotoColorEmoji.ttf），
確保各裝置 emoji 顯示一致。但這支字型的 cmap 含 ASCII 0-9（給 1️⃣ 之類 keycap 用），
當它在 fallback 時，Flutter 會用它來畫一般數字 → 「3-4」變成寬間距的 emoji 數字。

解法：移除 0x20–0x7F（ASCII）字符，這樣它無法提供一般數字/英文，
那些字就回到正常文字字型；真正的 emoji（皆 > 0x7F，含 ZWJ/變異選擇子）全保留。
被拿掉的 keycap（如 7️⃣）會自動退回系統字型顯示，不受影響。

來源字型（OFL/Apache，可再散布）：
  https://github.com/googlefonts/noto-emoji/raw/main/fonts/NotoColorEmoji.ttf
（CBDT 點陣彩色版，Flutter/Skia 對 CBDT 支援最穩）

另外只保留「lib/ 內實際出現過的 emoji」（2026-12 起）：完整字型約 10MB，網頁版啟動時
要整個下載完才畫得出第一個畫面；App 實際只用到幾百個 emoji，subset 後約 1–2MB。
ZWJ(200D)、變異選擇子(FE0F)、膚色修飾符一律保留，GSUB 連字（👨‍👩‍👧 這類組合）會跟著留下。

何時要重跑：lib/ 新增了「之前沒用過的」emoji。沒重跑的話那個 emoji 在 Android 會退回
系統字型（舊機可能是空白框）、在網頁會退回向 Google 下載。
⚠️ repo 裡的字型已是 subset，重跑時輸入一定要給「完整字型」，不能拿 subset 再 subset：
  https://github.com/googlefonts/noto-emoji/raw/main/fonts/NotoColorEmoji.ttf

用法：
  python tool/subset_emoji_font.py <完整 NotoColorEmoji.ttf> [輸出.ttf]
  輸出預設 assets/fonts/NotoColorEmoji.ttf。
  加 --all 則不依 lib/ 篩選，只拿掉 ASCII（舊行為）。
"""
import glob
import os
import sys

from fontTools.ttLib import TTFont
from fontTools import subset

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_OUT = os.path.join(ROOT, "assets", "fonts", "NotoColorEmoji.ttf")
# 組合序列需要的「膠水」：ZWJ、變異選擇子、膚色修飾符、keycap 圈、標籤序列結尾。
ALWAYS_KEEP = {0x200D, 0xFE0E, 0xFE0F, 0x20E3, 0xE007F} | set(range(0x1F3FB, 0x1F400))


def used_codepoints() -> set:
    used = set()
    for path in glob.glob(os.path.join(ROOT, "lib", "**", "*.dart"), recursive=True):
        with open(path, encoding="utf-8") as fh:
            used.update(ord(ch) for ch in fh.read() if ord(ch) > 0x7F)
    return used


def main() -> None:
    args = [a for a in sys.argv[1:] if a != "--all"]
    keep_all = "--all" in sys.argv[1:]
    if not args:
        sys.exit("用法：python tool/subset_emoji_font.py <完整 NotoColorEmoji.ttf> [輸出.ttf] [--all]")
    src = args[0]
    out = args[1] if len(args) > 1 else DEFAULT_OUT

    font = TTFont(src)
    codepoints = set()
    for table in font["cmap"].tables:
        codepoints.update(table.cmap.keys())
    # 保留所有非 ASCII 字符（emoji 都 > 0x7F；ZWJ 0x200D、變異選擇子 0xFE0F 也都保留）。
    keep = {u for u in codepoints if not (0x20 <= u <= 0x7F)}
    if not keep_all:
        keep &= used_codepoints() | ALWAYS_KEEP
    keep = sorted(keep)

    opts = subset.Options()
    opts.layout_features = ["*"]   # 保留 GSUB：emoji ZWJ 連字序列需要
    opts.name_IDs = ["*"]
    opts.glyph_names = True
    opts.notdef_outline = True
    opts.recalc_timestamp = False
    opts.drop_tables = []          # 不要丟表（保留 CBDT/CBLC 彩色點陣）

    ss = subset.Subsetter(options=opts)
    ss.populate(unicodes=keep)
    ss.subset(font)
    font.save(out)
    print(f"subset done: kept {len(keep)} codepoints -> {out} ({round(os.path.getsize(out) / 1024)} KB)")


if __name__ == "__main__":
    main()