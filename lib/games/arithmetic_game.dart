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
  _Q(this.a, this.b, this.add, this.answer, this.options);
  final int a;
  final int b;
  final bool add;
  final int answer;
  final List<int> options;
  String get text => '$a ${add ? '＋' : '－'} $b ＝';
}

/// 加減法（4-5 / 5-6 資優）：顯示算式，從 4 個數字選出答案。隨機加減、[maxValue] 以內。
class ArithmeticGame extends StatefulWidget {
  const ArithmeticGame({
    super.key,
    required this.gameId,
    required this.title,
    this.maxValue = 20,
    this.rounds = 10,
  });

  final String gameId;
  final String title;
  final int maxValue;
  final int rounds;

  @override
  State<ArithmeticGame> createState() => _ArithmeticGameState();
}

class _ArithmeticGameState extends State<ArithmeticGame> {
  final Random _rng = Random();
  late _Q _q;
  late _Q _nextQ; // 先出好下一題，語音才能提早下載
  int _i = 0;
  bool _lock = true; // 一進關就鎖住（連念關卡名稱的時間也算），題目念完才開放作答
  bool _success = false;
  int _mistakes = 0;
  late int _maxValue; // 適性難度後的實際上限

  final Map<int, int> _wrong = <int, int>{};

  /// 本題累計答錯次數；達 3 次就輕輕高亮正解，避免孩子卡住。
  int get _wrongCount => _wrong.values.fold<int>(0, (int a, int b) => a + b);

  @override
  void initState() {
    super.initState();
    // 適性難度：簡單 10、一般 20、挑戰 30（不超過題目設定上限的 1.5 倍）。
    final int level = ProgressStore.instance.levelFor(widget.gameId);
    _maxValue = level == 0
        ? 10
        : (level == 1 ? widget.maxValue : widget.maxValue + 10);
    _q = _gen();
    _nextQ = _gen();
    WidgetsBinding.instance.addPostFrameCallback((_) => _readQuestion());
  }

  @override
  void dispose() {
    AudioService.instance.stop();
    super.dispose();
  }

  /// 逐字把算式念出來：「七 加 五 等於多少？」（小小孩看不懂數字，要用聽的）。
  /// 用固定間隔依序播放，避免 onPlayerComplete 被前一段的停止事件誤觸發。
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
    // 三段念法：「47」＋「加25」＋「等於多少？」。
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
    await a.speakPaced(_q.add ? '加' : '減', const Duration(milliseconds: 650));
    if (!mounted) return;
    await a.speakPaced('${_q.b}', const Duration(milliseconds: 850));
    if (!mounted) return;
    // 最後一句留尾巴，等念完
    await a.speakPaced('等於多少？', const Duration(milliseconds: 950));
    if (mounted) setState(() => _lock = false); // 念完才開放作答
  }

  /// 一題要念的三段語音。
  List<String> _parts(_Q q) => <String>[
    '算式:${q.a}',
    '算式:${q.add ? '加' : '減'}${q.b}',
    '算式:等於多少？',
  ];

  void _advance() {
    _q = _nextQ;
    _nextQ = _gen();
  }

  _Q _gen() {
    final bool add = _rng.nextBool();
    int a;
    int b;
    int ans;
    if (add) {
      a = 1 + _rng.nextInt(_maxValue - 1);
      b = 1 + _rng.nextInt(_maxValue - a);
      ans = a + b;
    } else {
      a = 1 + _rng.nextInt(_maxValue);
      b = 1 + _rng.nextInt(a);
      ans = a - b;
    }
    final Set<int> opts = <int>{ans};
    while (opts.length < 4) {
      final int d = ans + _rng.nextInt(7) - 3;
      if (d >= 0 && d <= _maxValue) opts.add(d);
    }
    return _Q(a, b, add, ans, opts.toList()..shuffle(_rng));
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
          // 選項在窄畫面會折成兩排，總高可能超過可用高度 → 整塊等比縮、免捲動。
          FitBox(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // FittedBox：兩位數算式在小螢幕也不會溢出（黃黑警示線）。
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    '${_q.text} ?',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: context.s(56),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                SizedBox(height: context.s(Sizes.bigGap)),
                // 念題中（_lock 但尚未答對）淡化選項，提示「先聽完」。
                AnimatedOpacity(
                  opacity: (_lock && !_success) ? 0.4 : 1.0,
                  duration: const Duration(milliseconds: 200),
                  child: balancedTileRows(
                    context,
                    List<Widget>.generate(_q.options.length, (
                      int idx,
                    ) {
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

class _NumTile extends StatelessWidget {
  const _NumTile({
    required this.value,
    required this.onTap,
    required this.highlight,
    this.hint = false,
  });

  final int value;
  final VoidCallback onTap;
  final bool highlight; // 答對：綠色
  final bool hint; // 答錯多次：琥珀色輕提示正解

  @override
  Widget build(BuildContext context) {
    return TapArea(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        width: context.s(120),
        height: context.s(120),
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
              fontSize: context.s(52),
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
      ),
    );
  }
}
