import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kids_learn_app/content/support_info.dart';
import 'package:kids_learn_app/core/backend/backend_client.dart';
import 'package:kids_learn_app/core/backend/backend_cloud_gateway.dart';
import 'package:kids_learn_app/core/backend/backend_purchase_gateway.dart';
import 'package:kids_learn_app/core/entitlement_service.dart';
import 'package:kids_learn_app/core/sync_service.dart';
import 'package:kids_learn_app/screens/paywall_screen.dart';
import 'package:kids_learn_app/screens/settings_screen.dart';

/// 頁面背景有循環動畫，pumpAndSettle 等不到靜止；推進固定時間即可。
Future<void> settle(WidgetTester tester) async {
  for (int i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets('設定頁：可退款 → 確認 → 立刻上鎖並顯示處理中', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    bool requested = false;
    final List<String> posts = <String>[];
    http.Response json(Object o) => http.Response.bytes(
      utf8.encode(jsonEncode(o)),
      200,
      headers: <String, String>{'content-type': 'application/json'},
    );
    final BackendClient client = BackendClient(
      baseUrl: '',
      isWeb: true,
      httpClient: MockClient((http.Request r) async {
        if (r.method == 'POST') posts.add(r.url.path);
        if (r.url.path == '/api/refund/request') requested = true;
        if (r.url.path == '/api/me') {
          return json(<String, Object?>{
            'user': <String, Object?>{'email': 'mom@b.co'},
            'entitled': !requested,
            'refund': requested
                ? <String, Object?>{'state': 'requested', 'amount': 350}
                : <String, Object?>{
                    'state': 'available',
                    'amount': 350,
                    'until': '2026-12-24',
                  },
          });
        }
        return json(<String, Object?>{'snapshot': null});
      }),
    );
    final BackendClient old = BackendClient.instance;
    BackendClient.instance = client;
    addTearDown(() => BackendClient.instance = old);
    EntitlementService.useGateway(
      BackendPurchaseGateway(
        client: client,
        interactiveLogin: () async => true,
        submitForm: (_, _) {},
      ),
    );
    SyncService.useGateway(
      BackendCloudGateway(client: client, interactiveLogin: () async => true),
    );
    await tester.runAsync(() async {
      await EntitlementService.instance.restore();
      await SyncService.instance.enable();
    });
    expect(EntitlementService.instance.isFullUnlocked, isTrue);

    await tester.pumpWidget(const MaterialApp(home: SettingsScreen()));
    await settle(tester);
    expect(find.textContaining('2026-12-24'), findsOneWidget);

    await tester.tap(find.text('申請退款'));
    await settle(tester);
    expect(posts, isNot(contains('/api/refund/request')));
    await tester.tap(find.text('確定退款'));
    await settle(tester);

    expect(posts, contains('/api/refund/request'));
    expect(EntitlementService.instance.isFullUnlocked, isFalse);
    expect(find.text('退款處理中'), findsOneWidget);
    expect(find.text('申請退款'), findsNothing);
  });

  for (final Size size in const <Size>[Size(640, 320), Size(1280, 800)]) {
    testWidgets('付費頁：網頁版顯示退款與聯絡資訊，不破版 $size', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        const MaterialApp(home: PaywallScreen(showWebTerms: true)),
      );
      await settle(tester);
      expect(find.textContaining(kContactEmail), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('付費頁：App 版不顯示綠界與退款說明', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: PaywallScreen(showWebTerms: false)),
    );
    await settle(tester);
    expect(find.textContaining(kContactEmail), findsNothing);
  });
}
