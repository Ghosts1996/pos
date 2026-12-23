import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/screens/admin/cash_drawer_settings_screen.dart';
import 'package:hookah_pos/services/printer_service.dart';
import 'package:hookah_pos/services/scales/scale.dart';

class _FakePrinter extends ReceiptPrinter {
  final sent = <List<int>>[];
  @override
  bool get isConnected => true;
  @override
  Future<bool> connect() async => true;
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> printBytes(List<int> bytes) async => sent.add(bytes);
}

// Денежный ящик и весы по сети (23.12.2026, владелец: «настрой правильно
// денежный ящик… как интеграцию, и сразу протестировать», «весы тоже»).
void main() {
  test('ящик: оба контакта по умолчанию, один контакт, длинный импульс', () {
    expect(drawerKick(), [0x1B, 0x70, 0x00, 0x32, 0xFA, 0x1B, 0x70, 0x01, 0x32, 0xFA]);
    expect(drawerKick(pin: '2'), [0x1B, 0x70, 0x00, 0x32, 0xFA]);
    expect(drawerKick(pin: '5', long: true), [0x1B, 0x70, 0x01, 0x64, 0xFA]);
  });

  test('ящик открывается командой принтеру; без принтера — понятная причина', () async {
    final p = _FakePrinter();
    activeReceiptPrinter = p;
    addTearDown(() => activeReceiptPrinter = null);
    expect(await openCashDrawer(), isNull);
    expect(p.sent.single, drawerKickBytes);
    activeReceiptPrinter = null;
    expect(await openCashDrawer(), contains('не подключён'));
  });

  testWidgets('экран «Денежный ящик»: проверка открывает ящик сразу', (t) async {
    final p = _FakePrinter();
    activeReceiptPrinter = p;
    addTearDown(() => activeReceiptPrinter = null);
    await t.pumpWidget(const MaterialApp(home: CashDrawerSettingsScreen()));
    await t.tap(find.text('Контакт 5'));
    await t.pump();
    await t.tap(find.byKey(const ValueKey('drawer-test')));
    await t.pumpAndSettle();
    expect(p.sent.single, drawerKick(pin: '5'));
    expect(find.textContaining('Команда ушла на принтер'), findsOneWidget);
    expect(drawerPin, 'both', reason: 'проверка не меняет настройку до «Сохранить»');
  });

  test('весы по сети: строка веса по запросу ENQ', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((c) => c.listen((d) {
          if (d.contains(0x05)) c.add('ST,GS,+  0.350kg\r\n'.codeUnits);
        }));
    final r = await readTcpScale('127.0.0.1', server.port, request: const [0x05]);
    expect(r.kg, closeTo(0.35, 1e-9));
    expect(r.stable, isTrue);
    await expectLater(readTcpScale('127.0.0.1', server.port, timeout: const Duration(milliseconds: 300)),
        throwsA(isA<StateError>().having((e) => e.message, 'm', contains('ENQ'))));
  });
}
