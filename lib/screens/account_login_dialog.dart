import 'package:flutter/material.dart';

import '../core/backend/backend_client.dart';
import '../core/responsive.dart';

/// 家長帳號登入／註冊對話框（進到這裡前已通過 parent gate）。
///
/// 三種方式：Google 帳號、Email＋密碼登入、Email 註冊（要輸入寄到信箱的驗證碼）。
/// 回傳 true＝已登入。
///
/// [onGoogle]：按下「使用 Google 帳號繼續」時執行，回傳是否登入成功。
///   - Android：跳帳號選擇 → 拿 ID token → 換本站 session。
///   - 網頁：整頁導去 Google（不會回來，登入完由後端導回首頁）。
Future<bool> showAccountLoginDialog(
  BuildContext context, {
  required BackendClient client,
  required Future<bool> Function() onGoogle,
}) async {
  final bool? ok = await showDialog<bool>(
    context: context,
    builder: (BuildContext context) =>
        _AccountLoginDialog(client: client, onGoogle: onGoogle),
  );
  return ok ?? false;
}

enum _Mode { login, register, registerCode, forgot, forgotCode }

class _AccountLoginDialog extends StatefulWidget {
  const _AccountLoginDialog({required this.client, required this.onGoogle});

  final BackendClient client;
  final Future<bool> Function() onGoogle;

  @override
  State<_AccountLoginDialog> createState() => _AccountLoginDialogState();
}

class _AccountLoginDialogState extends State<_AccountLoginDialog> {
  final TextEditingController _email = TextEditingController();
  final TextEditingController _password = TextEditingController();
  final TextEditingController _code = TextEditingController();

  _Mode _mode = _Mode.login;
  bool _busy = false;
  String? _error;
  String? _info;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    _code.dispose();
    super.dispose();
  }

  void _switch(_Mode m) => setState(() {
    _mode = m;
    _error = null;
    _info = null;
    _code.clear();
    if (m == _Mode.login || m == _Mode.register) _password.clear();
  });

  /// 執行一個會打後端的動作：轉圈、把後端的中文錯誤訊息顯示出來。
  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on BackendException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = '連線失敗，請檢查網路後再試');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String get _mail => _email.text.trim();

  Future<void> _submit() => _run(() async {
    switch (_mode) {
      case _Mode.login:
        await widget.client.login(_mail, _password.text);
        if (mounted) Navigator.of(context).pop(true);
      case _Mode.register:
        final ({int minutes, String? devCode}) r = await widget.client
            .emailStart(_mail, _password.text);
        if (mounted) {
          setState(() {
            _mode = _Mode.registerCode;
            _info = r.devCode != null
                ? '【本機測試】沒有真的寄信，驗證碼是 ${r.devCode}'
                : '驗證碼已寄到 $_mail，請在 ${r.minutes} 分鐘內輸入';
          });
        }
      case _Mode.registerCode:
        await widget.client.emailVerify(_mail, _code.text.trim());
        if (mounted) Navigator.of(context).pop(true);
      case _Mode.forgot:
        final String? devCode = await widget.client.forgot(_mail);
        if (mounted) {
          setState(() {
            _mode = _Mode.forgotCode;
            _password.clear();
            _info = devCode != null
                ? '【本機測試】沒有真的寄信，驗證碼是 $devCode'
                : '若這個 Email 有帳號，驗證碼已寄出';
          });
        }
      case _Mode.forgotCode:
        await widget.client.resetPassword(_mail, _code.text.trim(), _password.text);
        if (mounted) Navigator.of(context).pop(true);
    }
  });

  Future<void> _google() => _run(() async {
    final bool ok = await widget.onGoogle();
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
    } else {
      setState(() => _error = 'Google 登入沒有完成，請再試一次');
    }
  });

  @override
  Widget build(BuildContext context) {
    final bool codeStep =
        _mode == _Mode.registerCode || _mode == _Mode.forgotCode;
    final bool showEmail = !codeStep;
    final bool showPassword =
        _mode == _Mode.login || _mode == _Mode.register || _mode == _Mode.forgotCode;
    final String title = switch (_mode) {
      _Mode.login => '家長帳號登入',
      _Mode.register => '註冊家長帳號',
      _Mode.registerCode => '輸入驗證碼',
      _Mode.forgot => '忘記密碼',
      _Mode.forgotCode => '重設密碼',
    };
    final String action = switch (_mode) {
      _Mode.login => '登入',
      _Mode.register => '寄送驗證碼',
      _Mode.registerCode => '完成註冊',
      _Mode.forgot => '寄送驗證碼',
      _Mode.forgotCode => '重設密碼並登入',
    };
    final TextStyle fieldStyle = TextStyle(fontSize: context.s(18));
    final SizedBox gap = SizedBox(height: context.s(12));

    return AlertDialog(
      title: Text(title, style: TextStyle(fontSize: context.s(22))),
      content: SizedBox(
        width: context.s(440),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (_mode == _Mode.login || _mode == _Mode.register) ...<Widget>[
                OutlinedButton.icon(
                  key: const ValueKey<String>('login-google'),
                  onPressed: _busy ? null : _google,
                  style: OutlinedButton.styleFrom(
                    minimumSize: Size.fromHeight(context.s(52)),
                  ),
                  icon: Icon(Icons.account_circle_rounded, size: context.s(24)),
                  label: Text('使用 Google 帳號繼續', style: fieldStyle),
                ),
                gap,
                Text(
                  '或使用 Email',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: context.s(14),
                    color: Colors.black54,
                  ),
                ),
                gap,
              ],
              if (_info != null) ...<Widget>[
                Text(_info!, style: TextStyle(fontSize: context.s(15))),
                gap,
              ],
              if (showEmail) ...<Widget>[
                TextField(
                  key: const ValueKey<String>('login-email'),
                  controller: _email,
                  enabled: !_busy,
                  keyboardType: TextInputType.emailAddress,
                  autocorrect: false,
                  style: fieldStyle,
                  decoration: const InputDecoration(labelText: 'Email'),
                ),
                gap,
              ],
              if (codeStep) ...<Widget>[
                TextField(
                  key: const ValueKey<String>('login-code'),
                  controller: _code,
                  enabled: !_busy,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  style: fieldStyle,
                  decoration: const InputDecoration(
                    labelText: '6 位數驗證碼',
                    counterText: '',
                  ),
                ),
                gap,
              ],
              if (showPassword) ...<Widget>[
                TextField(
                  key: const ValueKey<String>('login-password'),
                  controller: _password,
                  enabled: !_busy,
                  obscureText: true,
                  style: fieldStyle,
                  onSubmitted: (_) => _busy ? null : _submit(),
                  decoration: InputDecoration(
                    labelText: _mode == _Mode.forgotCode
                        ? '新密碼（至少 8 個字元）'
                        : _mode == _Mode.register
                        ? '設定密碼（至少 8 個字元）'
                        : '密碼',
                  ),
                ),
                gap,
              ],
              if (_error != null) ...<Widget>[
                Text(
                  _error!,
                  key: const ValueKey<String>('login-error'),
                  style: TextStyle(fontSize: context.s(15), color: Colors.red),
                ),
                gap,
              ],
              ElevatedButton(
                key: const ValueKey<String>('login-submit'),
                onPressed: _busy ? null : _submit,
                style: ElevatedButton.styleFrom(
                  minimumSize: Size.fromHeight(context.s(52)),
                ),
                child: _busy
                    ? SizedBox(
                        width: context.s(22),
                        height: context.s(22),
                        child: const CircularProgressIndicator(strokeWidth: 3),
                      )
                    : Text(action, style: fieldStyle),
              ),
              Wrap(
                alignment: WrapAlignment.center,
                children: <Widget>[
                  if (_mode == _Mode.login) ...<Widget>[
                    TextButton(
                      key: const ValueKey<String>('login-to-register'),
                      onPressed: _busy ? null : () => _switch(_Mode.register),
                      child: const Text('還沒有帳號？註冊'),
                    ),
                    TextButton(
                      onPressed: _busy ? null : () => _switch(_Mode.forgot),
                      child: const Text('忘記密碼'),
                    ),
                  ] else
                    TextButton(
                      onPressed: _busy ? null : () => _switch(_Mode.login),
                      child: const Text('返回登入'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
      ],
    );
  }
}
