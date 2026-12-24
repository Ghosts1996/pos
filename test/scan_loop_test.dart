// Сканирование подряд: какой код в кадре главный, одна упаковка — один раз,
// сканер-«пистолет» не оставляет цифры в открытом поле.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/scanner_service.dart';
import 'package:mobile_scanner/mobile_scanner.dart' show BarcodeFormat;

void main() {
  test('в кадре два кода: маркировка важнее штрихкода; недочитанный короб не берём', () {
    expect(bestScanValue([(BarcodeFormat.ean13, '4600439526936'), (BarcodeFormat.dataMatrix, '0104600439526936215x')]), '0104600439526936215x');
    expect(bestScanValue([(BarcodeFormat.dataMatrix, ''), (BarcodeFormat.ean13, '4600439526936')]), '4600439526936');
    expect(bestScanValue([(BarcodeFormat.itf, '146004395')]), isNull);
    expect(bestScanValue([(BarcodeFormat.itf, '14600439526930')]), '14600439526930');
    expect(bestScanValue([(BarcodeFormat.itf, '14600439526931')]), isNull, reason: 'контрольная цифра не сошлась');
    expect(bestScanValue(const []), isNull);
  });

  test('код в кадре считается один раз, пока его не убрали', () {
    final g = SameCodeGuard();
    var t = DateTime(2026, 12, 24, 12);
    DateTime ms(int v) => t = t.add(Duration(milliseconds: v));
    expect(g.isNew('a', t), isTrue);
    for (var i = 0; i < 20; i++) {
      expect(g.isNew('a', ms(250)), isFalse, reason: 'держим камеру на той же банке');
    }
    expect(g.isNew('a', ms(1500)), isTrue, reason: 'банку убрали — следующая с тем же штрихкодом');
    expect(g.isNew('b', ms(100)), isTrue);
    // Касса спрашивает «сколько в коробе?», телефон смотрит на другую упаковку.
    expect(g.isNew('c', ms(300), busy: true), isFalse);
    expect(g.isNew('c', ms(300)), isTrue, reason: 'после ответа новая упаковка не потерялась');
    g.hold(t);
    expect(g.isNew('c', ms(2500)), isFalse, reason: 'после вопроса телефон вернули на ту же упаковку');
    expect(g.isNew('c', ms(2500)), isTrue);
  });

  testWidgets('касса «задумалась» посреди кода — код целый; человек печатает медленно — не код', (t) async {
    if (!kSaasMode) return;
    final codes = <String>[];
    await t.pumpWidget(MaterialApp(home: HidScannerListener(onCode: codes.add, child: const Scaffold())));
    const keys = [
      (PhysicalKeyboardKey.digit4, LogicalKeyboardKey.digit4, '4'),
      (PhysicalKeyboardKey.digit6, LogicalKeyboardKey.digit6, '6'),
      (PhysicalKeyboardKey.digit0, LogicalKeyboardKey.digit0, '0'),
      (PhysicalKeyboardKey.digit7, LogicalKeyboardKey.digit7, '7'),
      (PhysicalKeyboardKey.enter, LogicalKeyboardKey.enter, null),
    ];
    Future<void> type(int stepMs, int from) async {
      for (final (i, (p, l, c)) in keys.indexed) {
        final at = Duration(milliseconds: from + i * stepMs);
        // Каждое нажатие обработано через 130 мс — экран был занят.
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 130)));
        HardwareKeyboard.instance.handleKeyEvent(KeyDownEvent(physicalKey: p, logicalKey: l, character: c, timeStamp: at));
        HardwareKeyboard.instance.handleKeyEvent(KeyUpEvent(physicalKey: p, logicalKey: l, timeStamp: at));
      }
    }

    await type(8, 1000);
    expect(codes, ['4607']);
    await type(250, 5000);
    expect(codes, ['4607'], reason: 'набрано руками');
  });

  testWidgets('сканер «печатает» в поле цены — цена остаётся прежней', (t) async {
    if (!kSaasMode) return;
    final codes = <String>[], prices = <String>[];
    final ctrl = TextEditingController(text: '52');
    await t.pumpWidget(MaterialApp(
      home: HidScannerListener(
        onCode: codes.add,
        child: Scaffold(body: TextField(controller: ctrl, onChanged: prices.add)),
      ),
    ));
    await t.tap(find.byType(TextField));
    await t.pump();
    const digits = {
      '4': (PhysicalKeyboardKey.digit4, LogicalKeyboardKey.digit4),
      '6': (PhysicalKeyboardKey.digit6, LogicalKeyboardKey.digit6),
      '0': (PhysicalKeyboardKey.digit0, LogicalKeyboardKey.digit0),
      '7': (PhysicalKeyboardKey.digit7, LogicalKeyboardKey.digit7),
    };
    var typed = '52';
    for (final c in '46070070'.split('')) {
      final (p, l) = digits[c]!;
      await t.sendKeyDownEvent(l, physicalKey: p, character: c);
      typed += c;
      t.testTextInput.updateEditingValue(TextEditingValue(text: typed, selection: TextSelection.collapsed(offset: typed.length)));
      await t.sendKeyUpEvent(l, physicalKey: p);
    }
    expect(ctrl.text, '5246070070', reason: 'система дописала код в поле');
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump(const Duration(milliseconds: 100));
    expect(codes, ['46070070']);
    expect(ctrl.text, '52');
    expect(prices.last, '52', reason: 'и форма знает прежнюю цену');

    // Обычный ввод человеком не трогаем.
    await t.enterText(find.byType(TextField), '53');
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump(const Duration(milliseconds: 100));
    expect(ctrl.text, '53');
  });
}
