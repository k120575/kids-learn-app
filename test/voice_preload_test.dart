import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kids_learn_app/core/audio_service.dart';
import 'package:kids_learn_app/core/progress_store.dart';
import 'package:kids_learn_app/games/arithmetic_game.dart';
import 'package:kids_learn_app/games/jigsaw_game.dart';

/// 算式是三段語音接起來念的；少載到一段就會只念「等於多少」。
void main() {
  // 要在 testWidgets 裡面才第一次取用 AudioService：一建立就會呼叫音訊外掛，
  // 在一般 test() 裡會因為沒有外掛而丟例外。
  AudioService audio() => AudioService.instance;

  setUp(() async {
    await ProgressStore.instance.init();
    ProgressStore.instance.soundEnabled = true;
  });
  tearDown(() {
    audio().debugVoiceFetcher = null;
    ProgressStore.instance.soundEnabled = false;
  });

  testWidgets('下載失敗會自動重試，成功後不重複下載', (WidgetTester tester) async {
    final Map<String, int> calls = <String, int>{};
    audio().debugVoiceFetcher = (String f) async {
      calls[f] = (calls[f] ?? 0) + 1;
      if (calls[f] == 1) throw Exception('網路斷一下');
    };
    const List<String> parts = <String>['算式:7', '算式:加8', '算式:等於多少？'];
    expect(await audio().preloadVoices(parts), isTrue);
    expect(calls.length, 3);
    expect(calls.values, everyElement(2));
    expect(await audio().preloadVoices(parts), isTrue);
    expect(calls.values, everyElement(2));
  });

  testWidgets('一直失敗就回報 false', (WidgetTester tester) async {
    int n = 0;
    audio().debugVoiceFetcher = (String f) async {
      n++;
      throw Exception('沒網路');
    };
    expect(await audio().preloadVoices(<String>['算式:9']), isFalse);
    expect(n, 3);
  });

  testWidgets('沒網路時不會永遠鎖住答案', (WidgetTester tester) async {
    audio().debugVoiceFetcher = (String f) async => throw Exception('沒網路');
    await tester.pumpWidget(
      const MaterialApp(
        home: ArithmeticGame(gameId: 'preload_add', title: '加減法'),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity).first).opacity,
      1.0,
    );
  });

  testWidgets('拼圖每一格的底紋都不同', (WidgetTester tester) async {
    for (int k = 0; k < 10; k++) {
      await tester.pumpWidget(
        MaterialApp(
          home: JigsawGame(
            key: ValueKey<int>(k),
            gameId: 'jig',
            title: '拼圖高手',
            minPieces: 16,
            maxPieces: 25,
          ),
        ),
      );
      final JigsawPatternPainter p = tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((CustomPaint c) => c.painter)
          .whereType<JigsawPatternPainter>()
          .first;
      expect(p.motifs.length, p.rows * p.cols);
      expect(p.motifs.toSet().length, p.motifs.length);
      await tester.pump(const Duration(seconds: 6));
    }
  });
}
