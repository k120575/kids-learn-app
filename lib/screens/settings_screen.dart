import 'package:flutter/material.dart';

import '../content/access_policy.dart';
import '../content/support_info.dart';
import '../core/audio_service.dart';
import '../core/backend/backend_client.dart';
import '../core/entitlement_service.dart';
import '../core/progress_store.dart';
import '../core/responsive.dart';
import '../core/sync_service.dart';
import '../core/theme.dart';
import '../core/widgets/game_scaffold.dart';
import 'dashboard_screen.dart';
import 'paywall_screen.dart';
import 'profiles_screen.dart';

/// 設定頁（由家長鎖進入）：音效、螢幕時間提醒、總星數、清除進度。
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final ProgressStore _store = ProgressStore.instance;

  @override
  void initState() {
    super.initState();
    // 自動同步在背景跑：狀態／上次儲存時間變了要跟著更新畫面。
    SyncService.instance.addListener(_onSyncChanged);
    _loadRefund();
  }

  /// 網頁購買的退款狀態；沒買過、過期、查不到都是 null（不顯示）。
  RefundInfo? _refund;
  bool _refundBusy = false;

  Future<void> _loadRefund() async {
    if (!BackendClient.instance.configured) return;
    RefundInfo? info;
    try {
      info = (await BackendClient.instance.me()).refund;
    } catch (_) {
      return; // 連不上：維持現狀
    }
    if (mounted) setState(() => _refund = info);
  }

  @override
  void dispose() {
    SyncService.instance.removeListener(_onSyncChanged);
    super.dispose();
  }

  void _onSyncChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return GameScaffold(
      title: '設定',
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: context.s(560)),
          child: ListView(
            padding: EdgeInsets.all(context.s(Sizes.bigGap)),
            children: <Widget>[
              // 付費鎖關閉（v1.0 免費）時不顯示升級/還原卡。
              if (kPaywallEnabled) ...<Widget>[
                _buildUnlockCard(context),
                SizedBox(height: context.s(Sizes.gap)),
              ],
              // 同步功能旗標關閉（v1.0 離線版）時不顯示雲端同步卡。
              if (kSyncFeatureEnabled) ...<Widget>[
                _buildSyncCard(context),
                SizedBox(height: context.s(Sizes.gap)),
              ],
              Card(
                child: ListTile(
                  leading: Icon(
                    Icons.star_rounded,
                    color: const Color(0xFFFFC107),
                    size: context.s(32),
                  ),
                  title: Text(
                    '累積星星',
                    style: TextStyle(fontSize: context.s(20)),
                  ),
                  trailing: Text(
                    '${_store.earnedTotal} ⭐',
                    style: TextStyle(
                      fontSize: context.s(22),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
              SizedBox(height: context.s(Sizes.gap)),
              Card(
                child: SwitchListTile(
                  secondary: Icon(Icons.volume_up_rounded, size: context.s(32)),
                  title: Text(
                    '聲音（語音／音效）',
                    style: TextStyle(fontSize: context.s(20)),
                  ),
                  value: _store.soundEnabled,
                  onChanged: (bool v) =>
                      setState(() => _store.soundEnabled = v),
                ),
              ),
              SizedBox(height: context.s(Sizes.gap)),
              Card(
                child: Column(
                  children: <Widget>[
                    SwitchListTile(
                      secondary: Icon(
                        Icons.music_note_rounded,
                        size: context.s(32),
                      ),
                      title: Text(
                        '背景音樂',
                        style: TextStyle(fontSize: context.s(20)),
                      ),
                      value: _store.musicEnabled,
                      onChanged: (bool v) {
                        setState(() => _store.musicEnabled = v);
                        AudioService.instance.applyMusicSetting();
                      },
                    ),
                    if (_store.musicEnabled)
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          context.s(16),
                          context.s(0),
                          context.s(16),
                          context.s(12),
                        ),
                        child: Row(
                          children: <Widget>[
                            const Icon(
                              Icons.volume_down_rounded,
                              color: Color(0xFF90A4AE),
                            ),
                            Expanded(
                              child: Slider(
                                value: _store.musicVolume,
                                divisions: 10,
                                label: '${(_store.musicVolume * 100).round()}%',
                                onChanged: (double v) {
                                  setState(() => _store.musicVolume = v);
                                  AudioService.instance.applyMusicSetting();
                                },
                              ),
                            ),
                            const Icon(
                              Icons.volume_up_rounded,
                              color: Color(0xFF90A4AE),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              SizedBox(height: context.s(Sizes.gap)),
              Card(
                child: ListTile(
                  leading: Icon(
                    Icons.insights_rounded,
                    size: context.s(32),
                    color: const Color(0xFF42A5F5),
                  ),
                  title: Text(
                    '學習報告',
                    style: TextStyle(fontSize: context.s(20)),
                  ),
                  subtitle: const Text('使用時間、各遊戲表現與常錯處'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const DashboardScreen(),
                    ),
                  ),
                ),
              ),
              SizedBox(height: context.s(Sizes.gap)),
              Card(
                child: ListTile(
                  leading: Icon(
                    Icons.people_rounded,
                    size: context.s(32),
                    color: const Color(0xFF66BB6A),
                  ),
                  title: Text(
                    '孩子檔案',
                    style: TextStyle(fontSize: context.s(20)),
                  ),
                  subtitle: Text(
                    '目前：${_store.activeProfile.emoji} '
                    '${_store.activeProfile.name}',
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const ProfilesScreen(),
                      ),
                    );
                    if (mounted) setState(() {});
                  },
                ),
              ),
              SizedBox(height: context.s(Sizes.gap)),
              Card(
                child: Padding(
                  padding: EdgeInsets.all(context.s(16)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(Icons.timer_rounded, size: context.s(32)),
                          SizedBox(width: context.s(12)),
                          Expanded(
                            child: Text(
                              '休息提醒（分鐘）',
                              style: TextStyle(fontSize: context.s(20)),
                            ),
                          ),
                          Text(
                            _store.screenTimeMinutes == 0
                                ? '關閉'
                                : '${_store.screenTimeMinutes} 分',
                            style: TextStyle(
                              fontSize: context.s(20),
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                      Slider(
                        value: _store.screenTimeMinutes.toDouble(),
                        min: 0,
                        max: 40,
                        divisions: 8,
                        label: _store.screenTimeMinutes == 0
                            ? '關閉'
                            : '${_store.screenTimeMinutes} 分',
                        onChanged: (double v) => setState(
                          () => _store.screenTimeMinutes = v.round(),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              SizedBox(height: context.s(Sizes.bigGap)),
              OutlinedButton.icon(
                onPressed: _confirmClear,
                style: OutlinedButton.styleFrom(
                  minimumSize: Size.fromHeight(context.s(60)),
                  foregroundColor: Colors.red,
                ),
                icon: Icon(Icons.delete_outline_rounded, size: context.s(24)),
                label: Text(
                  '清除所有進度',
                  style: TextStyle(fontSize: context.s(18)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 完整版狀態卡：未解鎖→升級（設定頁已在家長鎖後，直接進付費牆）；已解鎖→顯示 + 還原。
  Widget _buildUnlockCard(BuildContext context) {
    final bool unlocked = EntitlementService.instance.isFullUnlocked;
    if (unlocked) {
      return Card(
        color: const Color(0xFFFFF8E1),
        child: ListTile(
          leading: Icon(
            Icons.verified_rounded,
            color: const Color(0xFFFFB300),
            size: context.s(32),
          ),
          title: Text('完整版已解鎖', style: TextStyle(fontSize: context.s(20))),
          subtitle: const Text('謝謝你的支持 💛'),
          trailing: TextButton(
            onPressed: _restore,
            child: const Text('還原購買'),
          ),
        ),
      );
    }
    return Card(
      color: const Color(0xFFFFF8E1),
      child: ListTile(
        leading: Icon(
          Icons.lock_open_rounded,
          color: const Color(0xFFFFB300),
          size: context.s(32),
        ),
        title: Text('升級完整版', style: TextStyle(fontSize: context.s(20))),
        subtitle: const Text('解鎖全部關卡與完整學習報告'),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () async {
          await Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const PaywallScreen()),
          );
          if (mounted) setState(() {});
        },
      ),
    );
  }

  /// 帳號卡（自家後端：網頁版，以及有設 BACKEND_URL 的 Android）。
  /// 對家長來說只有「登入／登出」：登入後進度自動存到帳號，沒有開關同步這回事。
  Widget _buildAccountCard(BuildContext context) {
    final SyncService sync = SyncService.instance;
    if (!sync.enabled) {
      return Card(
        color: const Color(0xFFE3F2FD),
        child: ListTile(
          leading: Icon(
            Icons.account_circle_rounded,
            color: const Color(0xFF42A5F5),
            size: context.s(32),
          ),
          title: Text('登入帳號', style: TextStyle(fontSize: context.s(20))),
          subtitle: const Text('登入後進度會自動存到帳號，換手機／平板／電腦都能接著玩'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: _enableSync,
        ),
      );
    }
    final String sub = sync.status == SyncStatus.failed
        ? '上次儲存失敗，連上網路後會自動再試'
        : sync.lastSyncAt > 0
        ? '進度會自動存到帳號・上次儲存：${_fmtTime(sync.lastSyncAt)}'
        : '進度會自動存到帳號';
    return Card(
      color: const Color(0xFFE3F2FD),
      child: Column(
        children: <Widget>[
          ListTile(
            leading: Icon(
              Icons.cloud_done_rounded,
              color: const Color(0xFF1E88E5),
              size: context.s(32),
            ),
            title: Text(
              sync.account ?? '已登入',
              style: TextStyle(fontSize: context.s(20)),
            ),
            subtitle: Text(sub),
          ),
          if (_refund != null) _buildRefundRow(context, _refund!),
          Padding(
            padding: EdgeInsets.fromLTRB(
              context.s(16),
              context.s(0),
              context.s(16),
              context.s(8),
            ),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: context.s(12),
              children: <Widget>[
                TextButton(onPressed: _logout, child: const Text('登出')),
                TextButton(
                  onPressed: _deleteAccount,
                  child: const Text(
                    '刪除帳號與雲端資料',
                    style: TextStyle(color: Colors.red),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRefundRow(BuildContext context, RefundInfo r) {
    return ListTile(
      leading: Icon(
        Icons.receipt_long_rounded,
        color: const Color(0xFF1E88E5),
        size: context.s(32),
      ),
      title: Text(
        r.requested ? '退款處理中' : '完整版 NT\$${r.amount}',
        style: TextStyle(fontSize: context.s(18)),
      ),
      subtitle: Text(
        r.requested
            ? '已收到申請，退款完成會寄信通知。\n有問題請來信 $kContactEmail'
            : '退款申請期限：${r.until ?? ''}（含當天）',
      ),
      trailing: r.requested
          ? null
          : TextButton(
              onPressed: _refundBusy ? null : _requestRefund,
              child: const Text('申請退款'),
            ),
    );
  }

  Future<void> _requestRefund() async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('申請退款？'),
        content: Text(
          'NT\$${_refund?.amount ?? ''} 會退回原本付款的信用卡。\n'
          '送出後，完整版會立刻鎖上；孩子的進度和星星會保留。\n'
          '每個帳號只能自助申請一次，送出後無法取消。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('確定退款', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (!(yes ?? false) || !mounted) return;
    setState(() => _refundBusy = true);
    String message = '已收到退款申請，完成後會寄信通知你';
    try {
      await BackendClient.instance.requestRefund();
      await EntitlementService.instance.restore(); // 重新對帳：立刻上鎖
    } on BackendException catch (e) {
      message = e.message;
    } catch (_) {
      message = '連線發生問題，請稍後再試';
    }
    await _loadRefund();
    if (!mounted) return;
    setState(() => _refundBusy = false);
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 登出：先把還沒送出的進度存到帳號，再登出。這台裝置上的進度保留。
  Future<void> _logout() async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('登出帳號？'),
        content: const Text(
          '這台裝置上的進度會保留，但之後玩的不會再存到帳號。\n'
          '重新登入就會接回來。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('登出'),
          ),
        ],
      ),
    );
    if (!(yes ?? false)) return;
    await SyncService.instance.syncNow();
    await SyncService.instance.disable();
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(const SnackBar(content: Text('已登出')));
  }

  /// 雲端同步卡（設定頁已在家長鎖後）：未開啟→開啟並登入；已開啟→帳號 + 立即同步 / 關閉。
  /// 這是 Google Drive 同步（Android、沒接自家後端）的版本；有後端時改顯示帳號卡。
  Widget _buildSyncCard(BuildContext context) {
    if (BackendClient.instance.configured) return _buildAccountCard(context);
    final SyncService sync = SyncService.instance;
    if (!sync.enabled) {
      return Card(
        color: const Color(0xFFE3F2FD),
        child: ListTile(
          leading: Icon(
            Icons.cloud_off_rounded,
            color: const Color(0xFF42A5F5),
            size: context.s(32),
          ),
          title: Text('雲端同步', style: TextStyle(fontSize: context.s(20))),
          subtitle: const Text('換手機 / 平板也能接續進度（用家長 Google 帳號）'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: _enableSync,
        ),
      );
    }
    final String when = sync.lastSyncAt > 0
        ? _fmtTime(sync.lastSyncAt)
        : '尚未同步';
    final String sub = sync.status == SyncStatus.failed
        ? '上次同步失敗，下次連線會自動重試'
        : '${sync.account ?? '已登入'}・上次同步：$when';
    return Card(
      color: const Color(0xFFE3F2FD),
      child: Column(
        children: <Widget>[
          ListTile(
            leading: Icon(
              Icons.cloud_done_rounded,
              color: const Color(0xFF1E88E5),
              size: context.s(32),
            ),
            title: Text('雲端同步已開啟', style: TextStyle(fontSize: context.s(20))),
            subtitle: Text(sub),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(
              context.s(16),
              context.s(0),
              context.s(16),
              context.s(12),
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: sync.status == SyncStatus.syncing
                        ? null
                        : _syncNow,
                    icon: const Icon(Icons.sync_rounded),
                    label: const Text('立即同步'),
                  ),
                ),
                SizedBox(width: context.s(12)),
                TextButton(
                  onPressed: _disableSync,
                  child: const Text('關閉同步'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _enableSync() async {
    final bool ok = await SyncService.instance.enable();
    if (ok) await _loadRefund();
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(
            !ok
                ? '目前無法登入，請稍後再試'
                : BackendClient.instance.configured
                ? '已登入，進度會自動存到帳號 ☁️'
                : '雲端同步已開啟 ☁️',
          ),
        ),
      );
  }

  Future<void> _syncNow() async {
    await SyncService.instance.syncNow();
    if (!mounted) return;
    setState(() {});
    final bool ok = SyncService.instance.status == SyncStatus.ok;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(content: Text(ok ? '同步完成 ✅' : '同步失敗，請檢查網路')),
      );
  }

  /// 關閉同步：讓家長選「保留雲端備份」或「同時刪除雲端備份」
  /// （隱私政策承諾可在 App 內刪除已同步的進度）。
  Future<void> _disableSync() async {
    final bool? wipe = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('關閉雲端同步？'),
        content: const Text(
          '本機進度會保留。\n'
          '雲端備份可以留著（換裝置還能取回），也可以一併刪除。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('保留雲端備份'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('刪除雲端備份', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (wipe == null) return; // 取消
    final bool wiped =
        await SyncService.instance.disable(alsoWipeCloud: wipe);
    if (!mounted) return;
    setState(() {});
    if (wipe) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text(
              wiped ? '已關閉同步並刪除雲端備份 🗑️' : '已關閉同步，但雲端備份刪除失敗，請連網後再試一次',
            ),
          ),
        );
    }
  }

  /// 刪除帳號：後端上的帳號、雲端進度、解鎖權益全部刪除（無法復原）；本機進度保留。
  Future<void> _deleteAccount() async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('刪除帳號？'),
        content: Text(
          '帳號、雲端上的進度備份都會永久刪除，無法復原。\n'
          '用這個帳號在網頁買的完整版也會一併失效。\n'
          '${(_refund != null && !_refund!.requested) ? '要退款的話，請先按「申請退款」再刪除帳號。\n' : ''}'
          '這台裝置上的進度會保留。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('永久刪除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (!(yes ?? false)) return;
    bool ok = true;
    try {
      await BackendClient.instance.deleteAccount();
    } catch (_) {
      ok = false;
    }
    if (ok) {
      await SyncService.instance.disable();
      await EntitlementService.instance.restore(); // 權益跟著帳號走：重新對帳
    }
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(content: Text(ok ? '帳號已刪除' : '刪除失敗，請連網後再試一次')),
      );
  }

  static String _fmtTime(int epochMs) {
    final DateTime t = DateTime.fromMillisecondsSinceEpoch(epochMs);
    final String mo = t.month.toString().padLeft(2, '0');
    final String d = t.day.toString().padLeft(2, '0');
    final String h = t.hour.toString().padLeft(2, '0');
    final String mi = t.minute.toString().padLeft(2, '0');
    return '$mo/$d $h:$mi';
  }

  Future<void> _restore() async {
    final bool ok = await EntitlementService.instance.restore();
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(content: Text(ok ? '已還原你的購買 ✅' : '目前沒有可還原的購買')),
      );
  }

  Future<void> _confirmClear() async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('清除所有進度？'),
        content: Text(
          SyncService.instance.enabled
              ? '星星紀錄會全部歸零，無法復原。\n雲端備份也會同步更新成清除後的狀態。'
              : '星星紀錄會全部歸零，無法復原。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('確定清除', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    if (yes ?? false) {
      await _store.clearProgress();
      // 把清除後的本機狀態「整包覆蓋」上雲，否則下次同步雲端舊快照會把進度復活。
      await SyncService.instance.pushLocalReplace();
      if (mounted) setState(() {});
    }
  }
}
