// 本機 QA 用：在真實瀏覽器裡自動玩每一關，記錄語音起訖、點擊與版面錯誤。不進正式版。
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:kids_learn_app/content/registry.dart';
import 'package:kids_learn_app/core/audio_service.dart';
import 'package:kids_learn_app/core/progress_store.dart';
import 'package:kids_learn_app/core/theme.dart';
import 'package:kids_learn_app/core/widgets/game_scaffold.dart';
import 'package:kids_learn_app/models/game_def.dart';

@JS('qaLog')
external void _qaLog(String type, String data);
@JS('qaQuiet')
external double _qaQuiet(); // 已經安靜多少毫秒（不算背景音樂）
@JS('qaStep')
external int get _qaStep;
void log(String type, [Map<String, Object?> d = const <String, Object?>{}]) =>
    _qaLog(type, jsonEncode(d));

final GlobalKey<NavigatorState> nav = GlobalKey<NavigatorState>();
final Random rng = Random();
final Map<String, String> q = Uri.base.queryParameters;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final FlutterExceptionHandler? old = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails e) {
    log('error', <String, Object?>{
      'msg': e.exceptionAsString().split('\n').first,
      'where': RegExp(r'lib/[\w/]+\.dart:\d+').firstMatch(e.toString())?.group(0),
    });
    old?.call(e);
  };
  await ProgressStore.instance.init();
  await AudioService.instance.init();
  runApp(const _App());
}

class _App extends StatelessWidget {
  const _App();
  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorKey: nav,
    debugShowCheckedModeBanner: false,
    theme: buildTheme(),
    builder: (BuildContext c, Widget? child) => Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => AudioService.instance.onFirstUserGesture(),
      child: child!,
    ),
    home: Scaffold(
      body: Center(
        child: FilledButton(
          onPressed: run,
          child: const Text('開始自動試玩', style: TextStyle(fontSize: 48)),
        ),
      ),
    ),
  );
}

Future<void> ms(int n) => Future<void>.delayed(Duration(milliseconds: n));

Future<void> run() async {
  final int limit = int.parse(q['sec'] ?? '60');
  final bool fast = q['mode'] == 'fast';
  final int level = int.parse(q['level'] ?? '1');
  final List<String>? only = q['g']?.split(',');
  final int from = int.parse(q['from'] ?? '0');
  await ms(1500);
  for (int i = from; i < gameRegistry.length; i++) {
    final GameDef g = gameRegistry[i];
    if (only != null && !only.contains(g.id)) continue;
    for (int k = 0; k < 8 && ProgressStore.instance.levelFor(g.id) != level; k++) {
      await ProgressStore.instance.recordOutcome(
        g.id,
        ProgressStore.instance.levelFor(g.id) < level ? 0 : 9,
      );
    }
    log('game', <String, Object?>{'i': i, 'id': g.id, 'title': g.title,
      'level': ProgressStore.instance.levelFor(g.id), 'fast': fast});
    AudioService.instance.speak(g.title);
    unawaited(nav.currentState!.push(MaterialPageRoute<void>(builder: g.builder)));
    if (q['mode'] == 'show') {
      // 截圖模式：停在這一關，等外面把 qaStep 加一才換下一關
      final int now = _qaStep;
      while (_qaStep == now) {
        await ms(100);
      }
      nav.currentState!.popUntil((Route<void> r) => r.isFirst);
      await ms(500);
      continue;
    }
    final Stopwatch sw = Stopwatch()..start();
    bool finished = false;
    await ms(fast ? 350 : 1200);
    while (sw.elapsed.inSeconds < limit) {
      if (!fast) {
        await ms(700); // 點完先等一下，讓語音有時間開始
        for (int k = 0; k < 120 && _qaQuiet() < 700; k++) {
          await ms(100);
        }
      } else {
        await ms(120 + rng.nextInt(500));
      }
      if (find<Dialog>().isNotEmpty || find<AlertDialog>().isNotEmpty) {
        log('dialog');
        await ms(fast ? 500 : 5000);
        finished = true;
        break;
      }
      await act();
    }
    log('exit', <String, Object?>{'finished': finished, 'sec': sw.elapsed.inSeconds});
    nav.currentState!.popUntil((Route<void> r) => r.isFirst);
    await ms(2500); // 退出後還有聲音就是 bug
    log('left');
  }
  log('done');
}

List<Element> find<T extends Widget>([Element? root]) {
  final List<Element> out = <Element>[];
  void walk(Element e) {
    if (e.widget is T) out.add(e);
    if (e.widget is Offstage && (e.widget as Offstage).offstage) return;
    e.visitChildren(walk);
  }
  (root ?? WidgetsBinding.instance.rootElement!).visitChildren(walk);
  return out;
}

Offset? center(Element e) {
  final RenderObject? r = e.renderObject;
  if (r is! RenderBox || !r.hasSize || !r.attached || r.size.isEmpty) return null;
  final Offset c = r.localToGlobal(r.size.center(Offset.zero));
  final Size s = MediaQuery.sizeOf(nav.currentContext!);
  if (!(Offset.zero & s).contains(c)) {
    log('offscreen', <String, Object?>{'w': e.widget.runtimeType.toString(), 'x': c.dx, 'y': c.dy});
    return null;
  }
  return c;
}

/// 取得遊戲內容區（不含頂列的返回、重播）。
Element? area() {
  final List<Element> s = find<GameScaffold>();
  if (s.isEmpty) return null;
  final Widget child = (s.last.widget as GameScaffold).child;
  Element? hit;
  void walk(Element e) {
    if (identical(e.widget, child)) hit = e;
    if (hit == null) e.visitChildren(walk);
  }
  s.last.visitChildren(walk);
  return hit;
}

final Map<String, int> tried = <String, int>{};
int ptr = 100;

void send(PointerEvent e) => WidgetsBinding.instance.handlePointerEvent(e);

Future<void> act() async {
  final Element? a = area();
  if (a == null) return;
  final List<Element> drags = find<Draggable<Object>>(a)
      .where((Element e) => (e.widget as Draggable<Object>).maxSimultaneousDrags != 0)
      .toList();
  final List<Element> targets = find<DragTarget<Object>>(a);
  if (drags.isNotEmpty && targets.isNotEmpty) {
    final Offset? p = center(drags[rng.nextInt(drags.length)]);
    final Offset? t = center(targets[rng.nextInt(targets.length)]);
    if (p == null || t == null) return;
    final int id = ptr++;
    log('drag');
    send(PointerDownEvent(pointer: id, position: p));
    for (int k = 1; k <= 8; k++) {
      await ms(16);
      send(PointerMoveEvent(pointer: id, position: Offset.lerp(p, t, k / 8)!, delta: (t - p) / 8));
    }
    await ms(30);
    send(PointerUpEvent(pointer: id, position: t));
    return;
  }
  final List<Offset> ps = <Offset>[
    for (final Element e in find<GestureDetector>(a))
      if ((e.widget as GestureDetector).onTap != null) ?center(e),
  ];
  if (ps.isEmpty) return;
  // 先點比較少點過的位置，像小孩一個一個試。
  ps.shuffle(rng);
  String key(Offset o) => '${o.dx.round()},${o.dy.round()}';
  ps.sort((Offset x, Offset y) => (tried[key(x)] ?? 0).compareTo(tried[key(y)] ?? 0));
  final Offset p = ps.first;
  tried[key(p)] = (tried[key(p)] ?? 0) + 1;
  final int id = ptr++;
  log('tap', <String, Object?>{'x': p.dx.round(), 'y': p.dy.round()});
  send(PointerDownEvent(pointer: id, position: p));
  await ms(30);
  send(PointerUpEvent(pointer: id, position: p));
}
