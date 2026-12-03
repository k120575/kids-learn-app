import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'content/access_policy.dart';
import 'core/audio_service.dart';
import 'core/entitlement_service.dart';
import 'core/play_billing_gateway.dart';
import 'core/progress_store.dart';
import 'core/drive_cloud_gateway.dart';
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
  // 付費解鎖：旗標開時接上真實 Play Billing 閘道（否則維持骨架，不碰金流）。
  // 網頁版沒有 Play Billing（in_app_purchase 不支援 Web）：先維持骨架閘道，
  // 之後換成自家後端＋綠界的閘道。
  if (kPaywallEnabled && !kIsWeb) {
    EntitlementService.useGateway(PlayBillingGateway());
  }
  await EntitlementService.instance.init();
  // 跨裝置同步：旗標開時接上真實 Drive 閘道（否則維持骨架，不連網）。
  // 網頁版不走 Drive（之後改存自家後端），先維持骨架閘道。
  if (kSyncFeatureEnabled && !kIsWeb) {
    SyncService.useGateway(DriveCloudGateway());
  }
  await SyncService.instance.init();
  if (kSyncFeatureEnabled && SyncService.instance.enabled) {
    // 背景拉取，不阻擋進首頁（失敗靜默降級為純本機）。
    unawaited(SyncService.instance.syncNow());
  }
  await AudioService.instance.init();
  ScreenTimeManager.instance.start();

  runApp(const KidsLearnApp());
}
