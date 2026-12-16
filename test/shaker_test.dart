import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kids_learn_app/core/widgets/shaker.dart';

/// 答錯（次數變多）要抖；換題歸零不可以抖，否則新題目一出現選項就在晃。
void main() {
  testWidgets('次數變多才抖，歸零不抖', (WidgetTester tester) async {
    Future<double> dx(int trigger) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Shaker(trigger: trigger, child: const SizedBox(key: Key('c'))),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      final double x = tester.getTopLeft(find.byKey(const Key('c'))).dx;
      await tester.pumpAndSettle();
      return x;
    }

    expect(await dx(0), 0);
    expect(await dx(1), isNot(0)); // 答錯
    expect(await dx(0), 0); // 換題歸零
    expect(await dx(1), isNot(0)); // 新題再答錯，照樣要抖
  });
}
