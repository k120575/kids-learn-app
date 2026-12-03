import '../entitlement_service.dart';
import 'backend_client.dart';

/// 取得某商品的 Play 購買憑證（[PlayBillingGateway] 實作）。
abstract class PlayTokenSource {
  String? purchaseTokenFor(String sku);
}

/// Android 的付費閘道：Google Play Billing 為主，再與自家後端的「帳號權益」互通。
///
/// - 在 App 買（Play）：照舊走 Play；若家長有登入帳號，順手把購買憑證送到後端認領，
///   這樣同一個帳號登入網頁版也會解鎖。
/// - 在網頁買（綠界）：Play 查不到，但後端說這個帳號已解鎖 → App 也解鎖。
///   Google Play 政策允許 App 讓使用者登入後使用「在別處買的內容」，
///   但 **App 內不可出現導去網頁付款的連結或文字**——所以這裡只「認」不「導」。
///
/// 後端沒設定（BACKEND_URL 空）或家長沒登入時，行為與純 Play 完全相同。
class HybridPurchaseGateway implements PurchaseGateway {
  HybridPurchaseGateway({
    required PurchaseGateway play,
    PlayTokenSource? tokens,
    BackendClient? backend,
  }) : this._(play, tokens, backend ?? BackendClient.instance);

  HybridPurchaseGateway._(this._play, this._tokens, this._backend);

  final PurchaseGateway _play;
  final PlayTokenSource? _tokens;
  final BackendClient _backend;

  @override
  Future<bool> isAvailable() => _play.isAvailable();

  /// 把 Play 的購買掛到帳號上。盡力而為：失敗不影響本機解鎖，下次對帳再試。
  Future<void> _claim(String sku) async {
    final String? token = _tokens?.purchaseTokenFor(sku);
    if (token == null) return;
    try {
      await _backend.claimPlayPurchase(sku, token);
    } catch (_) {}
  }

  @override
  Future<Set<String>> queryOwned(Set<String> skus) async {
    // Play 查不成會丟例外，直接往上（維持本機快取）。
    final Set<String> owned = <String>{...await _play.queryOwned(skus)};
    if (!_backend.configured || !await _backend.maybeSignedIn()) return owned;

    final BackendMe me;
    try {
      me = await _backend.me();
    } catch (_) {
      // 後端查不到。Play 已確認擁有就夠了；否則「可能是在網頁買的」，
      // 不能把查不到當成沒買（契約：查不成要丟例外，呼叫端維持本機快取）。
      if (owned.contains(kFullUnlockSku)) return owned;
      rethrow;
    }
    if (!me.signedIn) return owned;
    for (final String sku in owned) {
      await _claim(sku);
    }
    if (me.entitled && skus.contains(kFullUnlockSku)) owned.add(kFullUnlockSku);
    return owned;
  }

  @override
  Future<PurchaseResult> buy(String sku) async {
    final PurchaseResult r = await _play.buy(sku);
    if ((r == PurchaseResult.purchased || r == PurchaseResult.alreadyOwned) &&
        _backend.configured &&
        await _backend.maybeSignedIn()) {
      await _claim(sku);
    }
    return r;
  }
}
