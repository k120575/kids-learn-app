import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../core/audio_service.dart';
import '../core/game_complete.dart';
import '../core/progress_store.dart';
import '../core/responsive.dart';
import '../core/theme.dart';
import '../core/widgets/celebration.dart';
import '../core/widgets/fit_box.dart';
import '../core/widgets/game_scaffold.dart';
import '../core/widgets/shaker.dart';
import '../core/widgets/tap_area.dart';

class _Q {
  _Q(this.a, this.b, this.answer, this.options);
  final int a; // 幾組
  final int b; // 每組幾個
  final int answer;
  final List<int> options;
}

/// 乘法魔法（5-6）：把乘法當成「幾組、每組幾個」。畫出 a 排 × b 個的星星陣列，
/// 念「a 乘 b 等於多少？」，從 4 個答案中選出乘積。
/// 適性難度：簡單用 2/5/10 的倍數、一般到 ×5、挑戰到 ×9。
class MultiplicationGame extends StatefulWidget {
  const MultiplicationGame({
    super.key,
    required this.gameId,
    required this.title,
    this.rounds = 10,
  });

  final String gameId;
  final String title;
  final int rounds;

  @override
  State<MultiplicationGame> createState() => _MultiplicationGameState();
}

class _MultiplicationGameState extends State<MultiplicationGame> {
  final Random _rng = Random();
  late _Q _q;
  late _Q _nextQ; // 先出好下一題，語音才能提早下載
  int _i = 0;
  bool _lock = true; // 一進關就鎖住（連念關卡名稱的時間也算），題目念完才開放作答
  bool _success = false;
  int _mistakes = 0;
  late int _level;

  final Map<int, int> _wrong = <int, int>{};

  int get _wrongCount => _wrong.values.fold<int>(0, (int a, int b) => a + b);

  @override
  void initState() {
    super.initState();
    _level = ProgressStore.instance.levelFor(widget.gameId);
    _q = _gen();
    _nextQ = _gen();
    WidgetsBinding.instance.addPostFrameCallback((_) => _readQuestion());
  }

  @override
  void dispose() {
    AudioService.instance.stop();
    super.dispose();
  }

  /// 逐字念算式：「三 乘以 五 等於多少？」（沿用加減法的分段念法）。
  Future<void> _readQuestion() async {
    final AudioService a = AudioService.instance;
    // 要在等待之前就鎖：否則關卡名稱還在念時就能點答案，跟後面的念題互相打斷。
    setState(() => _lock = true);
    // 趁關卡名稱還在念就開始下載整題語音；全部到齊才念，避免只念到半題。
    final Future<bool> loading = a.preloadVoices(_parts(_q));
    await a.waitUntilVoiceIdle(); // 先讓關卡名稱念完，再開始念算式
    final bool ready = await loading;
    if (!mounted) return; // 等待時若已離開關卡，別再念題（避免退出後仍念到結束）
    if (!ready) {
      // 網路不通：整題不念（畫面上有算式），開放作答；按喇叭可以再試一次。
      setState(() => _lock = false);
      return;
    }
    unawaited(a.preloadVoices(_parts(_nextQ))); // 先備好下一題
    // 三段念法：「7」＋「乘以8」＋「等於多少？」。
    // 片段是從完整句子的錄音切下來的，接起來比舊的四段自然；音檔還沒錄到就退回舊念法。
    final List<String> parts = _parts(_q);
    if (parts.every(a.hasVoice)) {
      await a.speakPaced(parts[0], const Duration(milliseconds: 500));
      if (!mounted) return;
      await a.speakPaced(parts[1], const Duration(milliseconds: 600));
      if (!mounted) return;
      await a.speakPaced(parts[2], const Duration(milliseconds: 950));
      if (mounted) setState(() => _lock = false);
      return;
    }
    // speakPaced：App 用固定間隔；網頁版等每段實際念完（見 AudioService.speakPaced）。
    await a.speakPaced('${_q.a}', const Duration(milliseconds: 850));
    if (!mounted) return;
    await a.speakPaced('乘以', const Duration(milliseconds: 700));
    if (!mounted) return;
    await a.speakPaced('${_q.b}', const Duration(milliseconds: 850));
    if (!mounted) return;
    await a.speakPaced('等於多少？', const Duration(milliseconds: 950));
    if (mounted) setState(() => _lock = false);
  }

  /// 一題要念的三段語音。
  List<String> _parts(_Q q) => <String>[
    '算式:${q.a}',
    '算式:乘以${q.b}',
    '算式:等於多少？',
  ];

  void _advance() {
    _q = _nextQ;
    _nextQ = _gen();
  }

  _Q _gen() {
    int a;
    int b;
    if (_level == 0) {
      // 簡單：每組是 2、5 或 10 個（最好數的倍數），1~5 組。
      b = <int>[2, 5, 10][_rng.nextInt(3)];
      a = 1 + _rng.nextInt(5);
    } else if (_level == 1) {
      a = 1 + _rng.nextInt(5);
      b = 2 + _rng.nextInt(4); // 2~5
    } else {
      a = 2 + _rng.nextInt(8); // 2~9
      b = 2 + _rng.nextInt(8);
    }
    final int ans = a * b;
    final Set<int> opts = <int>{ans};
    while (opts.length < 4) {
      // 干擾項：鄰近的乘積（±1 組 / ±1 個 / ±b），避免太離譜。
      final List<int> cands = <int>[
        (a + 1) * b,
        (a - 1) * b,
        a * (b + 1),
        a * (b - 1),
        ans + b,
        ans - b,
      ];
      final int d = cands[_rng.nextInt(cands.length)];
      if (d > 0 && d != ans) opts.add(d);
      if (opts.length < 4 && _rng.nextBool()) {
        final int r = ans + _rng.nextInt(7) - 3;
        if (r > 0) opts.add(r);
      }
    }
    return _Q(a, b, ans, opts.toList()..shuffle(_rng));
  }

  Future<void> _onTap(int value, int idx) async {
    if (_lock) return;
    if (value == _q.answer) {
      setState(() {
        _lock = true;
        _success = true;
      });
      AudioService.instance.correct();
      await Future<void>.delayed(const Duration(milliseconds: 850));
      if (!mounted) return;
      if (_i < widget.rounds - 1) {
        setState(() {
          _i++;
          _advance();
          _success = false; // _lock 維持鎖住，由 _readQuestion 念完後解開
          _wrong.clear();
        });
        _readQuestion();
      } else {
        final bool again = await finishGame(
          context,
          widget.gameId,
          mistakes: _mistakes,
        );
        if (!mounted) return;
        if (again) {
          setState(() {
            _i = 0;
            _mistakes = 0;
            _advance();
            _success = false;
            _wrong.clear();
          });
          _readQuestion();
        } else {
          Navigator.of(context).maybePop();
        }
      }
    } else {
      AudioService.instance.wrong();
      _mistakes++;
      setState(() => _wrong[idx] = (_wrong[idx] ?? 0) + 1);
    }
  }

  @override
  Widget build(BuildContext context) {
    return GameScaffold(
      title: widget.title,
      current: _i,
      total: widget.rounds,
      // 念題中／答對轉場中不重念，避免兩輪念題疊在一起。
      onReplay: () {
        if (!_lock) _readQuestion();
      },
      child: Stack(
        children: <Widget>[
          // 星星陣列＋算式＋選項總高會超過手機橫向可用高度（大題目在平板也會），
          // 整塊包 FitBox 等比縮到放得下、免捲動。
          FitBox(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // 視覺化「a 組、每組 b 個」星星陣列（格子太多時改用文字，避免縮到看不清）
                if (_q.a * _q.b <= 30)
                  _ArrayView(rows: _q.a, cols: _q.b)
                else
                  Text(
                    '${_q.a} 組，每組 ${_q.b} 個',
                    style: TextStyle(
                      fontSize: context.s(22),
                      color: const Color(0xFF8E24AA),
                    ),
                  ),
                SizedBox(height: context.s(Sizes.gap)),
                Text(
                  '${_q.a} × ${_q.b} ＝ ?',
                  style: TextStyle(
                    fontSize: context.s(48),
                    fontWeight: FontWeight.bold,
                  ),
                ),
                SizedBox(height: context.s(Sizes.bigGap)),
                AnimatedOpacity(
                  opacity: (_lock && !_success) ? 0.4 : 1.0,
                  duration: const Duration(milliseconds: 200),
                  child: balancedTileRows(
                    context,
                    List<Widget>.generate(_q.options.length, (int idx) {
                      final int v = _q.options[idx];
                      final bool win = _success && v == _q.answer;
                      return Shaker(
                        trigger: _wrong[idx] ?? 0,
                        child: _NumTile(
                          value: v,
                          highlight: win,
                          hint: !win && v == _q.answer && _wrongCount >= 3,
                          onTap: () => _onTap(v, idx),
                        ),
                      );
                    }),
                  ),
                ),
              ],
            ),
          ),
          if (_success) const Positioned.fill(child: Celebration()),
        ],
      ),
    );
  }
}

/// 把乘法畫成「rows 排，每排 cols 顆」星星，幫助理解乘法＝重複相加。
class _ArrayView extends StatelessWidget {
  const _ArrayView({required this.rows, required this.cols});
  final int rows;
  final int cols;

  @override
  Widget build(BuildContext context) {
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: List<Widget>.generate(rows, (int r) {
          return Padding(
            padding: EdgeInsets.symmetric(vertical: context.s(2)),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: List<Widget>.generate(cols, (int c) {
                return Padding(
                  padding: EdgeInsets.symmetric(horizontal: context.s(2)),
                  child: Text('⭐', style: TextStyle(fontSize: context.s(26))),
                );
              }),
            ),
          );
        }),
      ),
    );
  }
}

class _NumTile extends StatelessWidget {
  const _NumTile({
    required this.value,
    required this.onTap,
    required this.highlight,
    this.hint = false,
  });

  final int value;
  final VoidCallback onTap;
  final bool highlight;
  final bool hint;

  @override
  Widget build(BuildContext context) {
    return TapArea(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        width: context.s(110),
        height: context.s(110),
        decoration: BoxDecoration(
          color: highlight
              ? const Color(0xFFC8E6C9)
              : (hint ? const Color(0xFFFFF8E1) : Colors.white),
          borderRadius: BorderRadius.circular(Sizes.radius),
          border: Border.all(
            color: highlight
                ? const Color(0xFF4CAF50)
                : (hint ? const Color(0xFFFFC107) : Colors.grey.shade300),
            width: highlight ? 6 : (hint ? 5 : 3),
          ),
        ),
        child: Center(
          child: Text(
            '$value',
            style: TextStyle(
              fontSize: context.s(48),
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
      ),
    );
  }
}
