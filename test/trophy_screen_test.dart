import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kids_learn_app/content/achievements.dart';
import 'package:kids_learn_app/core/progress_store.dart';
import 'package:kids_learn_app/screens/trophy_screen.dart';

/// 獎盃櫃：每個獎盃都要寫出達成條件，且各種螢幕不破版。
void main() {
  setUp(() async {
    await ProgressStore.instance.init();
    await ProgressStore.instance.clearProgress();
    ProgressStore.instance.soundEnabled = false;
  });

  for (final Size size in const <Size>[
    Size(390, 844),
    Size(844, 390),
    Size(1280, 800),
  ]) {
    testWidgets('每個獎盃都顯示條件 ${size.width.toInt()}×${size.height.toInt()}', (
      WidgetTester tester,
    ) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: TrophyScreen()));
      await tester.pump();
      for (final Achievement a in achievements) {
        await tester.scrollUntilVisible(
          find.text(achievementGoal(a.metric, a.tiers.first)),
          80,
          scrollable: find.byType(Scrollable).first,
        );
        expect(tester.takeException(), isNull);
      }
    });
  }
}
