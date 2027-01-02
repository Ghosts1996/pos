import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../build_info.dart';
import '../utils/human_error.dart';
import 'app_scope.dart';
import 'chestny_znak_api_service.dart';
import 'egais_service.dart';
import 'evotor/evotor.dart';
import 'gateway_api.dart';
import 'hardware_check.dart';
import 'kassa_service.dart';
import 'payment_terminal_service.dart';
import 'piot_service.dart';
import 'print_hub.dart';
import 'printer_service.dart';
import 'printers/device_printers.dart';
import 'printers/usb_printer.dart';
import 'scales/scale.dart';
import 'terminal/phone_terminal.dart';

/// Что с подключением на самом деле.
///
/// [unknown] — настроено, но проверить связь нечем (терминал не связан с
/// кассой, Bluetooth-принтер молчит до печати): зелёным не светим.
enum Link { off, checking, ok, warn, down, unknown }

class LinkState {
  final Link link;
  final String text;
  final DateTime? at;
  const LinkState(this.link, this.text, {this.at});
}

/// Живые статусы «Интеграций» (SaaS): касса спрашивает сами устройства и
/// сервисы, ничего не печатая, не списывая и не пробивая. Раньше строка
/// «АТОЛ», «УТМ 192.168…» светилась зелёным от одной сохранённой настройки.
class IntegrationHealth {
  IntegrationHealth._();

  static const printer = 'printer', drawer = 'drawer', scale = 'scale', kassa = 'kassa', terminal = 'terminal';
  static const online = 'online', aggregators = 'aggregators', egais = 'egais', marking = 'marking';
  static const all = [printer, drawer, scale, kassa, terminal, online, aggregators, egais, marking];

  static final ValueNotifier<Map<String, LinkState>> states = ValueNotifier(const {});
  static LinkState? of(String id) => states.value[id];

  /// Что работало и перестало отвечать на этой кассе — для полосы в зале.
  /// Устройство, которое отсюда не видели ни разу (телефон в другой сети),
  /// не тревожит.
  static final ValueNotifier<Map<String, String>> lost = ValueNotifier(const {});
  static final Set<String> _seenOk = {};
  static final Map<String, int> _fails = {};

  static const titles = {
    printer: 'чековый принтер',
    kassa: 'онлайн-касса',
    terminal: 'терминал',
    egais: 'УТМ ЕГАИС',
    marking: 'ТС ПИоТ',
  };

  static void _set(String id, LinkState s) => states.value = {...states.value, id: s};

  /// Проверить [ids]. Каждая проверка сама по себе и не дольше 25 секунд.
  static Future<void> check([Iterable<String> ids = all]) async {
    await Future.wait([
      for (final id in ids)
        () async {
          final was = of(id);
          if (was == null || was.link == Link.off) _set(id, const LinkState(Link.checking, 'Проверяем связь…'));
          LinkState s;
          try {
            s = await _one(id).timeout(const Duration(seconds: 25));
          } on TimeoutException {
            s = const LinkState(Link.down, 'Не отвечает');
          } catch (e) {
            s = LinkState(Link.down, humanError(e));
          }
          _set(id, LinkState(s.link, s.text, at: DateTime.now()));
          _note(id, s);
        }(),
    ]);
  }

  /// Тревога — только если раньше отвечало и не ответило дважды подряд.
  static void _note(String id, LinkState s) {
    if (!titles.containsKey(id)) return;
    final now = Map.of(lost.value);
    if (s.link == Link.ok || s.link == Link.warn) {
      _seenOk.add(id);
      _fails.remove(id);
      now.remove(id);
    } else if (s.link == Link.down && _seenOk.contains(id)) {
      _fails[id] = (_fails[id] ?? 0) + 1;
      if (_fails[id]! >= 2) now[id] = s.text;
    } else if (s.link == Link.off) {
      _seenOk.remove(id);
      _fails.remove(id);
      now.remove(id);
    }
    if (!mapEquals(now, lost.value)) lost.value = now;
  }

  static Timer? _timer;

  /// Пока касса открыта, раз в пять минут: о молчащем регистраторе кассир
  /// узнаёт до того, как гость попросит счёт.
  static void watch() {
    if (!kSaasMode || kIsWeb || _timer != null) return;
    const ids = [printer, kassa, terminal, egais, marking];
    Timer(const Duration(seconds: 20), () => unawaited(check(ids)));
    _timer = Timer.periodic(const Duration(minutes: 5), (_) => unawaited(check([
          for (final id in ids)
            if (_seenOk.contains(id)) id,
        ])));
  }

  @visibleForTesting
  static void debugReset() {
    _timer?.cancel();
    _timer = null;
    _seenOk.clear();
    _fails.clear();
    states.value = const {};
    lost.value = const {};
  }

  static Future<LinkState> _one(String id) => switch (id) {
        printer => _printers(),
        drawer => _drawer(),
        scale => _scale(),
        kassa => _kassa(),
        terminal => _terminal(),
        online => _online(),
        aggregators => _aggregators(),
        egais => _egais(),
        _ => _marking(),
      };

  // ---------------------------------------------------------- принтеры, ящик

  static Future<LinkState> _printers() async {
    final main = activeReceiptPrinter;
    final shops = <String, String>{
      if (printKitchenTickets) ...{
        if (kitchenPrinterIp.isNotEmpty) 'кухня': kitchenPrinterIp,
        if (barPrinterIp.isNotEmpty) 'бар': barPrinterIp,
        if (hookahPrinterIp.isNotEmpty) 'лаунж': hookahPrinterIp,
      },
    };
    if (main == null && shops.isEmpty) return const LinkState(Link.off, 'Не подключён');
    final own = main == null ? const LinkState(Link.off, '') : await _printer(main);
    final bad = <String>[];
    await Future.wait([
      for (final e in shops.entries)
        if (main is! NetworkReceiptPrinter || main.ip != e.value)
          _lan(e.value, 9100).then((s) => s.link == Link.down || s.link == Link.warn ? bad.add('${e.key}: ${s.text.toLowerCase()}') : null),
    ]);
    if (own.link == Link.down) return LinkState(Link.down, [own.text, ...bad].join('. '));
    if (bad.isNotEmpty) return LinkState(Link.warn, [if (own.text.isNotEmpty) own.text, ...bad].join('. '));
    if (main == null) return LinkState(Link.ok, 'На связи: ${shops.keys.join(', ')}');
    if (shops.isEmpty || own.link != Link.ok) return own;
    return LinkState(Link.ok, '${own.text}, цеха: ${shops.keys.join(', ')}');
  }

  static Future<LinkState> _printer(ReceiptPrinter p) async {
    if (p is NetworkReceiptPrinter) {
      if (!kIsWeb) {
        final s = await _lan(p.ip, p.port);
        if (s.link != Link.down) return s;
      }
      // С этого устройства не видно — печатает раздающая касса.
      if (printHubOn) {
        final h = await _hub();
        if (h.link == Link.ok) return h;
      }
      return LinkState(Link.down, 'Принтер ${p.ip} не отвечает');
    }
    if (p is HubReceiptPrinter) return _hub();
    if (p is WindowsSystemPrinter) {
      final issue = await windowsPrinterCheck(p.name);
      if (issue != null) return LinkState(Link.down, '«${p.name}»: $issue');
      return (await windowsPrinters()).contains(p.name)
          ? LinkState(Link.ok, '«${p.name}» готов')
          : LinkState(Link.down, 'В Windows нет принтера «${p.name}»');
    }
    if (p is RawBtReceiptPrinter) {
      final name = await UsbPrinter.find();
      return name == null
          ? const LinkState(Link.warn, 'По USB принтера не видно, печать через RawBT')
          : LinkState(Link.ok, 'USB: $name');
    }
    if (p is EvotorReceiptPrinter) {
      return await Evotor.isEvotor()
          ? const LinkState(Link.ok, 'Встроенный принтер Эвотора')
          : const LinkState(Link.down, 'Это устройство не Эвотор');
    }
    return const LinkState(Link.unknown, 'Bluetooth: связь видна только при печати');
  }

  static Future<LinkState> _hub() async {
    final h = await PrintHub.hub();
    if (h == null) return const LinkState(Link.down, 'Ни одна касса не раздаёт печать');
    return h.live
        ? LinkState(Link.ok, 'Печатает ${h.label}')
        : LinkState(Link.down, 'Касса, которая раздаёт печать, не на связи: ${h.label}');
  }

  /// Принтер в сети: соединение и ответ датчиков (DLE EOT) — ничего не
  /// печатает. Многие недорогие принтеры на датчики не отвечают.
  static Future<LinkState> _lan(String ip, int port) async {
    Socket? s;
    try {
      s = await Socket.connect(ip, port, timeout: const Duration(seconds: 3));
      final sensors = <int>[];
      final sub = s.listen(sensors.addAll, onError: (Object _) {});
      s.add(const [0x10, 0x04, 0x02, 0x10, 0x04, 0x04]);
      await s.flush();
      for (var i = 0; i < 12 && sensors.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await sub.cancel();
      final issue = printerSensorIssue(sensors);
      return issue == null ? LinkState(Link.ok, 'Принтер $ip на связи') : LinkState(Link.warn, 'Принтер $ip: $issue');
    } catch (_) {
      return LinkState(Link.down, 'Принтер $ip не отвечает');
    } finally {
      s?.destroy();
    }
  }

  static Future<LinkState> _drawer() async {
    if (!drawerOnCash) return const LinkState(Link.off, 'Не подключён');
    final p = activeReceiptPrinter;
    if (p == null) return const LinkState(Link.down, 'Открывается через чековый принтер, а он не подключён');
    final s = await _printer(p);
    return switch (s.link) {
      Link.ok || Link.warn => const LinkState(Link.ok, 'Открывается при наличных, принтер на связи'),
      Link.down => LinkState(Link.down, 'Не откроется: ${s.text[0].toLowerCase()}${s.text.substring(1)}'),
      _ => const LinkState(Link.unknown, 'Открывается через принтер — проверьте кнопкой внутри'),
    };
  }

  // ------------------------------------------------------- весы, касса, банк

  static Future<LinkState> _scale() async {
    if (!ScalePrefs.configured) return const LinkState(Link.off, 'Не подключены');
    final r = await HardwareCheck.scale();
    return LinkState(r.ok ? Link.ok : Link.down, r.text);
  }

  static Future<LinkState> _kassa() async {
    final list = [kassaService, if (kassa2Active) kassaService2];
    if (!kassaService.isAvailable) return const LinkState(Link.off, 'Не подключена');
    final all = await Future.wait([for (final k in list) _oneKassa(k)]);
    final worst = all.firstWhere((s) => s.link == Link.down,
        orElse: () => all.firstWhere((s) => s.link == Link.warn, orElse: () => all.first));
    return all.length > 1 && worst.link != Link.ok && identical(worst, all.last)
        ? LinkState(worst.link, 'Второе юрлицо: ${worst.text}')
        : worst;
  }

  static Future<LinkState> _oneKassa(KassaService k) async {
    if (k is KassaStatusCheck) {
      final s = await k.checkStatus();
      return LinkState(!s.ok ? Link.down : s.warn.isEmpty ? Link.ok : Link.warn, s.warn.isEmpty ? s.text : s.warn.join('. '));
    }
    if (k is AtolCloudKassaService) {
      await k.checkLogin();
      return const LinkState(Link.ok, 'АТОЛ Онлайн: логин и пароль приняты');
    }
    return const LinkState(Link.unknown, 'Реквизиты заполнены, связь проверит первый чек');
  }

  static Future<LinkState> _terminal() async {
    final t = paymentTerminalService;
    if (t is NetworkTerminalService) {
      if (terminalBusy) return const LinkState(Link.ok, 'Идёт оплата');
      if (t.address == null) return const LinkState(Link.off, 'Терминал ещё не найден');
      final r = await HardwareCheck.terminal();
      return LinkState(r.ok ? Link.ok : Link.down, r.text);
    }
    if (!t.isAvailable) return const LinkState(Link.off, 'Не подключён');
    if (t is ManualTerminalService) return const LinkState(Link.unknown, 'Не связан: сумму набирает кассир');
    if (t is PhoneTerminalService) return LinkState(Link.unknown, 'В телефоне: ${t.app?.name ?? 'приложение банка'}');
    if (t is GatewayQrTerminalService || t is TinkoffSbpQrTerminalService) {
      return const LinkState(Link.unknown, 'QR на экране кассы: подтверждает банк');
    }
    if (t is HubTerminalService) return const LinkState(Link.unknown, 'Сумму отправляет касса, к которой подключён терминал');
    return const LinkState(Link.unknown, 'По кабелю: связь проверит первая оплата');
  }

  static Future<LinkState> _online() async {
    final d = (await AppScope.col('settings').doc('integrations').get()).data() ?? const {};
    if ('${d['onlinePayProvider'] ?? ''}'.isEmpty) return const LinkState(Link.off, 'Не подключена');
    final r = await GatewayApi.post('onlinePayCheck', {'peek': true});
    if (r['ok'] != true) return LinkState(Link.down, '${r['message'] ?? 'Банк не принял реквизиты'}');
    if (r['enabled'] != true) return const LinkState(Link.warn, 'Банк подтвердил, но оплата гостям не включена');
    if (r['sellerReady'] != true) return const LinkState(Link.warn, 'Банк подтвердил, нет реквизитов продавца');
    return const LinkState(Link.ok, 'Банк подтвердил реквизиты');
  }

  static Future<LinkState> _aggregators() async {
    final d = (await AppScope.col('settings').doc('aggregatorLinks').get()).data() ?? const {};
    String when(Object? v) {
      final t = v is Map ? null : (v as dynamic)?.toDate() as DateTime?;
      if (t == null) return 'заказов ещё не было';
      final m = DateTime.now().difference(t);
      return m.inHours < 24 ? 'последний заказ ${m.inHours == 0 ? 'меньше часа' : '${m.inHours} ч'} назад' : 'последний заказ ${m.inDays} дн. назад';
    }

    final on = [
      for (final e in const {'yandex': 'Яндекс Еда', 'kuper': 'Купер'}.entries)
        if (d[e.key] is Map && '${(d[e.key] as Map)['key'] ?? ''}'.isNotEmpty) (e.value, (d[e.key] as Map)['lastOrderAt']),
    ];
    if (on.isEmpty) return const LinkState(Link.unknown, 'Заказы вводит кассир: в кабинете не подключены');
    return LinkState(on.any((x) => x.$2 != null) ? Link.ok : Link.warn, on.map((x) => '${x.$1}: ${when(x.$2)}').join(', '));
  }

  // ------------------------------------------------------------- гос. системы

  static Future<LinkState> _egais() async {
    final s = activeEgaisService;
    if (s == null) return const LinkState(Link.off, 'Не подключён');
    final r = await HardwareCheck.egais();
    final soon = r.ok && RegExp('вышел|заранее').hasMatch(r.text);
    return LinkState(!r.ok ? Link.down : soon ? Link.warn : Link.ok, r.text);
  }

  static Future<LinkState> _marking() async {
    final piot = activePiot;
    if (piot != null) {
      return await piot.alive()
          ? const LinkState(Link.ok, 'ТС ПИоТ на связи')
          : LinkState(Link.down, 'ТС ПИоТ не отвечает: ${piot.checkUri.host}:${piot.checkUri.port}');
    }
    if (czHoreca) {
      if (!kassaService.isAvailable) return const LinkState(Link.off, 'Общепит: нужна онлайн-касса');
      final k = of(kassa) ?? await _kassa();
      return k.link == Link.down
          ? const LinkState(Link.down, 'Общепит: код товара не уйдёт, касса не отвечает')
          : const LinkState(Link.ok, 'Общепит: код товара уходит в чек сам');
    }
    if (activeChestnyZnakApi != null) {
      return const LinkState(Link.warn, 'Проверка по токену отключена «Честным знаком» 1 октября 2026 года');
    }
    return const LinkState(Link.off, 'Проверка кодов выключена');
  }
}

/// Что говорят датчики принтера на DLE EOT 2 и DLE EOT 4. null — всё в
/// порядке или принтер на них не отвечает (байт состояния узнаём по
/// постоянным битам 1 и 4).
String? printerSensorIssue(List<int> bytes) {
  final b = bytes.where((x) => x & 0x93 == 0x12).toList();
  if (b.length < 2) return null;
  final cause = b[0], paper = b[1];
  if (cause & 0x04 != 0) return 'открыта крышка';
  if (cause & 0x20 != 0 || paper & 0x60 == 0x60) return 'нет бумаги';
  if (cause & 0x40 != 0) return 'ошибка принтера, выключите и включите его';
  if (paper & 0x0C == 0x0C) return 'бумага заканчивается';
  return null;
}
