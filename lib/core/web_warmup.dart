import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

bool _started = false;

/// 網頁版專用：開始畫面一出現，就在背景把後面畫面會用到的圖片先抓回來
///（使用者還在看「開始玩」的這段時間不要浪費）。
///
/// App 的圖片就在安裝檔裡，瞬間可用；網頁版每張圖第一次用到才向伺服器要，
/// 所以換頁時背景、站點圖、題目圖會一張一張冒出來。這裡分兩段預先處理：
/// 1. 介面圖（地圖背景、站點、圖示、吉祥物，約 65 張）：直接解碼放進圖片快取，
///    換頁時立刻畫得出來。
/// 2. 題目插畫（約 260 張）：只先下載進瀏覽器快取、不解碼——全部解碼會超過
///    Flutter 圖片快取上限，白做工。之後用到時從本機快取讀，不必再等網路。
///
/// 分批（一次 6 張）進行，不跟使用者正在看的畫面搶頻寬。其他平台直接略過。
void startWebWarmup(BuildContext context) {
  if (!kIsWeb || _started) return;
  _started = true;
  unawaited(_run(context));
}

Future<void> _run(BuildContext context) async {
  try {
    final AssetManifest manifest = await AssetManifest.loadFromAssetBundle(
      rootBundle,
    );
    final List<String> images = manifest
        .listAssets()
        .where((String a) => a.startsWith('assets/images/'))
        .toList();
    bool isItem(String a) => a.startsWith('assets/images/items/');

    // 介面圖的順序：整頁背景與吉祥物最先（缺了最顯眼），關卡圖示排後面。
    bool isIcon(String a) => a.startsWith('assets/images/icons/');
    final List<String> ui = <String>[
      ...images.where((String a) => !isItem(a) && !isIcon(a)),
      ...images.where(isIcon),
    ];
    for (final List<String> batch in _chunks(ui)) {
      if (!context.mounted) return;
      await Future.wait(
        batch.map(
          (String a) => precacheImage(
            AssetImage(a),
            context,
            onError: (Object _, StackTrace? _) {},
          ),
        ),
      );
    }
    for (final List<String> batch in _chunks(images.where(isItem).toList())) {
      await Future.wait(
        batch.map(
          (String a) => rootBundle
              .load(a)
              .then<void>((ByteData _) {}, onError: (Object _) {}),
        ),
      );
    }
  } catch (_) {
    // 預載只是加速，失敗就照原本「用到才載」的方式走。
  }
}

Iterable<List<String>> _chunks(List<String> all, [int size = 6]) sync* {
  for (int i = 0; i < all.length; i += size) {
    yield all.sublist(i, i + size > all.length ? all.length : i + size);
  }
}
