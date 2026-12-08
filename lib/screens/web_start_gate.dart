import 'package:flutter/material.dart';

import '../core/audio_service.dart';
import '../core/responsive.dart';
import '../core/web_warmup.dart';
import '../core/widgets/cloud_title.dart';
import '../core/widgets/fit_box.dart';
import 'home_age_select.dart';
import '../core/widgets/tap_area.dart';

/// 網頁版的開始畫面（只有網頁版會用到）。
///
/// 瀏覽器規定「使用者點過畫面之前不能出聲」，所以直接進首頁時歡迎語音會被擋掉。
/// 先顯示這一頁，點「開始玩」取得第一次點擊後才換成首頁——首頁的歡迎語音、
/// 背景音樂就都能正常播放。
class WebStartGate extends StatefulWidget {
  const WebStartGate({super.key});

  @override
  State<WebStartGate> createState() => _WebStartGateState();
}

class _WebStartGateState extends State<WebStartGate> {
  bool _started = false;

  @override
  void initState() {
    super.initState();
    // 還沒按「開始玩」就先在背景預載圖片：按下去時首頁與地圖的圖多半已經到了。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) startWebWarmup(context);
    });
  }

  void _start() {
    if (_started) return;
    AudioService.instance.onFirstUserGesture();
    setState(() => _started = true);
  }

  @override
  Widget build(BuildContext context) {
    if (_started) return const HomeAgeSelectScreen();
    return Scaffold(
      // 整個畫面點哪裡都算開始（小朋友不一定點得準按鈕）。
      body: TapArea(
        behavior: HitTestBehavior.opaque,
        onTap: _start,
        child: SafeArea(
          child: Center(
            child: FitBox(
              child: Padding(
                padding: EdgeInsets.all(context.s(24)),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    CloudTitle(fontSize: context.s(56)),
                    SizedBox(height: context.s(40)),
                    ElevatedButton.icon(
                      key: const ValueKey<String>('web-start'),
                      onPressed: _start,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFFFB300),
                        foregroundColor: Colors.white,
                        padding: EdgeInsets.symmetric(
                          horizontal: context.s(56),
                          vertical: context.s(22),
                        ),
                        shape: const StadiumBorder(),
                      ),
                      icon: Icon(Icons.play_arrow_rounded, size: context.s(44)),
                      label: Text(
                        '開始玩',
                        style: TextStyle(
                          fontSize: context.s(34),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
