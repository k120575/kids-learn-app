# -*- coding: utf-8 -*-
"""
產生「內文中文字型」的 subset：assets/fonts/body-notosanstc-{regular,bold}.ttf（family BodyCJK）。

為什麼需要（只跟網頁版有關）：
  Android 用系統字型顯示中文，不需要自帶。但 Flutter 網頁版沒有系統字型可用，
  遇到中文會在「執行時」向 Google Fonts 一小塊一小塊下載 Noto Sans TC；下載完成前
  每個字都顯示成打叉的方框（豆腐框），而且等於讓小孩的瀏覽器連到第三方網域。
  把同一套字型（Noto Sans TC，OFL）subset 後自帶，啟動時就載好：不閃豆腐框、不連外。
  主題裡只有網頁版把 BodyCJK 放進 fontFamilyFallback（lib/core/theme.dart）。

何時要重跑：lib/ 或 server/src/ 新增了「之前沒出現過的」中文字或全形符號。
  沒重跑不會壞，只是那幾個新字會退回向 Google 下載（會閃一下豆腐框）。

用法：
  1. 下載完整可變字型（OFL 免費）：
       https://github.com/google/fonts/tree/main/ofl/notosanstc  → NotoSansTC[wght].ttf
  2. python tool/subset_body_font.py <NotoSansTC[wght].ttf 路徑>

需要：pip install fonttools
"""
import glob
import os
import sys

from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES = [("lib", "*.dart"), (os.path.join("server", "src"), "*.ts")]
# 字重：App 內文只用 normal(400) 與 bold(700)。
WEIGHTS = [("regular", 400), ("bold", 700)]
# 使用者會自己輸入的字（小孩名字）不可能全收；收常見全形標點與注音，其餘靠程式碼掃描。
EXTRA = "，。、！？：；「」『』（）《》〈〉…—～·％＋－×÷＝　" + "".join(
    chr(c) for c in range(0x3105, 0x3130)
) + "ˊˇˋ˙"


def collect_chars() -> str:
    chars = set(EXTRA)
    for folder, pattern in SOURCES:
        for path in glob.glob(os.path.join(ROOT, folder, "**", pattern), recursive=True):
            with open(path, encoding="utf-8") as fh:
                for ch in fh.read():
                    if ord(ch) > 0x7F:
                        chars.add(ch)
    return "".join(sorted(chars))


def main() -> None:
    if len(sys.argv) < 2:
        sys.exit("用法：python tool/subset_body_font.py <NotoSansTC[wght].ttf 路徑>")
    full_font = sys.argv[1]
    if not os.path.isfile(full_font):
        sys.exit(f"找不到完整字型：{full_font}")

    chars = collect_chars()
    cmap = TTFont(full_font).getBestCmap()
    covered = [c for c in chars if ord(c) in cmap]
    print(f"掃到 {len(chars)} 個非 ASCII 字元，字型涵蓋 {len(covered)} 個（其餘多為 emoji，由 NotoColorEmoji 負責）")

    for name, wght in WEIGHTS:
        font = instancer.instantiateVariableFont(TTFont(full_font), {"wght": wght})
        opts = subset.Options()
        opts.layout_features = ["*"]
        opts.name_IDs = ["*"]
        opts.notdef_outline = True
        sub = subset.Subsetter(opts)
        # 只收中文與符號；ASCII 數字/英文留給預設字型（Roboto），避免改變現有版面。
        sub.populate(unicodes=[ord(c) for c in covered])
        sub.subset(font)
        out = os.path.join(ROOT, "assets", "fonts", f"body-notosanstc-{name}.ttf")
        font.save(out)
        print(f"完成 → {out}（{round(os.path.getsize(out) / 1024, 1)} KB）")


if __name__ == "__main__":
    main()
