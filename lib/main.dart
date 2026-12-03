import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'backend_setup.dart';
import 'core/audio_service.dart';
import 'core/entitlement_service.dart';
import 'core/progress_store.dart';
import 'core/screen_time.dart';
import 'core/sync_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 平板橫向鎖定 + 沉浸式全螢幕（幼兒不易誤觸系統列）。
  // 網頁版由瀏覽器管畫面方向與系統列，這兩個呼叫無意義，跳過。
  if (!kIsWeb) {
    await SystemChrome.setPreferredOrientations(<DeviceOrientation>[
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  await ProgressStore.instance.init();
  await ProgressStore.instance.dailyCheckIn(); // 連續天數 + 每日獎勵星星
  // 依平台接上付費與同步的閘道（網頁：自家後端＋綠界；Android：Play Billing／Drive，
  // 有設 BACKEND_URL 時再與後端帳號互通）。細節見 backend_setup.dart。
  setupGateways();
  await EntitlementService.instance.init(); // 讀快取 + 對帳（失敗不阻擋）
  await SyncService.instance.init(); // 載入設定 + device_id
  if (kSyncFeatureEnabled && SyncService.instance.enabled) {
    // 背景拉取，不阻擋進首頁（失敗靜默降級為純本機）。
    unawaited(SyncService.instance.syncNow());
  }
  await AudioService.instance.init();
  ScreenTimeManager.instance.start();

  runApp(const KidsLearnApp());
  handleWebReturn(); // 網頁版：處理從 Google 登入／綠界付款回來的提示
}
