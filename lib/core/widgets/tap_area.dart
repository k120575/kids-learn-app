import 'package:flutter/widgets.dart';

/// 可點擊區域：等同 [GestureDetector]，另外在滑鼠移上去時把游標變成「手」。
///
/// 網頁版用滑鼠操作，沒有手形游標就看不出哪裡能點。全 App 自己畫的可點元件
/// （年齡卡、站點、關卡卡、作答選項…）一律用這個，不要直接用 GestureDetector。
/// Material 的按鈕與 InkWell 本來就會變手形，不需要包。
/// [onTap] 為 null（例如選項已被排除、題目念完前鎖住）時維持一般游標。
/// 觸控裝置沒有游標，行為與 GestureDetector 完全相同。
class TapArea extends StatelessWidget {
  const TapArea({
    super.key,
    this.onTap,
    this.onTapDown,
    this.onTapUp,
    this.onTapCancel,
    this.behavior,
    this.child,
  });

  final GestureTapCallback? onTap;
  final GestureTapDownCallback? onTapDown;
  final GestureTapUpCallback? onTapUp;
  final GestureTapCancelCallback? onTapCancel;
  final HitTestBehavior? behavior;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: onTap != null ? SystemMouseCursors.click : MouseCursor.defer,
      child: GestureDetector(
        onTap: onTap,
        onTapDown: onTapDown,
        onTapUp: onTapUp,
        onTapCancel: onTapCancel,
        behavior: behavior,
        child: child,
      ),
    );
  }
}
