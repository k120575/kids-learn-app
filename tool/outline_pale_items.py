# -*- coding: utf-8 -*-
"""
幫太白的插畫描一圈淡藍灰邊線，放在米白／白底上才看得見（不重新生圖、不花錢）。

直接覆寫 assets/images/items/<key>.webp。已描過的圖不要再跑一次（線會越來越粗）；
用 gen_items.py 重新生圖並去背後才需要重跑。

用法：python tool/outline_pale_items.py bone cloud
"""
import os
import sys

from PIL import Image, ImageChops, ImageFilter

ITEMS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "assets", "images", "items")
LINE = (112, 144, 176)
WIDTH = 7  # 512px 圖上的線寬


def outline(path):
    im = Image.open(path).convert("RGBA")
    size = im.size
    # 圖貼齊邊緣時線會被裁掉：先縮一點留出空間
    pad = WIDTH + 3
    inner = im.resize((size[0] - pad * 2, size[1] - pad * 2), Image.LANCZOS)
    im = Image.new("RGBA", size, (255, 255, 255, 0))
    im.paste(inner, (pad, pad))
    alpha = im.getchannel("A")
    solid = alpha.point(lambda v: 255 if v > 110 else 0)
    grown = solid.filter(ImageFilter.MaxFilter(WIDTH * 2 + 1)).filter(ImageFilter.GaussianBlur(1.5))
    base = Image.new("RGBA", size, LINE + (0,))
    base.putalpha(ImageChops.lighter(grown, Image.new("L", size, 0)))
    Image.alpha_composite(base, im).save(path, "WEBP", quality=90, method=6)


if __name__ == "__main__":
    for key in sys.argv[1:]:
        outline(os.path.join(ITEMS, key + ".webp"))
        print("已描邊：", key)
