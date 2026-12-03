import '../sync_models.dart';
import '../sync_service.dart';
import 'backend_client.dart';

/// 進度同步閘道：存到自家後端（server/），取代 Google Drive。
///
/// App（Android）與網頁版登入同一個帳號（Google 或 Email），讀寫的就是同一份進度。
///
/// [interactiveLogin]：需要家長登入時叫出登入畫面，回傳是否登入成功。
/// [legacy]：舊的 Drive 閘道（僅 Android）。後端還沒有這個帳號的進度時，
/// 會試著讀一次 Drive 上的舊快照交給 [SyncService] 合併上傳——等於自動搬家，
/// 搬完後端就有資料，之後不再碰 Drive。沒授權過 Drive 的人讀到 null，沒有任何影響。
class BackendCloudGateway implements CloudGateway {
  BackendCloudGateway({
    BackendClient? client,
    required Future<bool> Function() interactiveLogin,
    CloudGateway? legacy,
  }) : this._(client ?? BackendClient.instance, interactiveLogin, legacy);

  BackendCloudGateway._(this._client, this._interactiveLogin, this._legacy);

  final BackendClient _client;
  final Future<bool> Function() _interactiveLogin;
  final CloudGateway? _legacy;

  Future<BackendMe?> _me() async {
    if (!_client.configured) return null;
    try {
      return await _client.me();
    } catch (_) {
      return null; // 連不上：視為目前不可用（同步全程靜默降級）
    }
  }

  @override
  Future<bool> isAvailable() async => (await _me())?.signedIn ?? false;

  @override
  Future<String?> signedInEmail() async => (await _me())?.email;

  @override
  Future<bool> signIn() async {
    if (!_client.configured) return false;
    if (await isAvailable()) return true; // 已登入（例如剛從 Google 登入頁回來）
    return _interactiveLogin();
  }

  @override
  Future<void> signOut() => _client.logout();

  @override
  Future<ProgressSnapshot?> download() async {
    final Map<String, Object?>? remote = await _client.getProgress();
    if (remote != null) return ProgressSnapshot.fromJson(remote);
    final CloudGateway? legacy = _legacy;
    if (legacy == null) return null;
    try {
      return await legacy.download();
    } catch (_) {
      return null; // 舊資料讀不到不影響新同步
    }
  }

  @override
  Future<void> upload(ProgressSnapshot snapshot) =>
      _client.putProgress(snapshot.toJson());

  @override
  Future<void> wipe() => _client.deleteProgress();
}
