import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import 'core/audio_service.dart';
import 'core/nav.dart';
import 'core/theme.dart';
import 'screens/home_age_select.dart';
import 'screens/web_start_gate.dart';

class KidsLearnApp extends StatelessWidget {
  const KidsLearnApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '寶貝學習樂園',
      debugShowCheckedModeBanner: false,
      navigatorKey: rootNavigatorKey,
      theme: buildTheme(),
      // 系統字型放大最多吃到 1.3x：UI 已用 context.s 依螢幕縮放，
      // 更大的字型倍率會把固定尺寸卡片內的文字撐爆（溢繪/破版）。
      builder: (BuildContext context, Widget? child) =>
          // 網頁版：第一次點擊才解得開瀏覽器的自動播放限制（其他平台此呼叫為 no-op）。
          Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) => AudioService.instance.onFirstUserGesture(),
            child: MediaQuery.withClampedTextScaling(
              minScaleFactor: 1.0,
              maxScaleFactor: 1.3,
              child: child!,
            ),
          ),
      // 網頁版先過「開始玩」畫面取得第一次點擊，首頁的歡迎語音才播得出來。
      home: kIsWeb ? const WebStartGate() : const HomeAgeSelectScreen(),
    );
  }
}
