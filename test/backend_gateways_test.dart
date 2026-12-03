import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kids_learn_app/core/backend/backend_client.dart';
import 'package:kids_learn_app/core/backend/backend_cloud_gateway.dart';
import 'package:kids_learn_app/core/backend/backend_purchase_gateway.dart';
import 'package:kids_learn_app/core/backend/hybrid_purchase_gateway.dart';
import 'package:kids_learn_app/core/entitlement_service.dart';
import 'package:kids_learn_app/core/sync_models.dart';
import 'package:kids_learn_app/core/sync_service.dart';

/// 假後端：依「方法 路徑」回應，並記下每個請求。
class FakeBackend {
  final List<http.Request> requests = <http.Request>[];
  final Map<String, http.Response Function(http.Request)> routes =
      <String, http.Response Function(http.Request)>{};
  bool down = false;

  http.Client get client => MockClient((http.Request req) async {
    requests.add(req);
    if (down) throw http.ClientException('offline');
    final http.Response Function(http.Request)? h =
        routes['${req.method} ${req.url.path}'];
    return h == null ? http.Response('not found', 404) : h(req);
  });

  static http.Response json(Object body, [int status = 200]) => http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
  );

  void me({String? email, bool entitled = false}) {
    routes['GET /api/me'] = (_) => json(<String, Object?>{
      'user': email == null ? null : <String, Object?>{'email': email},
      'entitled': entitled,
    });
  }

  http.Request last(String path) =>
      requests.lastWhere((http.Request r) => r.url.path == path);
}

/// Android 模式的 client（有 token 儲存）。
BackendClient appClient(FakeBackend b, {String? token}) {
  String? stored = token;
  return BackendClient(
    httpClient: b.client,
    baseUrl: 'https://api.test/',
    isWeb: false,
    loadToken: () async => stored,
    saveToken: (String? t) async => stored = t,
  );
}

/// 網頁模式的 client（同源、靠 cookie，沒有 token）。
BackendClient webClient(FakeBackend b) => BackendClient(
  httpClient: b.client,
  baseUrl: 'https://kids.test',
  isWeb: true,
  loadToken: () async => null,
  saveToken: (_) async {},
);

class FakePlay implements PurchaseGateway, PlayTokenSource {
  Set<String> owned = <String>{};
  bool fail = false;
  PurchaseResult buyResult = PurchaseResult.purchased;
  String? token = 'play-token-1';

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<Set<String>> queryOwned(Set<String> skus) async {
    if (fail) throw StateError('billing unavailable');
    return owned.intersection(skus);
  }

  @override
  Future<PurchaseResult> buy(String sku) async => buyResult;

  @override
  String? purchaseTokenFor(String sku) => token;
}

class FakeLegacy extends StubCloudGateway {
  FakeLegacy(this.snapshot);
  final ProgressSnapshot? snapshot;
  int downloads = 0;

  @override
  Future<ProgressSnapshot?> download() async {
    downloads++;
    return snapshot;
  }
}

ProgressSnapshot snap(String deviceId) => ProgressSnapshot(
  schema: kSnapshotSchema,
  deviceId: deviceId,
  updatedAt: 1000,
  profiles: const <ProfileMeta>[],
  data: const <String, ProfileData>{},
);

const Set<String> kSkus = <String>{kFullUnlockSku};

void main() {
  group('BackendClient', () {
    test('沒設 BACKEND_URL 的 Android＝未設定，不發任何請求', () async {
      final FakeBackend b = FakeBackend();
      final BackendClient c = BackendClient(
        httpClient: b.client,
        baseUrl: '',
        isWeb: false,
        loadToken: () async => null,
        saveToken: (_) async {},
      );
      expect(c.configured, isFalse);
      expect((await c.me()).signedIn, isFalse);
      expect(b.requests, isEmpty);
    });

    test('Android：登入後存 token，之後帶 Bearer 與 X-Client', () async {
      final FakeBackend b = FakeBackend()
        ..me(email: 'a@b.co', entitled: true)
        ..routes['POST /api/auth/login'] =
            (_) => FakeBackend.json(<String, Object?>{'ok': true, 'token': 'tok-1'});
      final BackendClient c = appClient(b);
      // 沒 token 時不必連網就知道沒登入
      expect((await c.me()).signedIn, isFalse);
      expect(b.requests, isEmpty);

      await c.login('a@b.co', 'password123');
      final BackendMe me = await c.me();
      expect(me.email, 'a@b.co');
      expect(me.entitled, isTrue);
      final http.Request req = b.last('/api/me');
      expect(req.url.toString(), 'https://api.test/api/me');
      expect(req.headers['Authorization'], 'Bearer tok-1');
      expect(req.headers['X-Client'], 'app');
    });

    test('網頁：不帶 Authorization／X-Client（靠 cookie）', () async {
      final FakeBackend b = FakeBackend()..me(email: 'a@b.co');
      final BackendClient c = webClient(b);
      expect(c.configured, isTrue);
      expect((await c.me()).signedIn, isTrue);
      expect(b.last('/api/me').headers.containsKey('Authorization'), isFalse);
      expect(b.last('/api/me').headers.containsKey('X-Client'), isFalse);
    });

    test('後端的中文錯誤訊息會帶出來', () async {
      final FakeBackend b = FakeBackend()
        ..routes['POST /api/auth/login'] = (_) =>
            FakeBackend.json(<String, Object?>{'error': 'Email 或密碼不正確'}, 401);
      await expectLater(
        appClient(b).login('a@b.co', 'x'),
        throwsA(
          isA<BackendException>()
              .having((BackendException e) => e.status, 'status', 401)
              .having((BackendException e) => e.message, 'message', 'Email 或密碼不正確'),
        ),
      );
    });

    test('session 失效（401）→ 清掉 token，視為未登入', () async {
      final FakeBackend b = FakeBackend()
        ..routes['GET /api/progress'] =
            (_) => FakeBackend.json(<String, Object?>{'error': '請先登入'}, 401);
      final BackendClient c = appClient(b, token: 'expired');
      await expectLater(c.getProgress(), throwsA(isA<BackendException>()));
      expect(await c.maybeSignedIn(), isFalse);
    });

    test('連不上後端時 me() 丟例外（不可當成沒登入）', () async {
      final FakeBackend b = FakeBackend()..down = true;
      await expectLater(appClient(b, token: 't').me(), throwsA(anything));
    });

    test('登出：連不上也會清掉本機 token', () async {
      final FakeBackend b = FakeBackend()..down = true;
      final BackendClient c = appClient(b, token: 't');
      await c.logout();
      expect(await c.maybeSignedIn(), isFalse);
    });
  });

  group('BackendCloudGateway（進度同步）', () {
    test('已登入才算可用；signIn 已登入時不跳登入畫面', () async {
      final FakeBackend b = FakeBackend()..me(email: 'a@b.co');
      int dialogs = 0;
      final BackendCloudGateway g = BackendCloudGateway(
        client: webClient(b),
        interactiveLogin: () async {
          dialogs++;
          return true;
        },
      );
      expect(await g.isAvailable(), isTrue);
      expect(await g.signedInEmail(), 'a@b.co');
      expect(await g.signIn(), isTrue);
      expect(dialogs, 0);
    });

    test('未登入時 signIn 會跳登入畫面，結果照實回傳', () async {
      final FakeBackend b = FakeBackend()..me();
      bool answer = false;
      final BackendCloudGateway g = BackendCloudGateway(
        client: webClient(b),
        interactiveLogin: () async => answer,
      );
      expect(await g.isAvailable(), isFalse);
      expect(await g.signIn(), isFalse);
      answer = true;
      expect(await g.signIn(), isTrue);
    });

    test('連不上後端＝不可用（不丟例外）', () async {
      final FakeBackend b = FakeBackend()..down = true;
      final BackendCloudGateway g = BackendCloudGateway(
        client: webClient(b),
        interactiveLogin: () async => false,
      );
      expect(await g.isAvailable(), isFalse);
    });

    test('上傳後下載得回同一份', () async {
      Object? stored;
      final FakeBackend b = FakeBackend()
        ..routes['PUT /api/progress'] = (http.Request r) {
          stored = (jsonDecode(r.body) as Map<String, Object?>)['snapshot'];
          return FakeBackend.json(<String, Object?>{'ok': true});
        }
        ..routes['GET /api/progress'] =
            (_) => FakeBackend.json(<String, Object?>{'snapshot': stored});
      final BackendCloudGateway g = BackendCloudGateway(
        client: webClient(b),
        interactiveLogin: () async => false,
      );
      expect(await g.download(), isNull);
      await g.upload(snap('dev-1'));
      expect((await g.download())!.deviceId, 'dev-1');
    });

    test('後端沒資料時讀一次 Drive 舊快照（自動搬家）；後端有資料就不碰 Drive', () async {
      Object? stored;
      final FakeBackend b = FakeBackend()
        ..routes['GET /api/progress'] =
            (_) => FakeBackend.json(<String, Object?>{'snapshot': stored});
      final FakeLegacy legacy = FakeLegacy(snap('old-drive'));
      final BackendCloudGateway g = BackendCloudGateway(
        client: webClient(b),
        interactiveLogin: () async => false,
        legacy: legacy,
      );
      expect((await g.download())!.deviceId, 'old-drive');
      expect(legacy.downloads, 1);

      stored = snap('backend').toJson();
      expect((await g.download())!.deviceId, 'backend');
      expect(legacy.downloads, 1);
    });
  });

  group('BackendPurchaseGateway（網頁＋綠界）', () {
    BackendPurchaseGateway gateway(
      FakeBackend b, {
      Future<bool> Function()? login,
      void Function(String, Map<String, String>)? submit,
    }) => BackendPurchaseGateway(
      client: webClient(b),
      interactiveLogin: login ?? () async => false,
      submitForm: submit ?? (_, _) {},
    );

    test('queryOwned：沒登入＝確定沒有；已解鎖回 SKU；查不成丟例外', () async {
      final FakeBackend b = FakeBackend()..me();
      expect(await gateway(b).queryOwned(kSkus), isEmpty);
      b.me(email: 'a@b.co');
      expect(await gateway(b).queryOwned(kSkus), isEmpty);
      b.me(email: 'a@b.co', entitled: true);
      expect(await gateway(b).queryOwned(kSkus), kSkus);
      b.down = true;
      await expectLater(gateway(b).queryOwned(kSkus), throwsA(anything));
    });

    test('buy：沒登入且取消登入 → cancelled，不建單', () async {
      final FakeBackend b = FakeBackend()..me();
      expect(await gateway(b).buy(kFullUnlockSku), PurchaseResult.cancelled);
      expect(b.requests.any((http.Request r) => r.url.path == '/api/order'), isFalse);
    });

    test('buy：帳號已擁有（例如在 App 買過）→ alreadyOwned，不建單', () async {
      final FakeBackend b = FakeBackend()..me(email: 'a@b.co', entitled: true);
      expect(await gateway(b).buy(kFullUnlockSku), PurchaseResult.alreadyOwned);
      expect(b.requests.any((http.Request r) => r.url.path == '/api/order'), isFalse);
    });

    test('buy：建單後把綠界表單送出，且不回報結果（頁面會被導走）', () async {
      final FakeBackend b = FakeBackend()
        ..me(email: 'a@b.co')
        ..routes['POST /api/order'] = (_) => FakeBackend.json(<String, Object?>{
          'tradeNo': 'KL1',
          'action': 'https://payment-stage.ecpay.com.tw/Cashier/AioCheckOut/V5',
          'params': <String, Object?>{'MerchantTradeNo': 'KL1', 'TotalAmount': '350'},
        });
      String? action;
      Map<String, String>? params;
      final Future<PurchaseResult> f = gateway(
        b,
        submit: (String a, Map<String, String> p) {
          action = a;
          params = p;
        },
      ).buy(kFullUnlockSku);
      bool completed = false;
      unawaited(f.then((_) => completed = true));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(action, 'https://payment-stage.ecpay.com.tw/Cashier/AioCheckOut/V5');
      expect(params, <String, String>{'MerchantTradeNo': 'KL1', 'TotalAmount': '350'});
      expect(completed, isFalse);
    });

    test('buy：後端回 409 已擁有 → alreadyOwned；其他錯誤 → error', () async {
      final FakeBackend b = FakeBackend()
        ..me(email: 'a@b.co')
        ..routes['POST /api/order'] = (_) => FakeBackend.json(
          <String, Object?>{'error': '已擁有', 'alreadyOwned': true},
          409,
        );
      expect(await gateway(b).buy(kFullUnlockSku), PurchaseResult.alreadyOwned);
      b.routes['POST /api/order'] =
          (_) => FakeBackend.json(<String, Object?>{'error': '壞了'}, 500);
      expect(await gateway(b).buy(kFullUnlockSku), PurchaseResult.error);
    });
  });

  group('HybridPurchaseGateway（Android：Play＋帳號權益互通）', () {
    test('後端未設定或沒登入 → 與純 Play 相同，不碰後端', () async {
      final FakeBackend b = FakeBackend();
      final FakePlay play = FakePlay()..owned = kSkus;
      final HybridPurchaseGateway g = HybridPurchaseGateway(
        play: play,
        tokens: play,
        backend: appClient(b), // 有設定但沒 token＝沒登入
      );
      expect(await g.queryOwned(kSkus), kSkus);
      expect(await g.buy(kFullUnlockSku), PurchaseResult.purchased);
      expect(b.requests, isEmpty);
    });

    test('Play 已擁有＋已登入 → 把購買憑證送後端認領', () async {
      final FakeBackend b = FakeBackend()
        ..me(email: 'a@b.co')
        ..routes['POST /api/play/claim'] =
            (_) => FakeBackend.json(<String, Object?>{'entitled': true});
      final FakePlay play = FakePlay()..owned = kSkus;
      final HybridPurchaseGateway g = HybridPurchaseGateway(
        play: play,
        tokens: play,
        backend: appClient(b, token: 't'),
      );
      expect(await g.queryOwned(kSkus), kSkus);
      expect(jsonDecode(b.last('/api/play/claim').body), <String, Object?>{
        'productId': kFullUnlockSku,
        'purchaseToken': 'play-token-1',
      });
    });

    test('Play 沒有，但帳號在網頁買過 → App 也解鎖', () async {
      final FakeBackend b = FakeBackend()..me(email: 'a@b.co', entitled: true);
      final FakePlay play = FakePlay();
      final HybridPurchaseGateway g = HybridPurchaseGateway(
        play: play,
        tokens: play,
        backend: appClient(b, token: 't'),
      );
      expect(await g.queryOwned(kSkus), kSkus);
    });

    test('Play 沒有、帳號也沒買 → 確定沒有', () async {
      final FakeBackend b = FakeBackend()..me(email: 'a@b.co');
      final FakePlay play = FakePlay();
      final HybridPurchaseGateway g = HybridPurchaseGateway(
        play: play,
        tokens: play,
        backend: appClient(b, token: 't'),
      );
      expect(await g.queryOwned(kSkus), isEmpty);
    });

    test('Play 沒有且後端查不到 → 丟例外（可能是網頁買的，不能當成沒買）', () async {
      final FakeBackend b = FakeBackend()..down = true;
      final FakePlay play = FakePlay();
      final HybridPurchaseGateway g = HybridPurchaseGateway(
        play: play,
        tokens: play,
        backend: appClient(b, token: 't'),
      );
      await expectLater(g.queryOwned(kSkus), throwsA(anything));
    });

    test('Play 已擁有時，後端查不到或認領失敗都不影響解鎖', () async {
      final FakeBackend b = FakeBackend()..down = true;
      final FakePlay play = FakePlay()..owned = kSkus;
      final HybridPurchaseGateway g = HybridPurchaseGateway(
        play: play,
        tokens: play,
        backend: appClient(b, token: 't'),
      );
      expect(await g.queryOwned(kSkus), kSkus);
      expect(await g.buy(kFullUnlockSku), PurchaseResult.purchased);
    });

    test('Play 查詢失敗 → 例外往上傳（維持本機快取）', () async {
      final FakeBackend b = FakeBackend()..me(email: 'a@b.co', entitled: true);
      final FakePlay play = FakePlay()..fail = true;
      final HybridPurchaseGateway g = HybridPurchaseGateway(
        play: play,
        tokens: play,
        backend: appClient(b, token: 't'),
      );
      await expectLater(g.queryOwned(kSkus), throwsA(isA<StateError>()));
    });
  });
}
