import 'dart:async';

import '../entitlement_service.dart';
import 'backend_client.dart';

/// 網頁版的付費閘道：解鎖權益掛在「帳號」上，付款走綠界（信用卡）。
///
/// 購買流程會離開本頁：建單 → 表單 POST 導去綠界 → 付完由後端導回首頁（`/?paid=1`），
/// App 重新載入後 [EntitlementService.init] 的對帳就會查到已解鎖。
/// 所以 [buy] 成功啟動時不會「回來」——回傳的 Future 不會完成，頁面隨即被導走。
class BackendPurchaseGateway implements PurchaseGateway {
  BackendPurchaseGateway({
    BackendClient? client,
    required Future<bool> Function() interactiveLogin,
    required void Function(String action, Map<String, String> params) submitForm,
  }) : this._(client ?? BackendClient.instance, interactiveLogin, submitForm);

  BackendPurchaseGateway._(this._client, this._interactiveLogin, this._submitForm);

  final BackendClient _client;
  final Future<bool> Function() _interactiveLogin;
  final void Function(String action, Map<String, String> params) _submitForm;

  @override
  Future<bool> isAvailable() async => _client.configured;

  /// 契約（見 [PurchaseGateway.queryOwned]）：空集合＝確定沒擁有；查不成必須丟例外。
  /// - 連不上後端 → [BackendClient.me] 丟例外 → 呼叫端維持本機快取。
  /// - 沒登入 → 確定沒有（權益跟帳號走；登出後就該鎖回去）。
  @override
  Future<Set<String>> queryOwned(Set<String> skus) async {
    final BackendMe me = await _client.me();
    if (me.signedIn && me.entitled) return skus.intersection(<String>{kFullUnlockSku});
    return <String>{};
  }

  @override
  Future<PurchaseResult> buy(String sku) async {
    if (sku != kFullUnlockSku || !_client.configured) {
      return PurchaseResult.unavailable;
    }
    // 權益要掛在帳號上，所以一定要先登入。
    BackendMe me = await _client.me();
    if (!me.signedIn) {
      if (!await _interactiveLogin()) return PurchaseResult.cancelled;
      me = await _client.me();
      if (!me.signedIn) return PurchaseResult.cancelled;
    }
    if (me.entitled) return PurchaseResult.alreadyOwned; // 這個帳號早就買過（例如在 App 買的）

    final EcpayCheckout checkout;
    try {
      checkout = await _client.createOrder();
    } on BackendException catch (e) {
      if (e.status == 409 && e.body['alreadyOwned'] == true) {
        return PurchaseResult.alreadyOwned;
      }
      return PurchaseResult.error;
    }
    _submitForm(checkout.action, checkout.params);
    // 頁面正在被導去綠界；不回報結果（回來時整個 App 會重新載入並對帳）。
    return Completer<PurchaseResult>().future;
  }
}
