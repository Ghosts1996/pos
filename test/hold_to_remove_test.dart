import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/widgets/hold_to_remove.dart';

void main() {
  testWidgets('«−»: касание — облачко у кнопки, а не плашка снизу; удержание — убирает', (t) async {
    var removed = 0;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(child: HoldToRemove(onRemove: () => removed++, child: const SizedBox(width: 36, height: 36, child: Icon(Icons.remove)))),
      ),
    ));
    await t.tap(find.byIcon(Icons.remove));
    await t.pump(const Duration(milliseconds: 300));
    expect(removed, 0);
    expect(find.byType(SnackBar), findsNothing);
    final tip = t.getRect(find.text('Удерживайте «−», чтобы убрать'));
    final btn = t.getRect(find.byIcon(Icons.remove));
    expect(tip.bottom, lessThanOrEqualTo(btn.top), reason: 'над кнопкой');
    expect(btn.top - tip.bottom, lessThan(60), reason: 'рядом с кнопкой');
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
    expect(find.text('Удерживайте «−», чтобы убрать'), findsNothing, reason: 'само исчезает');
    await t.longPress(find.byIcon(Icons.remove));
    await t.pumpAndSettle();
    expect(removed, 1);
    expect(find.text('Удерживайте «−», чтобы убрать'), findsNothing);
  });
}
