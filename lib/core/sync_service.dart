import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'db.dart';
import 'progress_store.dart';
import 'sync_models.dart';

/// Phase 2 跨裝置進度同步（Google Drive appDataFolder）的 App 端核心。
/// 完整設計見 docs/PLAN_billing_sync.md §3。
///
/// 這是「骨架」：同步狀態、設定持久化、合併（取 max 防退步）、export/import round-trip
/// 都已就緒且可單元測試。真正打 Google 登入 / Drive API 的部分抽在 [CloudGateway] 介面後，
/// 預設用 [StubCloudGateway]（永遠回報「未連線」）。等 OAuth 開好後，新增一個
/// google_sign_in + googleapis 的實作換上去即可，本檔與 UI 都不用改。
///
/// ⚠️ v1.0 上架版本維持 [kSyncFeatureEnabled] = false：設定頁不顯示同步卡、不觸發任何
/// 網路行為，保持「離線零收集」（對應 Play Data safety 情境 A）。要開賣同步那一版才翻 true，
/// 並同時把 Play 問卷改情境 B、換隱私政策（見 docs/PLAY_STORE_LAUNCH.md「之後改版必改清單」）。

/// 同步功能總開關。false＝整套同步 UI/行為隱藏（v1.0 離線版）。
/// ⚠️ 目前為開發/驗證階段暫開（true）以實機測試 Drive 同步。
/// 送審「B 版（含同步）」前務必照 docs/PLAY_STORE_LAUNCH.md「之後改版必改清單」成對處理
/// （Data safety 情境 A→B、換隱私頁、versionCode +1）；不可把這個 true 直接覆蓋已上封測的 A 版。
const bool kSyncFeatureEnabled = true;

/// Drive 上的快照檔名（存在 appDataFolder 隱藏資料夾內）。
const String kSnapshotFileName = 'progress.json';

/// 最小權限 scope：只看得到本 App 自己的隱藏資料夾，看不到使用者其他檔案。
const String kDriveAppDataScope = 'https://www.googleapis.com/auth/drive.appdata';

/// Web 類型 OAuth client 的 client ID（結尾 `.apps.googleusercontent.com`）。
/// google_sign_in 在 Android 上沒用 google-services.json 時，登入**必須**帶這個當
/// serverClientId（見 docs/OAUTH_SETUP.md 步驟 4.5 與 drive_cloud_gateway.dart 註解）。
/// （已填：Cloud Console 的 Web 類型 OAuth client，2026-06-29 建）
const String kGoogleServerClientId =
    '516765062293-qbujj1d4jbvv1ase1h0slf3svg8054o5.apps.googleusercontent.com';

enum SyncStatus { idle, syncing, ok, failed }

/// 雲端閘道：把 google_sign_in / Drive API 隔在介面後，方便測試注入假實作。
abstract class CloudGateway {
  /// 目前是否已登入且雲端可用。
  Future<bool> isAvailable();

  /// 已登入的家長 Google 帳號 email（顯示用）；未登入回 null。
  Future<String?> signedInEmail();

  /// 家長主動觸發登入並授權 drive.appdata。回傳是否成功。
  Future<bool> signIn();

  /// 登出（關閉同步時）。
  Future<void> signOut();

  /// 下載雲端快照；appDataFolder 內尚無檔案則回 null。
  Future<ProgressSnapshot?> download();

  /// 上傳快照覆蓋 appDataFolder 的 [kSnapshotFileName]。
  Future<void> upload(ProgressSnapshot snapshot);

  /// 刪除雲端快照（隱私政策承諾的「刪除已同步的進度」）。沒有檔案也視為成功。
  Future<void> wipe();
}

/// 預設骨架實作：永遠未連線。換成真的 Drive 同步前的佔位。
///
/// TODO(sync): 新增 `DriveCloudGateway implements CloudGateway`，以 google_sign_in + googleapis 實作：
///   - 依賴：pubspec 加 `google_sign_in`、`googleapis`（drive v3）、`googleapis_auth`。
///   - signIn()        → GoogleSignIn(scopes:[kDriveAppDataScope]).signIn()，取 authHeaders。
///   - isAvailable()   → 是否有已登入帳號 + 能取得授權標頭。
///   - download()      → drive.files.list(spaces:'appDataFolder', q:name=progress.json)
///                       → 有則 files.get(downloadOptions: fullMedia) → jsonDecode → ProgressSnapshot.fromJson。
///   - upload()        → 無檔則 create、有檔則 update，parents:['appDataFolder']、media=快照 JSON。
///   接上後把 [SyncService.instance] 的 gateway 換成它（見 main.dart）。
///   先決條件（Kevin 在 Google Cloud Console）：建 OAuth Client(Android) + 填 release/debug SHA-1、
///   OAuth consent screen 加 scope drive.appdata、啟用 Drive API（見 PLAN §7）。
class StubCloudGateway implements CloudGateway {
  const StubCloudGateway();

  @override
  Future<bool> isAvailable() async => false;

  @override
  Future<String?> signedInEmail() async => null;

  @override
  Future<bool> signIn() async => false;

  @override
  Future<void> signOut() async {}

  @override
  Future<ProgressSnapshot?> download() async => null;

  @override
  Future<void> upload(ProgressSnapshot snapshot) async {}

  @override
  Future<void> wipe() async {}
}

/// 同步狀態的單一事實來源。UI 同步讀 [enabled]/[account]/[status]，變更後 notifyListeners。
class SyncService extends ChangeNotifier {
  SyncService._(this._gateway);

  /// 全域單例。預設用骨架閘道；接上真 Drive 後改這裡的 gateway。
  static SyncService instance = SyncService._(const StubCloudGateway());

  /// 在 App 啟動（init 前）注入真實雲端閘道，例如 main 裡：
  /// `if (kSyncFeatureEnabled) SyncService.useGateway(DriveCloudGateway());`
  /// 預設骨架閘道永遠未連線；這樣 sync_service.dart 不必依賴 googleapis。
  static void useGateway(CloudGateway gateway) {
    instance = SyncService._(gateway);
  }

  /// 測試用：注入假閘道並重置狀態。
  @visibleForTesting
  static void debugSetGateway(CloudGateway gateway) {
    instance = SyncService._(gateway);
  }

  final CloudGateway _gateway;

  static const String _kEnabled = 'sync_enabled';
  static const String _kAccount = 'sync_account';
  static const String _kLastSync = 'last_sync_at';
  static const String _kDeviceId = 'device_id';
  static const String _kPendingReplace = 'sync_pending_replace';

  bool _enabled = false;
  String? _account;
  int _lastSyncAt = 0;
  String _deviceId = '';
  SyncStatus _status = SyncStatus.idle;

  /// 破壞性本機變更（清除進度／刪孩子）尚未成功覆蓋上雲：
  /// 下次同步必須「整包覆蓋」而非合併，否則雲端舊快照會把剛刪掉的資料復活。
  bool _pendingReplace = false;

  bool get enabled => _enabled;
  String? get account => _account;
  int get lastSyncAt => _lastSyncAt;
  String get deviceId => _deviceId;
  SyncStatus get status => _status;

  /// 啟動：載入同步設定、確保 device_id 存在。不做網路行為（失敗不阻擋進 App）。
  /// 之後若 [enabled]，呼叫端可在背景觸發 [syncNow]。
  Future<void> init() async {
    final Map<String, String> s = await _loadSettings();
    _enabled = (s[_kEnabled] ?? '0') == '1';
    _account = s[_kAccount];
    _lastSyncAt = int.tryParse(s[_kLastSync] ?? '0') ?? 0;
    _pendingReplace = (s[_kPendingReplace] ?? '0') == '1';
    _deviceId = s[_kDeviceId] ?? '';
    if (_deviceId.isEmpty) {
      _deviceId = _newDeviceId();
      await _setSetting(_kDeviceId, _deviceId);
    }
    // 進度一有變動（過關、拿星星、扭蛋…）就自動存到帳號，不必等下次開啟。
    ProgressStore.instance.onProgressChanged = () =>
        instance.scheduleAutoSync();
    notifyListeners();
  }

  /// 自動同步的緩衝時間：過關當下會連續寫好幾筆（星星、難度、錢包、貼紙、成就），
  /// 等它們都落地再一次上傳。
  static const Duration kAutoSyncDelay = Duration(seconds: 2);

  Timer? _autoTimer;
  Future<void>? _inFlight; // 進行中的那一輪同步
  bool _again = false; // 同步進行中又有人要求同步 → 結束後再跑一輪

  /// 排一次自動同步（[kAutoSyncDelay] 內的多次呼叫併成一次）。未開啟同步時不做事。
  void scheduleAutoSync() {
    if (!_enabled) return;
    _autoTimer?.cancel();
    _autoTimer = Timer(kAutoSyncDelay, () {
      _autoTimer = null;
      unawaited(syncNow());
    });
  }

  /// 有排定中的自動同步就立刻執行（切到背景／切走分頁前呼叫，趕在被關掉前送出）。
  void flushPending() {
    if (_autoTimer == null) return;
    _autoTimer!.cancel();
    _autoTimer = null;
    unawaited(syncNow());
  }

  /// 家長開啟同步：登入 → 首次同步（合併雲端與本機，取 max 防退步，不會吃掉任一邊進度）。
  /// 呼叫端須已通過 parent gate。回傳是否成功開啟。
  ///
  /// TODO(sync): PLAN §3.7 提到「首次開啟若雲端有資料，詢問用雲端覆蓋本機 or 上傳本機」。
  /// 目前採安全預設＝雙向合併取 max（不需使用者抉擇、也不會退步）；日後要做覆蓋詢問再加。
  Future<bool> enable() async {
    if (!await _gateway.signIn()) return false;
    _enabled = true;
    _account = await _gateway.signedInEmail();
    await _setSetting(_kEnabled, '1');
    if (_account != null) await _setSetting(_kAccount, _account!);
    // 重新開啟＝使用者重新選擇連上雲端：回到「合併」語意，放掉舊的覆蓋意圖。
    await _setPendingReplace(false);
    notifyListeners();
    await syncNow();
    return true;
  }

  /// 關閉同步並登出。本機進度永遠保留（訪客也存），只是不再上雲。
  /// [alsoWipeCloud] 為 true 時先刪除雲端快照（隱私政策承諾的「刪除已同步的進度」）。
  /// 回傳雲端刪除是否成功（未要求刪除時恆為 true）；刪除失敗仍會登出關閉。
  Future<bool> disable({bool alsoWipeCloud = false}) async {
    bool wiped = true;
    if (alsoWipeCloud) {
      try {
        wiped = await _gateway.isAvailable();
        if (wiped) {
          await _gateway.wipe();
          await _setPendingReplace(false); // 雲端已空，覆蓋意圖一併了結
        }
      } catch (_) {
        wiped = false;
      }
    }
    await _gateway.signOut();
    _autoTimer?.cancel();
    _autoTimer = null;
    _enabled = false;
    _account = null;
    await _setSetting(_kEnabled, '0');
    await _setSetting(_kAccount, '');
    notifyListeners();
    return wiped;
  }

  /// 破壞性本機變更（清除進度、刪除孩子）後呼叫：把本機現況「整包覆蓋」上雲，
  /// 不做合併——否則下次同步時雲端舊快照會把剛刪掉的資料復活。
  /// 失敗（離線等）時保留 pending 旗標，下次 [syncNow] 會改走覆蓋補做。
  Future<void> pushLocalReplace() async {
    if (!_enabled) return;
    await _setPendingReplace(true);
    _setStatus(SyncStatus.syncing);
    try {
      if (!await _gateway.isAvailable()) {
        _setStatus(SyncStatus.failed);
        return;
      }
      final ProgressSnapshot local = await _exportLocal();
      await _gateway.upload(local);
      _lastSyncAt = local.updatedAt;
      await _setSetting(_kLastSync, '$_lastSyncAt');
      await _setPendingReplace(false);
      _setStatus(SyncStatus.ok);
    } catch (_) {
      _setStatus(SyncStatus.failed);
    }
  }

  /// 立即同步：下載雲端 → 與本機合併（取 max）→ 寫回本機 → 上傳合併結果。
  /// 全程失敗靜默降級（純本機照常跑），只更新 [status] 供設定頁顯示。
  /// 若有未完成的「覆蓋上雲」（見 [pushLocalReplace]），先補做覆蓋、不合併。
  ///
  /// 同一時間只跑一輪：進行中再被呼叫，會等這一輪結束後自動補跑一輪
  /// （回傳的是進行中那一輪的 Future）。
  Future<void> syncNow() {
    if (!_enabled) return Future<void>.value();
    final Future<void>? running = _inFlight;
    if (running != null) {
      _again = true;
      return running;
    }
    final Future<void> run = _syncOnce().whenComplete(() {
      _inFlight = null;
      if (_again) {
        _again = false;
        scheduleAutoSync();
      }
    });
    _inFlight = run;
    return run;
  }

  Future<void> _syncOnce() async {
    if (_pendingReplace) {
      await pushLocalReplace();
      return;
    }
    _setStatus(SyncStatus.syncing);
    try {
      if (!await _gateway.isAvailable()) {
        _setStatus(SyncStatus.failed);
        return;
      }
      final int rev = ProgressStore.instance.revision;
      final ProgressSnapshot local = await _exportLocal();
      final ProgressSnapshot? remote = await _gateway.download();
      if (ProgressStore.instance.revision != rev) {
        // 下載期間本機進度又變了（孩子剛好過關／扭蛋）：這份合併結果已經過時，
        // 寫回本機會把剛發生的變動蓋掉 → 這一輪作廢，稍後用最新狀態重來。
        _setStatus(SyncStatus.idle);
        _again = true;
        return;
      }
      final ProgressSnapshot merged = remote == null
          ? local
          : ProgressSnapshot.merge(local, remote);
      if (remote != null) {
        await _importMerged(merged);
      }
      await _gateway.upload(merged);
      _lastSyncAt = merged.updatedAt;
      await _setSetting(_kLastSync, '$_lastSyncAt');
      _setStatus(SyncStatus.ok);
    } catch (_) {
      _setStatus(SyncStatus.failed);
    }
  }

  Future<void> _setPendingReplace(bool v) async {
    _pendingReplace = v;
    await _setSetting(_kPendingReplace, v ? '1' : '0');
  }

  Future<ProgressSnapshot> _exportLocal() async {
    final int now = DateTime.now().millisecondsSinceEpoch;
    if (!AppDb.instance.ready) {
      // 無平台（測試）→ 空快照。
      return ProgressSnapshot(
        schema: kSnapshotSchema,
        deviceId: _deviceId,
        updatedAt: now,
        profiles: const <ProfileMeta>[],
        data: const <String, ProfileData>{},
      );
    }
    return AppDb.instance.exportSnapshot(_deviceId, now);
  }

  Future<void> _importMerged(ProgressSnapshot merged) async {
    if (!AppDb.instance.ready) return;
    await AppDb.instance.importSnapshot(merged);
    // 重新載入期間若剛好又有變動，記憶體可能被較舊的讀取結果蓋掉 → 再載一次對齊資料庫。
    for (int i = 0; i < 3; i++) {
      final int rev = ProgressStore.instance.revision;
      await ProgressStore.instance.reload();
      if (ProgressStore.instance.revision == rev) break;
    }
  }

  void _setStatus(SyncStatus s) {
    _status = s;
    notifyListeners();
  }

  String _newDeviceId() {
    final Random r = Random();
    final int ms = DateTime.now().microsecondsSinceEpoch;
    final int rand = r.nextInt(0x7fffffff);
    return '${ms.toRadixString(16)}-${rand.toRadixString(16)}';
  }

  Future<Map<String, String>> _loadSettings() async {
    if (!AppDb.instance.ready) return <String, String>{};
    try {
      return await AppDb.instance.loadSettings();
    } catch (_) {
      return <String, String>{};
    }
  }

  Future<void> _setSetting(String key, String value) async {
    if (!AppDb.instance.ready) return;
    try {
      await AppDb.instance.setSetting(key, value);
    } catch (_) {}
  }
}
