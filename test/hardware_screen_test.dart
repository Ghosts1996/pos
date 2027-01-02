import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/screens/admin/hardware_screen.dart';
import 'package:hookah_pos/services/chestny_znak_api_service.dart';
import 'package:hookah_pos/services/hardware_check.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/piot_service.dart';
import 'package:hookah_pos/services/printer_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// «Подключение оборудования»: шаги, проверка, «да / нет» от человека,
/// сканер и «Честный знак» — на телефоне при обычном и крупном шрифте.
class _Printer extends ReceiptPrinter {
  _Printer([this.error]);
  final String? error;
  int printed = 0;
  @override
  bool get isConnected => true;
  @override
  Future<bool> connect() async => true;
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> printBytes(List<int> bytes) async {
    if (error != null) throw PrinterException(error!);
    printed++;
  }
}

class _Kassa implements KassaStatusCheck {
  _Kassa(this.status);
  final KassaState status;
  int receipts = 0;
  @override
  bool get isAvailable => true;
  @override
  Future<KassaState> checkStatus() async => status;
  @override
  dynamic noSuchMethod(Invocation i) {
    receipts++;
    return super.noSuchMethod(i);
  }
}

class _Piot extends PiotService {
  _Piot() : super(url: 'https://localhost:1');
  final asked = <String>[];
  @override
  Future<List<ChestnyZnakCodeCheck>> checkCodes(List<String> codes) async {
    asked.addAll(codes);
    return [ChestnyZnakCodeCheck(code: codes.first, valid: true, alreadyRetired: false)];
  }
}

void main() {
  if (!kSaasMode) return;

  setUpAll(() async {
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      final f = File('assets/fonts/Onest-$w.ttf');
      if (f.existsSync()) l.addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
    }
    await l.load();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    HardwareMemory.marks = {};
    activeReceiptPrinter = null;
    kassaService = NoKassaService();
    activePiot = null;
  });
  tearDown(() {
    activeReceiptPrinter = null;
    kassaService = NoKassaService();
    activePiot = null;
    drawerOnCash = false;
  });

  Future<String?> Function() open(WidgetTester t, {double scale = 1, bool egais = false}) {
    String? back;
    return () async {
      t.view.physicalSize = const Size(360, 640) * 2;
      t.view.devicePixelRatio = 2;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.current,
        builder: (c, w) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () async => back = await Navigator.of(c)
                .push<String>(MaterialPageRoute(builder: (_) => HardwareScreen(egaisOn: egais))),
            child: const Text('go'),
          ),
        ),
      ));
      await t.tap(find.text('go'));
      await t.pumpAndSettle();
      return back;
    };
  }

  Future<void> tapOn(WidgetTester t, String key) async {
    await t.scrollUntilVisible(find.byKey(Key(key)), 120, scrollable: find.byType(Scrollable).first);
    await t.ensureVisible(find.byKey(Key(key)));
    await t.pumpAndSettle();
    await t.tap(key.contains('-', 3) ? find.byKey(Key(key)) : find.descendant(of: find.byKey(Key(key)), matching: find.byType(InkWell)).first);
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  /// Чек собирается по-настоящему (растр, профиль принтера) — ждём живое время.
  Future<void> printed(WidgetTester t, Finder until) async {
    for (var i = 0; i < 100 && until.evaluate().isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 40));
    }
    await t.pumpAndSettle();
  }

  Future<void> scan(WidgetTester t, String code) async {
    for (final ch in code.split('')) {
      final l = ch == '\u001D' ? LogicalKeyboardKey.f8 : LogicalKeyboardKey(ch.toLowerCase().codeUnitAt(0));
      final p = ch == '\u001D'
          ? PhysicalKeyboardKey.f8
          : RegExp(r'\d').hasMatch(ch)
              ? [
                  PhysicalKeyboardKey.digit0, PhysicalKeyboardKey.digit1, PhysicalKeyboardKey.digit2, PhysicalKeyboardKey.digit3, //
                  PhysicalKeyboardKey.digit4, PhysicalKeyboardKey.digit5, PhysicalKeyboardKey.digit6, PhysicalKeyboardKey.digit7,
                  PhysicalKeyboardKey.digit8, PhysicalKeyboardKey.digit9,
                ][int.parse(ch)]
              : PhysicalKeyboardKey(0x00070004 + ch.toLowerCase().codeUnitAt(0) - 97);
      await simulateKeyDownEvent(l, physicalKey: p, character: ch == '\u001D' ? null : ch);
      await simulateKeyUpEvent(l, physicalKey: p);
    }
    await simulateKeyDownEvent(LogicalKeyboardKey.enter, physicalKey: PhysicalKeyboardKey.enter, character: '\n');
    await simulateKeyUpEvent(LogicalKeyboardKey.enter, physicalKey: PhysicalKeyboardKey.enter);
    await t.pumpAndSettle();
  }

  for (final scale in [1.0, 1.6]) {
    testWidgets('все карточки открываются без наездов, шрифт ×$scale', (t) async {
      await open(t, scale: scale, egais: true)();
      for (final id in ['printer', 'drawer', 'kassa', 'terminal', 'scanner', 'scale', 'egais', 'marking']) {
        await tapOn(t, 'hw-$id');
        expect(t.takeException(), isNull, reason: id);
        final shots = Platform.environment['SHOTS'] ?? '';
        if (shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$shots/hw-$id-$scale.png'));
      }
    });
  }

  testWidgets('принтер: не подключён → настройки; подключён → чек, «Нет» — что проверить, «Да» — запомнили', (t) async {
    await open(t)();
    expect(find.text('Начнём с принтера'), findsNothing, reason: 'терминал «вручную» подключён всегда');
    await tapOn(t, 'hw-printer');
    expect(find.byKey(const Key('hw-printer-check')), findsNothing);
    final p = _Printer();
    activeReceiptPrinter = p;
    await tapOn(t, 'hw-printer');
    await tapOn(t, 'hw-printer');
    await tapOn(t, 'hw-printer-check');
    await printed(t, find.text('Чек вышел и читается?'));
    expect(p.printed, 1);
    expect(find.text('Чек вышел и читается?'), findsOneWidget);
    expect(HardwareMemory.marks.containsKey('printer'), isFalse, reason: 'команда ушла — ещё не значит, что напечатал');
    await tapOn(t, 'hw-printer-no');
    expect(HardwareMemory.marks['printer']!.ok, isFalse);
    expect(find.textContaining('переверните рулон'), findsOneWidget);
    await tapOn(t, 'hw-printer-check');
    await printed(t, find.text('Чек вышел и читается?'));
    await tapOn(t, 'hw-printer-yes');
    expect(find.textContaining('Работает · сегодня'), findsOneWidget);
    HardwareMemory.marks = {};
    await HardwareMemory.load();
    expect(HardwareMemory.marks['printer']!.ok, isTrue, reason: 'помнит после перезапуска');
  });

  testWidgets('принтер молчит — причина и шаги, а не «да / нет»', (t) async {
    activeReceiptPrinter = _Printer('Принтер не отвечает');
    await open(t)();
    await tapOn(t, 'hw-printer');
    await tapOn(t, 'hw-printer-check');
    await printed(t, find.text('Принтер не отвечает'));
    expect(find.text('Принтер не отвечает'), findsOneWidget);
    expect(find.byKey(const Key('hw-printer-yes')), findsNothing);
    expect(HardwareMemory.marks['printer']!.ok, isFalse);
  });

  testWidgets('онлайн-касса: только состояние, чек не пробивается', (t) async {
    final k = _Kassa(const KassaState(true, 'На связи, смена открыта'));
    kassaService = k;
    await open(t)();
    await tapOn(t, 'hw-kassa');
    await tapOn(t, 'hw-kassa-check');
    expect(find.text('На связи, смена открыта'), findsOneWidget);
    expect(k.receipts, 0);
    kassaService = _Kassa(const KassaState.down('Касса не отвечает'));
    await tapOn(t, 'hw-kassa-check');
    expect(find.text('Касса не отвечает'), findsOneWidget);
    expect(find.textContaining('24 часов'), findsOneWidget);
  });

  testWidgets('сканер отвечает сам; код маркировки сразу проверяет «Честный знак»', (t) async {
    final piot = _Piot();
    await open(t)();
    await scan(t, '4600439526936');
    expect(find.textContaining('Сканер работает: Штрихкод'), findsOneWidget);
    expect(HardwareMemory.marks['scanner']!.ok, isTrue);
    activePiot = piot;
    await scan(t, '010460043952693621abc9312345678\u001D93dgvz');
    expect(piot.asked, hasLength(1));
    expect(piot.asked.single, contains('\u001D'), reason: 'разделитель уходит в проверку');
    expect(HardwareMemory.marks['marking']!.ok, isTrue);
  });
}
