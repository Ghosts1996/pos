import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/utils/scan_code.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/hid_keys.dart';
import 'package:hookah_pos/services/scanner_service.dart';

/// Сканер-«пистолет» (USB/Bluetooth = клавиатура): ловится на всём экране
/// без фокуса, при русской раскладке даёт латиницу, GS сохраняет.
void main() {
  testWidgets('сканер: код без фокуса, русская раскладка, GS', (tester) async {
    if (!kSaasMode) return;
    final got = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: HidScannerListener(onCode: got.add, child: const Scaffold(body: Text('склад'))),
    ));
    // «Сканер» печатает 01 + цифры + "AB" при русской раскладке (символы ф, и),
    // потом GS и Enter. Ничего не в фокусе.
    Future<void> key(PhysicalKeyboardKey p, LogicalKeyboardKey l, String? ch) async {
      await simulateKeyDownEvent(l, physicalKey: p, character: ch);
      await simulateKeyUpEvent(l, physicalKey: p);
    }
    await key(PhysicalKeyboardKey.digit0, LogicalKeyboardKey.digit0, '0');
    await key(PhysicalKeyboardKey.digit1, LogicalKeyboardKey.digit1, '1');
    await key(PhysicalKeyboardKey.keyA, LogicalKeyboardKey.keyA, 'ф');
    await key(PhysicalKeyboardKey.keyB, LogicalKeyboardKey.keyB, 'и');
    await key(PhysicalKeyboardKey.f8, LogicalKeyboardKey.f8, null);
    await key(PhysicalKeyboardKey.digit9, LogicalKeyboardKey.digit9, '9');
    await key(PhysicalKeyboardKey.enter, LogicalKeyboardKey.enter, '\n');
    expect(got, ['01ab\u001D9']);
  });

  test('штрихкод 13 цифр и GTIN-14 из кода маркировки — один продукт', () {
    expect(gtinVariants('4600439526936'), containsAll(['4600439526936', '04600439526936']));
    expect(gtinVariants('04600439526936'), contains('4600439526936'));
    expect(gtinVariants('ABC'), ['ABC']);
  });

  test('код для склада: маркировка → GTIN, русская раскладка → латиница', () {
    if (!kSaasMode) return;
    expect(ScanCode.parse('010460043952693621ABC9312345678\u001D93dGVz').key, '04600439526936');
    expect(ScanCode.parse(' 4600439526936 ').key, '04600439526936', reason: 'тот же товар, что и в маркировке');
    expect(latinFromRuLayout('ФИС'), 'ABC');
  });
}
