// Живые статусы «Интеграций»: зелёное — только то, что ответило само.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/services/egais_service.dart';
import 'package:hookah_pos/services/integration_health.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/piot_service.dart';
import 'package:hookah_pos/services/printer_service.dart';

class _Kassa extends NoKassaService implements KassaStatusCheck {
  KassaState state = const KassaState(true, 'Регистратор на связи: смена открыта');
  @override
  bool get isAvailable => true;
  @override
  Future<KassaState> checkStatus() async => state;
}

/// Реквизиты есть, а проверить связь касса не умеет.
class _Blind extends NoKassaService {
  @override
  bool get isAvailable => true;
}

Future<(ServerSocket, List<int>)> _printer(List<int> answer, {int port = 0, String ip = '127.0.0.1'}) async {
  final got = <int>[];
  final s = await ServerSocket.bind(ip, port);
  s.listen((c) => c.listen((b) {
        got.addAll(b);
        if (answer.isNotEmpty) c.add(answer);
      }, onError: (Object _) {}));
  return (s, got);
}

void main() {
  if (!kSaasMode) return;
  tearDown(() {
    IntegrationHealth.debugReset();
    activeReceiptPrinter = null;
    kassaService = NoKassaService();
    paymentTerminalService = ManualTerminalService();
    activeEgaisService = null;
    activePiot = null;
    drawerOnCash = false;
    printKitchenTickets = false;
    kitchenPrinterIp = '';
  });
  Future<(Link, String)> ask(String id) async {
    await IntegrationHealth.check([id]);
    final s = IntegrationHealth.of(id)!;
    return (s.link, s.text);
  }

  test('ничего не подключено — ничего не зелёное', () async {
    for (final id in ['printer', 'drawer', 'kassa', 'egais', 'marking']) {
      expect((await ask(id)).$1, Link.off, reason: id);
    }
    expect((await ask('terminal')).$1, Link.unknown, reason: 'терминал не связан: сумму набирает кассир');
  });

  test('принтер: датчики, нет бумаги, молчит; ничего не печатаем', () async {
    final (ok, got) = await _printer([0x12, 0x12]);
    activeReceiptPrinter = NetworkReceiptPrinter(ip: '127.0.0.1', port: ok.port, viaHub: false);
    expect((await ask('printer')).$1, Link.ok);
    expect(got, [0x10, 0x04, 0x02, 0x10, 0x04, 0x04], reason: 'только вопрос датчикам');
    drawerOnCash = true;
    expect((await ask('drawer')).$1, Link.ok);
    await ok.close();
    expect((await ask('printer')).$1, Link.down);
    expect((await ask('drawer')).$1, Link.down);

    final (empty, _) = await _printer([0x32, 0x72]);
    activeReceiptPrinter = NetworkReceiptPrinter(ip: '127.0.0.1', port: empty.port, viaHub: false);
    final r = await ask('printer');
    expect(r.$1, Link.warn);
    expect(r.$2, contains('нет бумаги'));
    await empty.close();

    final (mute, _) = await _printer(const []);
    activeReceiptPrinter = NetworkReceiptPrinter(ip: '127.0.0.1', port: mute.port, viaHub: false);
    expect((await ask('printer')).$1, Link.ok, reason: 'недорогие принтеры на датчики не отвечают');
    // Чековый работает, а на кухне принтер выключен.
    printKitchenTickets = true;
    kitchenPrinterIp = '127.0.0.9';
    final k = await ask('printer');
    expect(k.$1, Link.warn);
    expect(k.$2, contains('кухня'));
    await mute.close();
  });

  test('онлайн-касса: смена старше суток, долг перед ОФД, накопитель', () async {
    final k = _Kassa();
    kassaService = k;
    expect(await ask('kassa'), (Link.ok, 'Регистратор на связи: смена открыта'));
    k.state = KassaState(true, 'на связи', warn: [KassaState.ofd(7, DateTime.now().subtract(const Duration(days: 3)))!]);
    final w = await ask('kassa');
    expect(w.$1, Link.warn);
    expect(w.$2, contains('В ОФД не ушло чеков: 7, первый — 3 дн. назад'));
    k.state = const KassaState.down('Нет связи');
    expect(await ask('kassa'), (Link.down, 'Нет связи'));
    kassaService = _Blind();
    expect((await ask('kassa')).$1, Link.unknown, reason: 'не проверяли — не зелёная');
    final now = DateTime(2027, 1, 2);
    expect(KassaState.fn(DateTime(2027, 1, 20), now), contains('закажите замену'));
    expect(KassaState.fn(DateTime(2026, 12, 30), now), contains('вышел'));
    expect(KassaState.fn(DateTime(2028), now), isNull);
    expect(KassaState.fn(DateTime(2100), now), isNull, reason: 'kkmserver так пишет «нет данных»');
    expect(KassaState.ofd(0, null), isNull);
  });

  test('УТМ и ТС ПИоТ: выключенный компьютер — красное', () async {
    activeEgaisService = EgaisUtmService(utmHost: '127.0.0.1', utmPort: 1, fsrarId: '030000000001');
    expect((await ask('egais')).$1, Link.down);
    final s = await ServerSocket.bind('127.0.0.1', 0);
    activePiot = PiotService(url: 'https://127.0.0.1:${s.port}');
    expect((await ask('marking')).$1, Link.ok);
    await s.close();
    expect((await ask('marking')).$1, Link.down);
  });

  test('полоса в зале: только если работало и дважды не ответило', () async {
    final k = _Kassa()..state = const KassaState.down('Нет связи');
    kassaService = k;
    await ask('kassa');
    await ask('kassa');
    expect(IntegrationHealth.lost.value, isEmpty, reason: 'отсюда кассу не видели ни разу');
    k.state = const KassaState(true, 'на связи');
    await ask('kassa');
    k.state = const KassaState.down('Нет связи');
    await ask('kassa');
    expect(IntegrationHealth.lost.value, isEmpty, reason: 'один раз — бывает');
    await ask('kassa');
    expect(IntegrationHealth.lost.value, {'kassa': 'Нет связи'});
    k.state = const KassaState(true, 'на связи');
    await ask('kassa');
    expect(IntegrationHealth.lost.value, isEmpty);
  });
}
