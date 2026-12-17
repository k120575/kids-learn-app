import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../db.dart';

/// 自家後端（server/，Cloudflare Worker）的網址。
///
/// - 網頁版：與 API 同源，留空即可（用相對路徑）。
/// - Android：打包時用 `--dart-define=BACKEND_URL=https://你的網域` 帶入。
///   **留空＝App 完全不碰後端**，行為與接後端之前一模一樣（Play Billing＋Drive 同步）。
const String kBackendUrl = String.fromEnvironment('BACKEND_URL');

/// 後端回了非 2xx。[message] 是後端給使用者看的中文訊息。
class BackendException implements Exception {
  const BackendException(this.status, this.message, [this.body = const <String, Object?>{}]);

  final int status;
  final String message;
  final Map<String, Object?> body;

  @override
  String toString() => 'BackendException($status, $message)';
}

/// 網頁購買的退款狀態（`/api/me` 的 refund 欄位；不能退也沒在退時整個是 null）。
class RefundInfo {
  const RefundInfo({required this.requested, required this.amount, this.until});

  /// true＝已申請、處理中；false＝現在可以申請。
  final bool requested;
  final int amount;

  /// 可申請的最後一天（台灣日期 YYYY-MM-DD）；處理中時為 null。
  final String? until;

  static RefundInfo? parse(Object? raw) {
    if (raw is! Map) return null;
    final Object? state = raw['state'];
    if (state != 'available' && state != 'requested') return null;
    return RefundInfo(
      requested: state == 'requested',
      amount: (raw['amount'] as num?)?.toInt() ?? 0,
      until: raw['until'] as String?,
    );
  }
}

/// `/api/me` 的結果。[email] 為 null＝未登入。
class BackendMe {
  const BackendMe({this.email, this.entitled = false, this.refund});

  final String? email;
  final bool entitled;
  final RefundInfo? refund;

  bool get signedIn => email != null;
}

/// 綠界付款頁的表單（[action] 網址＋要 POST 的欄位）。
class EcpayCheckout {
  const EcpayCheckout(this.action, this.params);

  final String action;
  final Map<String, String> params;
}

/// 後端 API 的薄封裝。登入狀態：
/// - 網頁：HttpOnly cookie，由瀏覽器自動帶（這裡看不到也不需要管）。
/// - Android：登入回應給的 token，存在本機 settings 表，之後用 `Authorization: Bearer` 帶。
class BackendClient {
  BackendClient({
    http.Client? httpClient,
    String baseUrl = kBackendUrl,
    bool? isWeb,
    Future<String?> Function()? loadToken,
    Future<void> Function(String? token)? saveToken,
  }) : _http = httpClient ?? http.Client(),
       _base = baseUrl.endsWith('/')
           ? baseUrl.substring(0, baseUrl.length - 1)
           : baseUrl,
       _isWeb = isWeb ?? kIsWeb,
       _loadToken = loadToken ?? _loadTokenFromDb,
       _saveToken = saveToken ?? _saveTokenToDb;

  static BackendClient instance = BackendClient();

  static const String _tokenKey = 'backend_token';
  static const Duration _timeout = Duration(seconds: 15);

  final http.Client _http;
  final String _base;
  final bool _isWeb;
  final Future<String?> Function() _loadToken;
  final Future<void> Function(String? token) _saveToken;

  String? _token;
  bool _tokenLoaded = false;

  /// 後端是否可用：網頁版一律可用（同源）；Android 要有設定 BACKEND_URL。
  bool get configured => _isWeb || _base.isNotEmpty;

  static Future<String?> _loadTokenFromDb() async {
    if (!AppDb.instance.ready) return null;
    final String? t = (await AppDb.instance.loadSettings())[_tokenKey];
    return (t == null || t.isEmpty) ? null : t;
  }

  static Future<void> _saveTokenToDb(String? token) async {
    if (!AppDb.instance.ready) return;
    await AppDb.instance.setSetting(_tokenKey, token ?? '');
  }

  Future<String?> _currentToken() async {
    if (_isWeb) return null;
    if (!_tokenLoaded) {
      try {
        _token = await _loadToken();
      } catch (_) {
        _token = null;
      }
      _tokenLoaded = true;
    }
    return _token;
  }

  /// 本機是否「可能」有登入狀態。Android 沒有 token 就確定沒登入（不必連網）；
  /// 網頁看不到 cookie，一律回 true（要問後端才知道）。
  Future<bool> maybeSignedIn() async =>
      _isWeb || (await _currentToken()) != null;

  Uri _uri(String path) =>
      _base.isEmpty ? Uri.base.resolve(path) : Uri.parse('$_base$path');

  Future<Map<String, Object?>> _send(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) async {
    if (!configured) throw const BackendException(0, '尚未設定後端');
    final String? token = await _currentToken();
    final http.Request req = http.Request(method, _uri(path));
    if (!_isWeb) req.headers['X-Client'] = 'app';
    if (token != null) req.headers['Authorization'] = 'Bearer $token';
    if (body != null) {
      req.headers['Content-Type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    final http.Response res = await http.Response.fromStream(
      await _http.send(req).timeout(_timeout),
    );
    Map<String, Object?> data = const <String, Object?>{};
    try {
      final Object? decoded = jsonDecode(utf8.decode(res.bodyBytes));
      if (decoded is Map) data = decoded.cast<String, Object?>();
    } catch (_) {}
    if (res.statusCode < 200 || res.statusCode >= 300) {
      // session 失效：清掉本機 token，之後視為未登入
      if (res.statusCode == 401 && token != null && path != '/api/auth/login') {
        await _setToken(null);
      }
      throw BackendException(
        res.statusCode,
        (data['error'] as String?) ?? '連線發生問題（${res.statusCode}）',
        data,
      );
    }
    return data;
  }

  Future<void> _setToken(String? token) async {
    _token = token;
    _tokenLoaded = true;
    try {
      await _saveToken(token);
    } catch (_) {}
  }

  /// 登入類回應：Android 把回傳的 token 存起來。
  Future<void> _adoptSession(Map<String, Object?> data) async {
    final Object? token = data['token'];
    if (!_isWeb && token is String && token.isNotEmpty) await _setToken(token);
  }

  // ───────── 帳號 ─────────

  /// 目前登入狀態與是否已解鎖。連不上後端會丟例外（呼叫端據此區分「沒登入」與「查不到」）。
  Future<BackendMe> me() async {
    if (!await maybeSignedIn()) return const BackendMe();
    final Map<String, Object?> data;
    try {
      data = await _send('GET', '/api/me');
    } on BackendException catch (e) {
      if (e.status == 401) return const BackendMe();
      rethrow;
    }
    final Object? user = data['user'];
    if (user is! Map) return const BackendMe();
    return BackendMe(
      email: user['email'] as String?,
      entitled: data['entitled'] == true,
      refund: RefundInfo.parse(data['refund']),
    );
  }

  /// Email 註冊第一步：寄驗證碼。回傳驗證碼有效分鐘數；
  /// devCode 只有本機測試後端（DEV_SHOW_CODE=1，不真的寄信）才會有值。
  Future<({int minutes, String? devCode})> emailStart(
    String email,
    String password,
  ) async {
    final Map<String, Object?> d = await _send(
      'POST',
      '/api/auth/email/start',
      body: <String, Object?>{'email': email, 'password': password},
    );
    return (
      minutes: (d['minutes'] as num?)?.toInt() ?? 10,
      devCode: d['devCode'] as String?,
    );
  }

  /// Email 註冊第二步：驗證碼正確即建立帳號並登入。
  Future<void> emailVerify(String email, String code) async => _adoptSession(
    await _send(
      'POST',
      '/api/auth/email/verify',
      body: <String, Object?>{'email': email, 'code': code},
    ),
  );

  Future<void> login(String email, String password) async => _adoptSession(
    await _send(
      'POST',
      '/api/auth/login',
      body: <String, Object?>{'email': email, 'password': password},
    ),
  );

  /// 忘記密碼：寄重設驗證碼（不論帳號是否存在都回成功）。
  /// 回傳值只有本機測試後端才有（見 [emailStart] 的 devCode）。
  Future<String?> forgot(String email) async {
    final Map<String, Object?> d = await _send(
      'POST',
      '/api/auth/forgot',
      body: <String, Object?>{'email': email},
    );
    return d['devCode'] as String?;
  }

  Future<void> resetPassword(String email, String code, String password) async =>
      _adoptSession(
        await _send(
          'POST',
          '/api/auth/reset',
          body: <String, Object?>{
            'email': email,
            'code': code,
            'password': password,
          },
        ),
      );

  /// Android：用 Google 登入拿到的 ID token 換本站 session。
  Future<void> loginWithGoogleIdToken(String idToken) async => _adoptSession(
    await _send(
      'POST',
      '/api/auth/google/idtoken',
      body: <String, Object?>{'idToken': idToken},
    ),
  );

  Future<void> logout() async {
    try {
      await _send('POST', '/api/auth/logout');
    } catch (_) {
      // 連不上也要把本機登入狀態清掉
    }
    await _setToken(null);
  }

  /// 刪除帳號與其雲端資料（進度、解鎖權益）。無法復原。
  Future<void> deleteAccount() async {
    await _send('POST', '/api/account/delete');
    await _setToken(null);
  }

  // ───────── 進度同步 ─────────

  /// 雲端進度快照（原始 JSON）；尚無資料回 null。
  Future<Map<String, Object?>?> getProgress() async {
    final Object? snap = (await _send('GET', '/api/progress'))['snapshot'];
    return snap is Map ? snap.cast<String, Object?>() : null;
  }

  Future<void> putProgress(Map<String, Object?> snapshot) async {
    await _send(
      'PUT',
      '/api/progress',
      body: <String, Object?>{'snapshot': snapshot},
    );
  }

  Future<void> deleteProgress() async {
    await _send('DELETE', '/api/progress');
  }

  // ───────── 購買 ─────────

  /// 網頁：建立綠界訂單，回付款頁表單。已擁有會丟 409（body.alreadyOwned=true）。
  Future<EcpayCheckout> createOrder() async {
    final Map<String, Object?> d = await _send('POST', '/api/order');
    final Map<String, String> params = <String, String>{
      for (final MapEntry<Object?, Object?> e
          in ((d['params'] as Map?) ?? const <Object?, Object?>{}).entries)
        '${e.key}': '${e.value}',
    };
    return EcpayCheckout(d['action'] as String, params);
  }

  /// 申請退款（付款後 7 天內、每帳號一次）。成功後後端立刻撤銷解鎖。
  Future<void> requestRefund() async {
    await _send('POST', '/api/refund/request');
  }

  /// Android：把 Play 購買憑證掛到帳號上。回傳後端是否確認已購買。
  Future<bool> claimPlayPurchase(String productId, String purchaseToken) async {
    final Map<String, Object?> d = await _send(
      'POST',
      '/api/play/claim',
      body: <String, Object?>{
        'productId': productId,
        'purchaseToken': purchaseToken,
      },
    );
    return d['entitled'] == true;
  }
}
