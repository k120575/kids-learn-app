import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'content/access_policy.dart';
import 'content/support_info.dart';
import 'core/backend/backend_client.dart';
import 'core/backend/backend_cloud_gateway.dart';
import 'core/backend/backend_purchase_gateway.dart';
import 'core/backend/hybrid_purchase_gateway.dart';
import 'core/backend/web_nav.dart';
import 'core/drive_cloud_gateway.dart';
import 'core/entitlement_service.dart';
import 'core/nav.dart';
import 'core/play_billing_gateway.dart';
import 'core/sync_service.dart';
import 'screens/account_login_dialog.dart';

/// 把付費與同步的「閘道」依平台接上（在各 Service 的 init() 之前呼叫）。
///
/// | 平台 | 付費 | 進度同步 |
/// |---|---|---|
/// | 網頁 | 自家後端＋綠界 | 自家後端 |
/// | Android，有設 BACKEND_URL | Play Billing＋與後端帳號權益互通 | 自家後端（自動搬 Drive 舊資料） |
/// | Android，沒設 BACKEND_URL | Play Billing（原樣） | Google Drive（原樣） |
void setupGateways() {
  final bool backend = BackendClient.instance.configured;
  if (kPaywallEnabled) {
    if (kIsWeb) {
      EntitlementService.useGateway(
        BackendPurchaseGateway(
          interactiveLogin: ensureAccountLogin,
          submitForm: webSubmitForm,
        ),
      );
    } else {
      final PlayBillingGateway play = PlayBillingGateway();
      EntitlementService.useGateway(
        backend ? HybridPurchaseGateway(play: play, tokens: play) : play,
      );
    }
  }
  if (kSyncFeatureEnabled) {
    if (backend) {
      SyncService.useGateway(
        BackendCloudGateway(
          interactiveLogin: ensureAccountLogin,
          legacy: kIsWeb ? null : DriveCloudGateway(),
        ),
      );
    } else if (!kIsWeb) {
      SyncService.useGateway(DriveCloudGateway());
    }
  }
}

/// 確保家長已登入帳號：已登入直接回 true；否則跳登入對話框。
/// 登入成功後順手開啟進度同步並還原購買（帳號＝進度＋購買都跟著走）。
Future<bool> ensureAccountLogin() async {
  final BackendClient client = BackendClient.instance;
  if (!client.configured) return false;
  try {
    if ((await client.me()).signedIn) return true;
  } catch (_) {
    return false; // 連不上後端
  }
  final BuildContext? context = rootNavigatorKey.currentContext;
  if (context == null || !context.mounted) return false;
  final bool ok = await showAccountLoginDialog(
    context,
    client: client,
    onGoogle: _googleLogin,
  );
  if (ok) unawaited(_afterLogin());
  return ok;
}

Future<bool> _googleLogin() async {
  if (kIsWeb) {
    // 整頁導去 Google；登入完後端會導回 `/?login=1`，由 [handleWebReturn] 接手。
    webRedirect('/api/auth/google');
    return Completer<bool>().future;
  }
  final String? idToken = await DriveCloudGateway.obtainGoogleIdToken();
  if (idToken == null) return false;
  await BackendClient.instance.loginWithGoogleIdToken(idToken);
  return true;
}

/// 登入後：開啟同步（合併雲端與本機進度）＋向後端對帳是否已購買。
Future<void> _afterLogin() async {
  if (kSyncFeatureEnabled && !SyncService.instance.enabled) {
    await SyncService.instance.enable();
  }
  if (kPaywallEnabled) await EntitlementService.instance.restore();
}

/// 網頁版：處理「從 Google 登入頁／綠界付款頁回來」時網址上的一次性參數。
/// 在 runApp 之後呼叫（要能顯示提示訊息）。其他平台為 no-op。
void handleWebReturn() {
  if (!kIsWeb) return;
  final Map<String, String> q = Uri.base.queryParameters;
  final String? paid = q['paid'];
  final bool loggedIn = q['login'] == '1';
  final String? authErr = q['autherr'];
  if (paid == null && !loggedIn && authErr == null) return;
  webCleanUrl();

  if (loggedIn) unawaited(_afterLogin());
  final String? message = switch (paid) {
    '1' => '付款完成，完整版已解鎖，謝謝你！🎉',
    '0' => '付款沒有完成，沒有扣款。需要時可以再試一次。',
    'err' => '付款結果確認失敗。若已扣款，重新整理後仍未解鎖請來信 $kContactEmail',
    _ => authErr != null ? 'Google 登入沒有完成，請再試一次' : null,
  };
  if (message == null) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final BuildContext? context = rootNavigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..clearSnackBars()
      ..showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 6)),
      );
  });
}
