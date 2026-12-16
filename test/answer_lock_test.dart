import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kids_learn_app/core/progress_store.dart';
import 'package:kids_learn_app/games/arithmetic_game.dart';
import 'package:kids_learn_app/games/multiplication_game.dart';

/// 念題遊戲：一進關（關卡名稱還在念）就要鎖住答案，念完題目才開放。
/// 曾經是「等名稱念完才鎖」，那段空檔可以作答，答題語音就跟念題互相打斷。
void main() {
  setUp(() async {
    await ProgressStore.instance.init();
    ProgressStore.instance.soundEnabled = false;
  });

  double opacity(WidgetTester tester) => tester
      .widget<AnimatedOpacity>(find.byType(AnimatedOpacity).first)
      .opacity;

  for (final (String name, Widget game) in <(String, Widget)>[
    ('加減法', const ArithmeticGame(gameId: 'lock_add', title: '加減法')),
    ('乘法魔法', const MultiplicationGame(gameId: 'lock_mul', title: '乘法魔法')),
  ]) {
    testWidgets('$name 第一個畫面就反灰鎖住，念完才開放', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(home: game));
      expect(opacity(tester), 0.4); // 第一個畫面
      await tester.pump(const Duration(milliseconds: 300));
      expect(opacity(tester), 0.4); // 念題中
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(opacity(tester), 1.0); // 念完
    });
  }
}
