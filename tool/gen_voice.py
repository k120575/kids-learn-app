# -*- coding: utf-8 -*-
"""
把 App 所有台詞用 edge-tts（zh-TW HsiaoChen 神經網路國語）烤成 mp3。
檔名 = md5(台詞)[:16].mp3，與 Dart 端 AudioService 的雜湊一致。
同時輸出 lib/content/voice_manifest.dart（已烤台詞的雜湊集合）。

用法：python tool/gen_voice.py
新增/修改台詞後重跑即可（已存在的音檔會跳過）。

換成 Gemini TTS（Kevin 2026-12-10 選定 Achernar，全 App 重錄）：
    python tool/gen_voice.py --engine gemini [--batch] [--limit N] [--dry]
--batch：一個請求念多句再依停頓切開（省請求數）；--limit：本次最多打幾次 TTS 請求；--dry：只算數量不錄。
會把每一句用 Gemini 重錄並覆蓋 assets/voice 裡的 mp3；錄過的記在 tool/voice_engine.json，
中斷後重跑會接著做。金鑰：環境變數 GEMINI_API_KEY 或 tool/secrets.env（要有付費額度，
免費層每天約 10 次做不完）。可疑的音檔（長度跟字數對不上）會列在 build/voice_qa.txt。
"""
import asyncio
import hashlib
import json
import os
import subprocess
import sys
import threading
import time
import urllib.error
import wave

import edge_tts

VOICE = "zh-TW-HsiaoChenNeural"
RATE = "-3%"   # 語速
PITCH = "+30Hz"  # 提高音高 → 更年輕、活潑、像對小孩說話（不那麼機器人/成人）
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "assets", "voice")
MANIFEST = os.path.join(ROOT, "lib", "content", "voice_manifest.dart")

# ---- 所有台詞 ----
STATIC = [
    # 鼓勵 / 回饋
    "太棒了！", "答對了！", "你好厲害！", "你做到了！", "好棒喔！",
    "再試一次", "全部完成，好棒！", "太棒了，你得到一張新貼紙！",
    # 首頁 / 導覽 / 吉祥物企企
    "嗨！我是企企，一起來玩吧！",
    "3-4 歲", "4-5 歲", "5-6 歲", "7-8 歲", "這個還在準備中喔", "貼紙簿",
    "語文", "邏輯數學", "空間", "音樂", "動腦",
    "聽音指圖", "聲音尋寶", "數數點點", "顏色分類",
    "形狀配對", "拼拼圖", "樂器配對", "節奏跟打",
    "加減法", "記憶翻牌", "找不同", "找規律",
    # 聽音指圖：50 題庫的「找出X」由下方 VOCAB 自動產生
    # 聲音尋寶 / 樂器配對（改用真實音效，提示改成通用句）
    "這是誰的聲音？", "這是什麼樂器的聲音？",
    # 數數點點（「數」唸 ㄕㄨˇ：用「數一數」動詞形式，避免 TTS 念成 ㄕㄨˋ）
    "數一數，有幾個呢？", "再數一數",
    # 拖曳遊戲 intro
    "把一樣顏色的點點，放進一樣顏色的籃子！", "把形狀放進一樣的洞洞裡！",
    "把積木疊起來，拼出圖案！",
    "顏色和形狀都要一樣，才放得進去喔！",
    # 遊戲標題（會被念出來）
    "進階分類", "走迷宮",
    # 迷宮
    "用箭頭幫小老鼠走到起司！", "你走到了！",
    # 節奏
    "聽聽看，這樣拍", "換你拍！",
    # 5-6 新遊戲
    "算算看！", "翻翻看，找出一樣的！", "用箭頭找路走到起司！",
    "哪裡不一樣？點出來！", "找出規律，補上空格！",
    # 5-6 語文（遊戲標題 + 指示）
    "哪一個不一樣？", "找出相反的！", "找不同類", "反義詞",
    # 5-6 數學（加減法念題 + 比大小）
    "加", "減", "等於多少？", "點最大的！", "點最小的！", "比大小",
    # 新增：休息提醒
    "我們玩好久囉，休息一下吧！",
    # 新增：遊戲標題（會被念出來）
    "認國字", "注音開頭", "跟我念",
    # 4-5 改版：注音對對碰（標題 + 配對引導）、認國字看圖選字（看圖選字引導）
    "注音對對碰",
    "找出一樣的注音，把兩個一樣的點在一起！",
    "這是什麼？點下面的字聽聽看，選好再按確定！",
    # 主題世界問候（探索地圖）
    "歡迎來到遊樂園！想先玩哪個設施呢？",
    "太空船長，準備好探索星球了嗎？",
    # 主題站點名稱（點下去會念）
    "故事屋", "數字摩天輪", "積木城堡", "音樂馬戲團", "鏡子迷宮",
    "文字星", "數學星", "積木星", "音波星", "謎題星",
    # 獎盃解鎖
    "太棒了，你得到一個新獎盃！",
    # ===== 7-8 歲・魔法學院 =====
    # 問候 + 站點名稱
    "歡迎入學，小魔法師！今天想上哪一堂課呢？",
    "咒語學院", "鍊金數字", "魔法陣", "音波魔法", "智慧之塔",
    # 遊戲標題（點下去/開場會念）
    "量詞高手", "大數加減", "乘法魔法", "大迷宮",
    "對稱鏡像", "拼圖高手", "節奏進階", "音波記憶", "數獨小將",
    # 乘法念題（沿用加減法分段念法）
    "乘以",
    # 各新遊戲指示語
    "看著鏡子，把另一半補成一樣！",
    "仔細聽，記住順序！", "換你了！",
    "每一行、每一列都不能有一樣的！",
    "看看完成圖，把每一塊拼回正確的位置！",
    # ===== 3-4 動腦新遊戲（標題 + 指示）=====
    "找一樣", "什麼不見了", "接下去",
    "找出一樣的！", "看清楚，記住它們！", "什麼不見了？", "接下去是什麼？",
    # 什麼不見了：記憶階段逐一念出的物件名（替孩子做語音標記）
    "小狗", "小貓", "兔子", "青蛙", "猴子", "企鵝", "狐狸", "老虎", "獅子", "牛",
    "蘋果", "香蕉", "草莓", "葡萄", "汽車", "火箭", "足球", "氣球", "彩虹", "星星",
    "花", "冰淇淋", "禮物", "蝴蝶", "魚", "西瓜", "蜜蜂",
    # ===== 4-5 空間新招牌遊戲（標題 + 開場引導）=====
    "積木照樣蓋", "看看上面的積木，照著蓋出一模一樣的！",
    "拼出圖形", "用小形狀，拼出上面的圖案！",
    # ===== 5-6 空間新遊戲（標題 + 指示）=====
    "轉轉看", "轉一轉，哪一個一樣？",
    # ===== 音樂領域聽辨新遊戲（標題 + 開場引導）=====
    "高高低低", "快快慢慢", "大聲小聲", "音的長短", "聲音往哪裡走",
    "高高的聲音，點小鳥；低低的聲音，點大象！",
    "快快的聲音，點兔子；慢慢的聲音，點烏龜！",
    "大聲的，點獅子；小聲的，點老鼠！",
    "一個長長的音，點一個音符；兩個短短的音，點兩個音符！",
    "聲音往上爬，點上面的箭頭；往下溜，點下面的箭頭！",
    "這首對嗎", "聽聽看這首歌，對的點笑臉，怪怪的點摀耳朵！",
    # 哪個音不對：先報歌名（須與 music_levels.dart 的 _tuneNames 一致）
    "小星星", "兩隻老虎", "小蜜蜂", "生日快樂",
]

# 國字認讀（聽詞點字）—— 須與 lib/content/literacy_levels.dart 的 hanziVocab 一致
HANZI = [
    "大", "小", "上", "下", "中", "山", "水", "火", "木", "日",
    "月", "人", "口", "手", "目", "牛", "馬", "魚", "鳥", "花",
    "草", "天", "雨", "星", "門", "車",
    "我", "你", "他", "爸", "媽", "哥", "姐", "弟", "妹", "兄",
    "雲", "風", "雪", "石", "田", "禾", "竹", "米", "貝", "蟲",
    "羊", "犬", "立", "飛", "走", "心",
]
HANZI_LINES = [f"找出{c}" for c in HANZI]

# 注音開頭辨識 —— 須與 literacy_levels.dart 的 zhuyinWords 第一欄一致
ZHUYIN_WORDS = [
    "貓", "狗", "兔", "豬", "雞", "鹿", "虎", "蛇", "包", "球",
    "車", "花", "書", "筆", "傘", "帽", "糖", "風", "火", "山",
    "草", "門",
    "杯", "盤", "馬", "飯", "刀", "湯", "鳥", "籃", "哥", "褲",
    "河", "家", "橋", "箱", "桌", "船", "手", "肉", "嘴", "菜",
    "鎖", "鼻", "葡", "蜂", "燈", "狼", "龜", "猴",
]
ZHUYIN_LINES = [f"『{w}』開頭的注音是哪一個？" for w in ZHUYIN_WORDS]

# 跟我念（親子共學）—— 須與 literacy_levels.dart 的 readAloud34 / readAloud45 一致
READ_ALOUD = [
    # 3-4：完整句 5-7 字（含自己／喜歡／在…），不用艱深詞（須與 readAloud34 一致，共 50）
    "我自己刷牙", "我自己洗手", "我會自己吃飯", "我喝一杯牛奶", "我吃了一個蘋果",
    "小狗在啃骨頭", "小貓在喝牛奶", "我自己穿衣服", "媽媽抱著小寶寶", "我最愛我媽媽",
    "我把玩具收好", "弟弟在玩積木", "爸爸開車出門", "小鳥在天上飛", "太陽公公出來了",
    "我喜歡吃麵麵", "妹妹在喝果汁", "哥哥在吃香蕉", "我自己洗臉", "我自己穿鞋子",
    "我戴上小帽子", "媽媽在廚房煮飯", "爸爸坐著看報紙", "阿公在院子澆花", "阿嬤在掃地",
    "小狗追著皮球跑", "小貓睡得好香", "小魚在水裡游泳", "蝴蝶飛過來了", "大象在河邊洗澡",
    "猴子喜歡爬樹", "兔子愛吃紅蘿蔔", "我喜歡畫圖", "我和媽媽在看書", "我開心地唱歌",
    "我跟著音樂跳舞", "我們一起玩球", "我牽著媽媽的手", "我抱著小熊睡覺", "我幫忙把門打開",
    "睡覺前要關燈", "我吃完早餐了", "我們一起吃晚餐", "我洗一個香香的澡", "我自己穿襪子",
    "弟弟在吃餅乾", "我幫媽媽做事", "月亮出來了", "下雨了要撐傘", "我和爸爸去散步",
    # 4-5：更長更豐富 6-10 字（須與 readAloud45 一致，共 50）
    "今天的天氣真好", "我很喜歡看故事書", "小鳥在樹上唱歌", "起床後要刷牙洗臉", "彩虹有七種顏色",
    "謝謝老師教我知識", "請大家排好隊伍", "別人幫助你要說謝謝", "我會寫自己的名字", "我一天一天長大了",
    "請問我可以幫忙嗎", "我們一起合作玩遊戲", "玩好以後記得洗手", "晚安，祝你做個好夢", "我會自己穿好衣服",
    "我會收拾自己的玩具", "我喜歡吃新鮮的水果", "我每天都會運動", "過馬路要看紅綠燈", "上學記得不要遲到",
    "借東西要先問可以嗎", "謝謝你願意幫助我", "排隊的時候要有耐心", "吃飯以前一定要洗手", "睡覺以前要先刷牙",
    "我學會自己吃飯了", "玩具玩完要放回原位", "看書讓我覺得很開心", "我最喜歡畫畫了", "下雨天要記得帶傘",
    "天氣冷的時候要穿外套", "多吃蔬菜身體更健康", "早睡早起精神才會好", "我很愛我的家人", "好朋友要互相幫助",
    "垃圾要丟進垃圾桶", "走在路上要小心車子", "生氣的時候我會深呼吸", "我會主動跟人說謝謝", "做錯事要勇敢說對不起",
    "我會幫忙做家事", "我們要愛護小動物", "我們一起保護大自然", "我長大想要當醫生", "我每一天都很快樂",
    "我學會自己上廁所了", "紅燈要停綠燈才能走", "看到長輩要主動問好", "用完的東西要物歸原處", "我是一個乖寶寶",
]

# 注音連連看（4-5）—— 配對成功時念的「注音讀音」。須與 lang45_levels.dart 的
# zhuyinMatchPool 第二欄一致。只收 edge-tts 念得出來的聲母音節形式（裸符號念不出）。
ZHUYIN_SYLLABLES = [
    "ㄅㄛ", "ㄆㄛ", "ㄇㄛ", "ㄈㄛ", "ㄉㄜ", "ㄊㄜ", "ㄋㄜ", "ㄌㄜ",
    "ㄍㄜ", "ㄎㄜ", "ㄏㄜ", "ㄐㄧ", "ㄑㄧ", "ㄒㄧ",
]

# 認國字看圖選字（4-5）—— 點字時念的「逐字讀音」。須與 lang45_levels.dart 的
# hanziPictureItems 第一欄一致。
HANZI_PIC = [
    "月", "日", "山", "火", "水", "木", "花", "牛", "馬", "魚",
    "鳥", "羊", "雨", "星", "車", "門", "手", "雲", "雪", "傘",
]

# 聽音指圖 50 題庫（須與 lib/content/language_levels.dart 的 listenVocab 一致）
VOCAB = [
    "小狗", "小貓", "小魚", "牛", "豬", "青蛙", "小鳥", "兔子", "老虎", "獅子",
    "大象", "猴子", "熊", "企鵝", "鴨子", "雞", "綿羊", "馬", "蝴蝶", "烏龜",
    "蘋果", "香蕉", "葡萄", "草莓", "西瓜", "橘子", "紅蘿蔔", "玉米", "麵包", "蛋糕",
    "餅乾", "冰淇淋", "牛奶", "蛋", "糖果", "汽車", "公車", "飛機", "火車", "腳踏車",
    "帆船", "皮球", "氣球", "雨傘", "帽子", "太陽", "月亮", "星星", "花", "樹",
]
LISTEN = [f"找出{n}" for n in VOCAB]

# 4-5 進階 50 詞（須與 lib/content/lang45_levels.dart 的 listenVocab45 一致）
VOCAB45 = [
    "長頸鹿", "斑馬", "刺蝟", "水獺", "袋鼠", "蝴蝶", "章魚", "螃蟹", "蜜蜂", "貓頭鷹",
    "鸚鵡", "企鵝", "烏龜", "樹懶", "海豚", "直升機", "火車", "機車", "消防車", "救護車",
    "警車", "帆船", "火箭", "腳踏車", "拖拉機", "火山", "高山", "海浪", "小島", "彩虹",
    "雲", "雪人", "仙人掌", "披薩", "拉麵", "壽司", "沙拉", "甜甜圈", "三明治", "西瓜",
    "鳳梨", "葡萄", "望遠鏡", "小提琴", "相機", "指南針", "書", "鑰匙", "玩具熊", "禮物",
]
LISTEN45 = [f"找出{n}" for n in VOCAB45]

# 5-6 認國字進階（須與 lib/content/lang56_levels.dart 的 hanziVocab56 一致）
HANZI56 = [
    "我", "你", "他", "好", "是", "有", "看", "來", "去", "坐",
    "走", "吃", "喝", "玩", "笑", "哭", "飛", "跑", "跳", "唱",
    "春", "夏", "秋", "冬", "風", "雪", "雲", "白", "紅", "黃",
    "早", "晚", "多", "少", "開", "心",
    "高", "矮", "長", "短", "老", "新", "快", "慢", "前", "後",
    "左", "右", "東", "西",
]
HANZI56_LINES = [f"找出{c}" for c in HANZI56]

# 5-6 注音開頭進階（須與 lang56_levels.dart 的 zhuyinWords56 第一欄一致）
ZHUYIN56_WORDS = [
    "班", "盤", "門", "飯", "刀", "湯", "鳥", "臉", "哥", "褲",
    "海", "家", "七", "鞋", "紙", "窗", "手", "日", "字", "菜", "傘",
    "杯", "婆", "馬", "蜂", "燈", "兔", "牛", "籃", "龜", "哭",
    "猴", "雞", "球", "箱", "豬", "船", "山", "肉", "嘴", "草",
    "鎖", "鼻", "葡", "帽", "河", "橋", "狼", "貓", "狗",
]
ZHUYIN56_LINES = [f"『{w}』開頭的注音是哪一個？" for w in ZHUYIN56_WORDS]

# 5-6 量詞高手（須與 lang56_levels.dart 的 measureWords 第一欄一致）
MEASURE_NOUNS = [
    "狗", "魚", "樹", "花", "車", "書", "紙", "筆", "牛", "船",
    "傘", "山", "衣服", "房子", "蛋", "蘋果",
    "貓", "鳥", "馬", "大象", "獅子", "鞋子", "襪子", "筷子", "手套", "眼鏡",
    "椅子", "桌子", "床", "報紙", "餅乾", "吐司", "香蕉", "黃瓜", "圍巾", "褲子",
    "裙子", "外套", "帽子", "葡萄", "鑰匙", "刀", "鎖", "球", "星星", "雲",
    "蠟燭", "信", "歌", "畫",
]
MEASURE_LINES = [f"{n}，要用哪個量詞？" for n in MEASURE_NOUNS]

# 反義詞：念出題目的「概念詞」並出題，例如「找出快的相反」。概念詞要與
# lib/content/lang45_levels.dart 的 oppositeLabels 完全一致（emoji→概念詞）。
OPPOSITE_WORDS = [
    "開心", "難過", "白天", "晚上", "快", "慢", "上", "下", "左", "右",
    "熱", "冷", "好", "壞", "大", "小", "年輕", "年老", "大聲", "小聲",
    "動", "不動", "對", "錯", "白", "黑", "濕", "乾", "輕", "重",
    "加", "減", "完整", "破掉", "關", "開",
]
OPPOSITE_LINES = [f"找出{w}的相反" for w in OPPOSITE_WORDS]

# 動態變體
NUMBERS = [str(i) for i in range(1, 101)]         # 1~100（大數加減 / 乘法念題）
TOTALS = [f"一共 {n} 個！" for n in range(3, 16)]   # 3~15

# 算式念題的片段（只有 Gemini 模式會錄）。半句話單獨送給模型會被它自己補成別的算式
#（2026-12-10 實測「25等於多少？」念成「二加五等於多少」），所以改成錄完整句
# 「四十七，加四十七，等於多少？」再依逗號停頓切成三段，出題時交叉組合：
#   算式:47 ＋ 算式:加25 ＋ 算式:等於多少？
# 範圍：大數加減上限 100、挑戰難度再 +10 → 1~110；乘法右邊 2~10。
MATH_MAX = 110
MATH_EQ = "算式:等於多少？"
MATH_PIECES = ([f"算式:{n}" for n in range(1, MATH_MAX + 1)]
               + [f"算式:{op}{n}" for op in ("加", "減") for n in range(1, MATH_MAX + 1)]
               + [f"算式:乘以{n}" for n in range(1, 11)] + [MATH_EQ])

LINES = (STATIC + LISTEN + LISTEN45 + NUMBERS + TOTALS
         + HANZI_LINES + ZHUYIN_LINES + READ_ALOUD
         + HANZI56_LINES + ZHUYIN56_LINES + MEASURE_LINES
         + ZHUYIN_SYLLABLES + HANZI_PIC + OPPOSITE_LINES)


# 破音字修正：{雜湊/顯示用字 : 實際餵給 TTS 的同音字}。
# 音檔仍存在「顯示字」的雜湊下，App 端照常用顯示字查表播放。
# 「數數點點」的「數」是動詞要唸 ㄕㄨˇ，但 edge-tts 會唸成名詞 ㄕㄨˋ；
# 用同音的「鼠」（ㄕㄨˇ）逼出正確聲調，聽起來與「數數」完全一致。
PRONOUNCE = {
    "數數點點": "鼠鼠點點",
    # 副詞「地」在「開心地唱歌」要唸輕聲 ㄉㄜ˙，但 edge-tts 易誤唸成 ㄉㄧˋ（土地）；
    # 用同音的「的」（ㄉㄜ˙）逼出正確輕聲，聽起來完全一致。
    "我開心地唱歌": "我開心的唱歌",
}


def h(t: str) -> str:
    return hashlib.md5(t.encode("utf-8")).hexdigest()[:16]


# ===================== Gemini TTS =====================
GEMINI_VOICE = "Achernar"
GEMINI_MODEL = "gemini-3.8-flash-tts"
# 語氣：對幼兒說話的老師。語速 Kevin 要「介於稍慢與慢之間」（2026-12-10 試聽回饋）。
GEMINI_STYLE = ("A warm, cheerful kindergarten teacher talking to a five-year-old child in "
                "Taiwanese Mandarin: bright, friendly and playful, clearly articulated, "
                "at a relaxed, unhurried pace (a little slower than normal conversation), "
                "with natural rising intonation on questions. Not a news read.")
# Gemini 專用的字詞替換（子字串）：吉祥物「企企」是四聲，模型會念成大陸讀音三聲
#（連讀變調聽起來像「奇企」），改餵同音的「氣氣」。Kevin 試聽確認正確。
GEMINI_REPLACE = {"企企": "氣氣"}
# Gemini 專用的整句替換（Kevin 2026-12-12 說用對照表處理）。這幾句沒有破音字，
# 是短句被模型斷錯詞（找出門→「找 出門」）或開頭單字含糊帶過，聽寫一直不過。
# 同樣的字加上引號把要強調的字框出來；雜湊仍用顯示字，聽寫比對只看漢字不受引號影響。
GEMINI_PRONOUNCE = {
    "數數點點": "鼠鼠點點！",  # 四個三聲連在一起容易念糊，加驚嘆號念得較開（Kevin 2026-12-16 試聽選的）
    "找出門": "找出「門」",
    "聲音往哪裡走": "聲音往哪裡走？",  # 不要加引號：被引號框住的字會被強調、拉長音
}
ENGINE_LOG = os.path.join(ROOT, "tool", "voice_engine.json")
QA_FILE = os.path.join(ROOT, "build", "voice_qa.txt")
FFMPEG = os.environ.get("FFMPEG", r"C:\src\ffmpeg\ffmpeg-8.1.1-essentials_build\bin\ffmpeg.exe")
TAIL_SILENCE_SEC = 0.75  # 與 AudioService._voiceTailSilence 一致（App 用它推算實際念完的時間）


_DIG = "零一二三四五六七八九"


def zh_num(n: int) -> str:
    """0~199 的中文念法（47→四十七、100→一百、105→一百零五、110→一百一十）。"""
    if n < 10:
        return _DIG[n]
    if n < 20:
        return "十" + (_DIG[n % 10] if n % 10 else "")
    if n < 100:
        return _DIG[n // 10] + "十" + (_DIG[n % 10] if n % 10 else "")
    r = n - 100
    if r == 0:
        return "一百"
    if r < 10:
        return "一百零" + _DIG[r]
    return "一百" + _DIG[r // 10] + "十" + (_DIG[r % 10] if r % 10 else "")


def digits_to_zh(t: str) -> str:
    import re
    return re.sub(r"\d+", lambda m: zh_num(int(m.group())) if int(m.group()) < 200 else m.group(), t)


def gemini_text(t: str) -> str:
    """實際餵給 Gemini 的文字（破音字、企企的同音字替換）。"""
    src = GEMINI_PRONOUNCE.get(t, PRONOUNCE.get(t, t))
    for a, b in GEMINI_REPLACE.items():
        src = src.replace(a, b)
    import re
    src = re.sub(r"(\d)\s*-\s*(\d)", r"\1到\2", src)  # 「4-5 歲」念「四到五歲」
    return digits_to_zh(src)  # 批次裡阿拉伯數字會被逐位念（23→二三），一律餵國字


# ---- 錄完自動聽寫比對：模型偶爾會多念、漏念或自己改句子，光看長度抓不到 ----
ASR_MODELS = ["gemini-3.8-flash", "gemini-3.6-flash"]


def transcribe(key: str, wav_bytes: bytes) -> str:
    import base64
    import urllib.request
    body = {"contents": [{"parts": [
        {"text": "請逐字聽寫這段音檔裡實際說出的中文，只輸出聽到的字，不要補充、不要修正。"},
        {"inlineData": {"mimeType": "audio/wav", "data": base64.b64encode(wav_bytes).decode()}}]}],
        "generationConfig": {"temperature": 0}}
    last = None
    for m in ASR_MODELS + ASR_MODELS:
        try:
            req = urllib.request.Request(
                f"https://generativelanguage.googleapis.com/v1beta/models/{m}:generateContent",
                data=json.dumps(body).encode(), headers={"Content-Type": "application/json", "x-goog-api-key": key})
            with urllib.request.urlopen(req, timeout=90) as res:
                r = json.loads(res.read())
            heard = "".join(p.get("text", "") for p in r["candidates"][0]["content"]["parts"]).strip()
            if "音檔" in heard or "音訊" in heard:  # 「您並未提供音檔…」是聽寫失敗，不是念錯
                raise RuntimeError("聽寫模型沒收到音檔")
            return heard
        except Exception as e:  # noqa: BLE001 — 換下一個模型
            last = e
    raise RuntimeError(f"聽寫失敗：{last}")


def sound_key(t: str) -> str:
    """不分聲調的拼音串（聽寫常寫成同音字：加→家、減→件），用來比對念的內容對不對。"""
    from pypinyin import lazy_pinyin
    for a, b in (("+", "加"), ("＋", "加"), ("-", "減"), ("－", "減"), ("×", "乘以"), ("=", "等於")):
        t = t.replace(a, b)  # 聽寫有時會寫成「92+92等於多少」
    t = digits_to_zh(t)
    return " ".join(lazy_pinyin("".join(c for c in t if "\u4e00" <= c <= "\u9fff")))


def heard_ok(expected: str, heard: str) -> bool:
    return sound_key(expected) == sound_key(heard)


def _read_wav(wav_bytes: bytes):
    import io as _io
    import numpy as np
    with wave.open(_io.BytesIO(wav_bytes)) as w:
        return np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float64), w.getframerate()


def _finish(x, rate):
    """音量統一（RMS -20dBFS、峰值不超過 -1dBFS）、頭尾 10ms 淡入淡出、尾巴補固定留白。"""
    import numpy as np
    rms = float(np.sqrt(np.mean(x ** 2))) or 1.0
    gain = min(32767 * 0.1 / rms, 32767 * 0.89 / (float(np.abs(x).max()) or 1.0))
    x = x * gain
    f = min(int(rate * 0.01), len(x) // 2)
    if f:
        ramp = np.linspace(0.0, 1.0, f)
        x[:f] *= ramp
        x[-f:] *= ramp[::-1]
    spoken = len(x) / rate
    x = np.concatenate([x, np.zeros(int(rate * TAIL_SILENCE_SEC))])
    return x.astype(np.int16).tobytes(), rate, spoken


def trim_and_pad(wav_bytes: bytes):
    """切掉頭尾靜音後整理成成品。回傳 (pcm16 bytes, rate, 念話秒數)。"""
    import numpy as np
    x, rate = _read_wav(wav_bytes)
    peak = float(np.abs(x).max()) or 1.0
    loud = np.where(np.abs(x) > peak * 0.02)[0]  # 低於峰值 -34dB 視為靜音
    if len(loud):
        m = int(rate * 0.03)
        x = x[max(0, loud[0] - m): loud[-1] + m]
    return _finish(x, rate)


def split3(wav_bytes: bytes, min_gap: int = 12, min_ratio: float = 1.8):
    """把「A，加B，等於多少？」依兩個逗號停頓切成三段。
    回傳 ([(pcm, rate, 秒數) x3], 說明)；停頓不夠明顯（可能切錯位置）就回傳 (None, 原因)。"""
    import numpy as np
    x, rate = _read_wav(wav_bytes)
    win = int(rate * 0.02)
    peak = float(np.abs(x).max()) or 1.0
    env = np.array([np.abs(x[i:i + win]).max() for i in range(0, len(x) - win, win)])
    loud = env > peak * 0.03
    idx = np.where(loud)[0]
    if not len(idx):
        return None, "整段靜音"
    s, e = int(idx[0]), int(idx[-1])
    gaps = []
    i = s
    while i <= e:
        if not loud[i]:
            j = i
            while not loud[j]:
                j += 1
            gaps.append((j - i, i, j))
            i = j
        else:
            i += 1
    gaps.sort(reverse=True)
    if len(gaps) < 2:
        return None, "找不到兩個停頓"
    g1, g2 = sorted(gaps[:2], key=lambda t: t[1])
    third = gaps[2][0] if len(gaps) > 2 else 0
    info = f"停頓 {g1[0] * 0.02:.2f}/{g2[0] * 0.02:.2f}s，第三長 {third * 0.02:.2f}s"
    # 兩個逗號停頓都要 ≥0.24 秒，且明顯長過句中其他空隙，否則切點可能落在字中間
    if min(g1[0], g2[0]) < min_gap or min(g1[0], g2[0]) < third * min_ratio:
        return None, "停頓不夠明顯（" + info + "）"
    m_head, m_tail = int(rate * 0.02), int(rate * 0.03)
    out = []
    for a, b in ((s, g1[1]), (g1[2], g2[1]), (g2[2], e + 1)):
        out.append(_finish(x[max(0, a * win - m_head): b * win + m_tail].copy(), rate))
    return out, info


def to_mp3(pcm: bytes, rate: int, path: str):
    subprocess.run(
        [FFMPEG, "-y", "-loglevel", "error", "-f", "s16le", "-ar", str(rate), "-ac", "1", "-i", "pipe:0",
         "-ac", "1", "-ar", "24000", "-c:a", "libmp3lame", "-b:a", "48k", path],
        input=pcm, check=True)


def _synth_retry(vs, key, text, style):
    """打 TTS；限流或暫時性錯誤就等一下重試。額度用完（402）等其他錯誤直接往外丟。"""
    _take_budget()
    for attempt in range(6):
        try:
            return vs.synth(key, GEMINI_MODEL, GEMINI_VOICE, text, style)
        except urllib.error.HTTPError as e:
            if e.code in (429, 500, 503) and attempt < 5:
                print(f"  TTS {e.code}，等 {15 * (attempt + 1)} 秒重試：{e.read().decode('utf-8', 'replace')[:120]}", flush=True)
                time.sleep(15 * (attempt + 1))
                continue
            raise RuntimeError(f"TTS {e.code}: {e.read().decode('utf-8', 'replace')[:200]}")
        except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
            if attempt < 5:
                time.sleep(10)
                continue
            raise RuntimeError(f"TTS 連線失敗：{e}")


def _job_line(vs, key, t):
    """一般台詞：錄 → 聽寫比對 → 對不上就重錄（最多 3 次，留最後一次並回報）。"""
    src = gemini_text(t)
    check = bool(sound_key(src))  # 純注音等沒有漢字的台詞無法用聽寫比對
    note = ""
    for attempt in range(3):
        wav = _synth_retry(vs, key, src, GEMINI_STYLE)
        if not check:
            break
        heard = transcribe(key, wav)
        if heard_ok(src, heard):
            note = ""
            break
        note = f"聽寫不符：「{heard}」"
    pcm, rate, spoken = trim_and_pad(wav)
    return [(t, pcm, rate, spoken)], note


MATH_STYLE = (GEMINI_STYLE + " Pause clearly, for about half a second, at every comma."
              # Kevin 2026-12-14 抽聽：逗號前的字被拉長音（減5～1）、字中間有空隙（加～14）、有些整段偏慢
              " Say each number and each operator crisply at an even, steady speed: never stretch or "
              "drag the last syllable before a comma, and never pause inside a number or between "
              "the operator and its number.")

# 算式片段的品質檢查（Kevin 2026-12-14 抽聽後加）：比同類片段明顯長＝拉長音或偏慢；
# 片段中間有明顯無聲空隙＝「加～14」這種斷開。不合格就重錄。
PIECE_MAX_RATIO = 1.10   # 念話秒數不可超過同類（同運算、同字數）中位數的這個倍數
PIECE_MAX_GAP_SEC = 0.12  # 片段中間的無聲空隙上限（塞音本身的閉塞約 0.05～0.08 秒）
_piece_median = {}


def _piece_class(k: str):
    import re
    m = re.match(r"算式:(加|減|乘以)?(\d+)$", k)
    return ((m.group(1) or "", len(zh_num(int(m.group(2))))) if m else None)


def _piece_bad(k: str, seg) -> str:
    """算式片段太長或中間有空隙就回傳原因，合格回傳空字串。"""
    import statistics
    import numpy as np
    c = _piece_class(k)
    if c is None:
        return ""
    if not _piece_median and os.path.exists(ENGINE_LOG):
        groups = {}
        with open(ENGINE_LOG, encoding="utf-8") as f:
            for v in json.load(f).values():
                cc = _piece_class(v.get("text", ""))
                if cc:
                    groups.setdefault(cc, []).append(v["sec"])
        _piece_median.update({cc: statistics.median(v) for cc, v in groups.items() if len(v) >= 5})
    pcm, rate, spoken = seg
    med = _piece_median.get(c)
    if med and spoken > med * PIECE_MAX_RATIO:
        return f"{k[3:]} 太長（{spoken:.2f}s，同類中位數 {med:.2f}s）"
    x = np.frombuffer(pcm, dtype=np.int16).astype(np.float64)
    x = x[:int(rate * spoken)]
    win = int(rate * 0.01)
    env = np.array([np.abs(x[i:i + win]).max() for i in range(0, len(x) - win, win)])
    loud = env > (float(np.abs(x).max()) or 1.0) * 0.03
    idx = np.where(loud)[0]
    gap = run = 0
    for v in loud[idx[0]: idx[-1] + 1] if len(idx) else []:
        run = 0 if v else run + 1
        gap = max(gap, run)
    if gap * 0.01 > PIECE_MAX_GAP_SEC:
        return f"{k[3:]} 中間有空隙（{gap * 0.01:.2f}s）"
    return ""


def _job_math(vs, key, n, op, keep):
    """錄一句「N，{op}N，等於多少？」切三段；keep 是 {段落序號: 台詞鍵}。"""
    z = zh_num(n)
    text = f"{z}，{op}{z}，等於多少？"
    why = ""
    for attempt in range(6):
        wav = _synth_retry(vs, key, text, MATH_STYLE)
        heard = transcribe(key, wav)
        if not heard_ok(text, heard):
            why = f"聽寫不符：「{heard}」"
            continue
        segs, info = split3(wav)
        if segs is None:
            why = info
            continue
        # 每段長度要跟字數相稱（切錯位置時某一段會特別長或特別短）
        counts = (len(z), len(op) + len(z), 4)
        if any(not (0.12 <= seg[2] / c <= 0.7) for seg, c in zip(segs, counts)):
            why = "段落長度異常 " + "/".join(f"{seg[2]:.2f}" for seg in segs)
            continue
        why = "；".join(filter(None, (_piece_bad(k, segs[i]) for i, k in keep.items())))
        if why:
            continue
        return [(k, *segs[i]) for i, k in keep.items()], ""
    return [], f"{text} 錄 6 次都不合格（{why}）"


# ---- 批次錄：一個請求念多句，再依句間停頓切開（每天只有 100 次請求，Kevin 2026-12-11 試聽後選批次）----
BATCH_STYLE = (" The text is a list of separate, unrelated lines, one per line. "
               "Say each line as its own standalone utterance with fresh, full energy, as if it were "
               "the only thing you are saying, and stay silent for {gap} between lines. "
               "Do not let the energy or pitch drop on later lines. Say every line exactly once, in order.")
LINE_BATCH_STYLE = GEMINI_STYLE + BATCH_STYLE.format(gap="a full second")
MATH_BATCH_STYLE = MATH_STYLE + BATCH_STYLE.format(gap="two full seconds")
LINE_BATCH_SIZES = (8, 4)  # 先 8 句一批；沒過的改 4 句一批；再沒過才一句一個請求
MATH_BATCH_SIZES = (5,)
MIN_LINE_GAP_SEC = 0.5     # 句間停頓至少要這麼長，才敢當成切點


class BudgetDone(Exception):
    """本次執行允許的 TTS 請求數用完了。"""


_budget = {"left": None, "used": 0}
_budget_lock = threading.Lock()


def _take_budget():
    with _budget_lock:
        if _budget["left"] is not None:
            if _budget["left"] <= 0:
                raise BudgetDone()
            _budget["left"] -= 1
        _budget["used"] += 1


def split_n(wav_bytes: bytes, n: int):
    """依最長的 n-1 個停頓切成 n 段。回傳 ([未整理的取樣陣列 x n], rate, 說明)；切不開回傳 (None, rate, 原因)。"""
    import numpy as np
    x, rate = _read_wav(wav_bytes)
    win = int(rate * 0.02)
    peak = float(np.abs(x).max()) or 1.0
    env = np.array([np.abs(x[i:i + win]).max() for i in range(0, len(x) - win, win)])
    loud = env > peak * 0.03
    idx = np.where(loud)[0]
    if not len(idx):
        return None, rate, "整段靜音"
    s, e = int(idx[0]), int(idx[-1])
    if n == 1:
        return [x[max(0, s * win - win): (e + 1) * win + win].copy()], rate, ""
    gaps, i = [], s
    while i <= e:
        if not loud[i]:
            j = i
            while not loud[j]:
                j += 1
            gaps.append((j - i, i, j))
            i = j
        else:
            i += 1
    gaps.sort(reverse=True)
    if len(gaps) < n - 1:
        return None, rate, f"只找到 {len(gaps)} 個停頓，需要 {n - 1} 個"
    cuts = sorted(gaps[:n - 1], key=lambda t: t[1])
    shortest = min(g[0] for g in cuts) * 0.02
    nxt = gaps[n - 1][0] * 0.02 if len(gaps) > n - 1 else 0.0
    info = f"句間停頓最短 {shortest:.2f}s，句內最長空隙 {nxt:.2f}s"
    if shortest < MIN_LINE_GAP_SEC or shortest < nxt * 1.5:
        return None, rate, "句間停頓不夠明顯（" + info + "）"
    bounds = [s] + [v for g in cuts for v in (g[1], g[2])] + [e + 1]
    m_head, m_tail = int(rate * 0.02), int(rate * 0.03)
    return [x[max(0, bounds[2 * k] * win - m_head): bounds[2 * k + 1] * win + m_tail].copy()
            for k in range(n)], rate, info


def _raw_wav(vs, x, rate) -> bytes:
    import numpy as np
    return vs.to_wav(x.astype(np.int16).tobytes(), rate)


REJECT_DIR = os.path.join(ROOT, "build", "voice_rejects")


def _keep_reject(vs, t, heard, x, rate):
    """聽寫沒過的片段留一份：聽寫對短句常聽錯，讓人耳判斷是真的念錯還是誤判。"""
    import re
    os.makedirs(REJECT_DIR, exist_ok=True)
    name = re.sub(r'[\\/:*?"<>|\s]', "", f"{t}_聽成_{heard}")[:40]
    with open(os.path.join(REJECT_DIR, name + ".wav"), "wb") as f:
        f.write(_raw_wav(vs, x, rate))


def _job_line_batch(vs, key, lines):
    """多句一次錄。回傳 (錄成的片段, 沒過要重來的台詞, 說明)。"""
    srcs = [gemini_text(t) for t in lines]
    wav = _synth_retry(vs, key, "\n".join(srcs), LINE_BATCH_STYLE)
    raws, rate, info = split_n(wav, len(lines))
    if raws is None:
        return [], list(lines), info
    pieces, redo, bad = [], [], []
    for t, src, x in zip(lines, srcs, raws):
        if sound_key(src):  # 純注音等沒有漢字的台詞無法用聽寫比對
            heard = transcribe(key, _raw_wav(vs, x, rate))
            if not heard_ok(src, heard):
                redo.append(t)
                bad.append(f"{t}→「{heard}」")
                _keep_reject(vs, t, heard, x, rate)
                continue
        pieces.append((t, *_finish(x, rate)))
    return pieces, redo, ("聽寫不符 " + "、".join(bad)) if bad else ""


def _math_pieces(vs, key, wav, n, op, keep):
    """檢查一句「N，{op}N，等於多少？」並切三段。回傳 (片段, 不合格原因)。"""
    z = zh_num(n)
    text = f"{z}，{op}{z}，等於多少？"
    heard = transcribe(key, wav)
    if not heard_ok(text, heard):
        return [], f"聽寫不符：「{heard}」"
    segs, info = split3(wav)
    if segs is None:
        return [], info
    # 每段長度要跟字數相稱（切錯位置時某一段會特別長或特別短）
    counts = (len(z), len(op) + len(z), 4)
    if any(not (0.12 <= seg[2] / c <= 0.7) for seg, c in zip(segs, counts)):
        return [], "段落長度異常 " + "/".join(f"{seg[2]:.2f}" for seg in segs)
    why = "；".join(filter(None, (_piece_bad(k, segs[i]) for i, k in keep.items())))
    if why:
        return [], why
    return [(k, *segs[i]) for i, k in keep.items()], ""


def _job_math_batch(vs, key, items):
    """多句算式一次錄；items 是 [(n, op, keep)]。回傳 (片段, 沒過的 items, 說明)。"""
    text = "\n".join(f"{zh_num(n)}，{op}{zh_num(n)}，等於多少？" for n, op, _ in items)
    wav = _synth_retry(vs, key, text, MATH_BATCH_STYLE)
    raws, rate, info = split_n(wav, len(items))
    if raws is None:
        return [], list(items), info
    pieces, redo, bad = [], [], []
    for item, x in zip(items, raws):
        got, why = _math_pieces(vs, key, _raw_wav(vs, x, rate), *item)
        if got:
            pieces += got
        else:
            redo.append(item)
            bad.append(f"{item[0]}{item[1]}（{why}）")
    return pieces, redo, "；".join(bad)


def _job_line_single(vs, key, t):
    pieces, note = _job_line(vs, key, t)
    if note:  # 三次都聽寫不符：模型會把短句念成別的話（找出星→「找出形狀吧」），不採用，留舊音檔
        _keep_reject(vs, t, note, *_pcm_array(pieces[0]))
        return [], [t], note
    return pieces, [], note


def _pcm_array(piece):
    import numpy as np
    _, pcm, rate, _ = piece
    return np.frombuffer(pcm, dtype=np.int16).astype(np.float64), rate


def _job_math_single(vs, key, item):
    pieces, note = _job_math(vs, key, *item)
    return pieces, ([] if pieces else [item]), note


def main_gemini(limit: int, batch: bool, dry: bool):
    from concurrent.futures import ThreadPoolExecutor, as_completed
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import voice_sample as vs  # 共用 Interactions API 呼叫
    os.makedirs(OUT, exist_ok=True)
    os.makedirs(os.path.dirname(QA_FILE), exist_ok=True)
    done = {}
    if os.path.exists(ENGINE_LOG):
        with open(ENGINE_LOG, encoding="utf-8") as f:
            done = json.load(f)
    tag = f"{GEMINI_MODEL}/{GEMINI_VOICE}"

    def need(t):
        return done.get(h(t), {}).get("engine") != tag

    lines = [t for t in dict.fromkeys(LINES) if need(t)]
    maths = []  # (n, op, keep)
    for n in range(1, MATH_MAX + 1):
        keep = {0: f"算式:{n}", 1: f"算式:加{n}"}
        if n == 10:
            keep[2] = MATH_EQ
        keep = {i: k for i, k in keep.items() if need(k)}
        if keep:
            maths.append((n, "加", keep))
        if need(f"算式:減{n}"):
            maths.append((n, "減", {1: f"算式:減{n}"}))
    for n in range(1, 11):
        if need(f"算式:乘以{n}"):
            maths.append((n, "乘以", {1: f"算式:乘以{n}"}))

    def chunks(seq, size):
        return [seq[i:i + size] for i in range(0, len(seq), size)]

    line_sizes = LINE_BATCH_SIZES if batch else ()
    math_sizes = MATH_BATCH_SIZES if batch else ()
    first = (len(chunks(lines, line_sizes[0])) if line_sizes else len(lines)) + \
            (len(chunks(maths, math_sizes[0])) if math_sizes else len(maths))
    print(f"待錄：一般台詞 {len(lines)} 句、算式 {len(maths)} 句（全部共 {len(set(LINES))} 句＋{len(MATH_PIECES)} 段，已錄的跳過）")
    print(f"第一輪要 {first} 次 TTS 請求（沒過的重錄另計）；本次上限 {limit or '不限'} 次")
    if dry:
        return
    key = vs.api_key()
    _budget["left"] = limit or None

    notes, failed, stats = [], [], {"ok": 0, "stop": False}
    workers = int(os.environ.get("VOICE_WORKERS", "4"))

    def run(jobs, final):
        """jobs: [(說明, 函式, 參數)]；回傳沒過、要進下一輪的項目。final=True 時沒過的記進 failed。"""
        redo_all = []
        if stats["stop"] or not jobs:
            return redo_all
        with ThreadPoolExecutor(max_workers=workers) as ex:
            futs = {ex.submit(fn, vs, key, arg): label for label, fn, arg in jobs}
            for fut in as_completed(futs):
                label = futs[fut]
                try:
                    pieces, redo, note = fut.result()
                except BudgetDone:
                    stats["stop"] = True
                    continue
                except Exception as e:  # noqa: BLE001 — 單筆失敗不要拖垮整批
                    failed.append(f"{label}\t{e}")
                    print(f"失敗 {label}: {e}", flush=True)
                    if "402" in str(e) or "429" in str(e):  # 額度用完：後面全部都會失敗，直接收工
                        stats["stop"] = True
                        _budget["left"] = 0
                    continue
                for t, pcm, rate, spoken in pieces:
                    to_mp3(pcm, rate, os.path.join(OUT, h(t) + ".mp3"))
                    done[h(t)] = {"engine": tag, "text": t, "sec": round(spoken, 2)}
                    stats["ok"] += 1
                redo_all += redo
                if note:
                    (failed if final and redo else notes).append(f"{label}\t{note}")
                _save_log(done)  # 每筆都存：中斷時已錄好的不用重錄
                print(f"  {time.strftime('%H:%M:%S')} 已用 {_budget['used']} 次｜{label}：錄成 {len(pieces)}、重來 {len(redo)}"
                      + (f"  ⚠ {note}" if note else ""), flush=True)
        return redo_all

    def label_of(group):
        return f"{group[0]}…等{len(group)}句" if len(group) > 1 else str(group[0])

    pend = sorted(lines, key=len)  # 長度相近的排一起，句間停頓比較好認
    for size in line_sizes:
        pend = run([(label_of(g), _job_line_batch, g) for g in chunks(pend, size)], False)
    run([(t, _job_line_single, t) for t in pend], True)

    pend = maths
    for size in math_sizes:
        pend = run([(f"算式 {g[0][0]}{g[0][1]}…等{len(g)}句", _job_math_batch, g) for g in chunks(pend, size)], False)
    run([(f"{it[0]}{it[1]}", _job_math_single, it) for it in pend], True)

    _save_log(done)
    with open(QA_FILE, "w", encoding="utf-8") as f:
        f.write("# 沒錄成功（App 會退回舊音檔／舊念法）\n" + "\n".join(failed) + "\n")
        f.write("# 過程中對不上而重錄過的（最後版本已通過聽寫，仍建議抽聽）\n" + "\n".join(notes) + "\n")
    write_manifest([h(t) for t in list(LINES) + MATH_PIECES])
    left = sum(1 for t in dict.fromkeys(list(LINES) + MATH_PIECES) if need(t))
    print(f"本次用了 {_budget['used']} 次 TTS 請求，錄成 {stats['ok']} 段；還剩 {left} 段沒錄"
          + ("（請求上限或額度用完，下次接著錄）" if stats["stop"] else "") + f"。清單：{QA_FILE}")


def _save_log(done):
    with open(ENGINE_LOG, "w", encoding="utf-8") as f:
        json.dump(done, f, ensure_ascii=False, indent=0, sort_keys=True)


def write_manifest(hashes):
    # 只列出音檔真的存在的台詞，沒錄到的在 App 端會退回舊念法／靜音而不是播不存在的檔。
    have = sorted({hh for hh in hashes if os.path.exists(os.path.join(OUT, hh + ".mp3"))})
    with open(MANIFEST, "w", encoding="utf-8") as f:
        f.write("// GENERATED by tool/gen_voice.py — 請勿手動編輯。\n")
        f.write("// 已烤成音檔的台詞 md5(前16) 集合；AudioService 用它決定播音檔或退回 TTS。\n")
        f.write("const Set<String> voiceManifest = <String>{\n")
        for hh in have:
            f.write(f"  '{hh}',\n")
        f.write("};\n")


async def main():
    os.makedirs(OUT, exist_ok=True)
    hashes = []
    baked = 0
    for t in LINES:
        hh = h(t)
        hashes.append(hh)
        path = os.path.join(OUT, hh + ".mp3")
        if not os.path.exists(path):
            src = PRONOUNCE.get(t, t)  # 破音字改餵同音字，雜湊仍用顯示字
            await edge_tts.Communicate(src, VOICE, rate=RATE, pitch=PITCH).save(path)
            baked += 1
            print("baked", hh, t, "" if src == t else f"(as {src})")
    # 刪掉測試檔
    test = os.path.join(OUT, "_test.mp3")
    if os.path.exists(test):
        os.remove(test)
    write_manifest(hashes + [h(t) for t in MATH_PIECES])  # 算式片段只有 Gemini 模式會錄，有檔才列入
    print(f"完成：共 {len(set(hashes))} 句，新烤 {baked} 句。")


if __name__ == "__main__":
    if "--engine" in sys.argv and sys.argv[sys.argv.index("--engine") + 1] == "gemini":
        lim = int(sys.argv[sys.argv.index("--limit") + 1]) if "--limit" in sys.argv else 0
        main_gemini(lim, "--batch" in sys.argv, "--dry" in sys.argv)
    else:
        asyncio.run(main())
