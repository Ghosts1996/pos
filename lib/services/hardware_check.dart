import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../utils/human_error.dart';
import '../utils/scan_code.dart';
import 'audit_log_service.dart';
import 'chestny_znak_api_service.dart';
import 'egais_service.dart';
import 'kassa_service.dart';
import 'payment_terminal_service.dart';
import 'terminal/phone_terminal.dart';
import 'piot_service.dart';
import 'printer_service.dart';
import 'printers/device_printers.dart';
import 'scales/scale.dart';
import 'win/signature_token.dart';

/// Итог проверки: получилось ли и что показать человеку.
class HwResult {
  final bool ok;
  final String text;
  const HwResult(this.ok, this.text);
}

/// Проверка подключённого оборудования — для экрана «Подключение
/// оборудования». Кассовых чеков и платежей ни одна проверка не создаёт.
class HardwareCheck {
  HardwareCheck._();

  /// Короткий тестовый чек. Принтер мог принять задание и не напечатать —
  /// вышла ли бумага, видит только человек, его и спрашиваем.
  static Future<HwResult> printer() async {
    final p = activeReceiptPrinter;
    if (p == null) return const HwResult(false, 'Принтер не подключён');
    try {
      await printTestReceipt(p).timeout(const Duration(seconds: 25));
      if (p is WindowsSystemPrinter) {
        final issue = await windowsPrinterCheck(p.name, afterTest: true);
        if (issue != null) return HwResult(false, 'Windows приняла чек, но принтер не печатает: $issue.');
      }
      return const HwResult(true, 'Чек отправлен на принтер');
    } catch (e) {
      return HwResult(false, humanError(e));
    }
  }

  static Future<HwResult> drawer() async {
    final err = await openCashDrawer(manual: true).timeout(const Duration(seconds: 15), onTimeout: () => 'принтер не ответил');
    if (err != null) return HwResult(false, 'Не открылся: $err');
    // Открытие без продажи — в журнал: видеоконтроль сверяет их с продажами.
    AuditLogService.instance.drawerOpened(employeeName: 'Админ: проверка ящика', reason: 'manual').ignore();
    return const HwResult(true, 'Команда ушла на ящик');
  }

  static Future<HwResult> kassa() async {
    final k = kassaService;
    if (!k.isAvailable) return const HwResult(false, 'Онлайн-касса не подключена');
    try {
      if (k is KassaStatusCheck) {
        final s = await k.checkStatus().timeout(const Duration(seconds: 30));
        return HwResult(s.startsWith('✓'), s.replaceFirst(RegExp(r'^[✓✗]\s*'), ''));
      }
      if (k is AtolCloudKassaService) {
        await k.checkLogin();
        return const HwResult(true, 'Логин и пароль приняты. Первый чек пробейте на небольшую сумму.');
      }
      return const HwResult(
          true, 'Реквизиты заполнены. Связь эта касса проверяет только чеком — кнопка в настройках онлайн-кассы.');
    } catch (e) {
      return HwResult(false, humanError(e));
    }
  }

  static Future<HwResult> terminal() async {
    final t = paymentTerminalService;
    if (!t.isAvailable) return const HwResult(false, 'Терминал не подключён к этой кассе');
    if (t is ManualTerminalService) {
      return const HwResult(true, 'Терминал с кассой не связан: сумму набирает кассир, а касса спрашивает, прошла ли оплата.');
    }
    if (t is PhoneTerminalService) {
      return HwResult(true, 'Касса открывает ${t.app!.name} с готовой суммой и спрашивает, прошла ли оплата.');
    }
    if (t is NetworkTerminalService) {
      return await t.reach()
          ? HwResult(true, 'Терминал${t.tid.isEmpty ? '' : ' № ${t.tid}'} на связи.')
          : const HwResult(false, 'Терминал не отвечает. Включите его и проверьте, что он в той же сети, что касса.');
    }
    return const HwResult(true, 'Терминал связан с кассой. Проверить оплатой на 1 ₽ — в его настройках.');
  }

  static Future<HwResult> scale() async {
    try {
      final r = await readScale();
      return HwResult(true, 'Весы показывают ${r.kg.toStringAsFixed(3).replaceAll('.', ',')} кг');
    } catch (e) {
      return HwResult(false, humanError(e));
    }
  }

  static Future<HwResult> egais() async {
    final s = activeEgaisService;
    if (s == null) return const HwResult(false, 'Не указан компьютер с УТМ');
    final r = await s.checkConnection();
    return HwResult(r.ok, r.message.replaceFirst(RegExp(r'\s*\(.*Exception.*\)$', dotAll: true), ''));
  }

  static Future<HwResult> signature() async {
    try {
      final (ok, text) = (await SignatureToken.read()).describe();
      return HwResult(ok, text);
    } catch (_) {
      return const HwResult(false, 'Windows не ответила. Попробуйте ещё раз.');
    }
  }

  static bool get egaisOn => activeEgaisService != null;

  static bool get markingOn => activePiot != null || activeChestnyZnakApi != null;

  /// Сканер прислал код: что это и, если это маркировка, — что отвечает
  /// «Честный знак» (null — не спрашивали).
  static Future<({HwResult scan, HwResult? marking})> scan(String code) async {
    final c = ScanCode.parse(code);
    if (c.raw.length < 4) {
      return (
        scan: const HwResult(false, 'Код прочитан не полностью. Проверьте, что сканер настроен на окончание «Enter».'),
        marking: null,
      );
    }
    final scan = HwResult(true, 'Сканер работает: ${c.label}');
    if (c.kind != ScanKind.mark || !markingOn) return (scan: scan, marking: null);
    try {
      final piot = activePiot;
      final gs = c.gs1.isEmpty ? c.raw : c.gs1;
      final list = piot != null ? await piot.checkCodes([gs]) : await activeChestnyZnakApi!.checkCodes([gs]);
      if (list.isEmpty) return (scan: scan, marking: const HwResult(false, '«Честный знак» прислал пустой ответ'));
      final r = list.first;
      // Проверяем связь, а не товар: «уже продан» — тоже ответ системы.
      return (
        scan: scan,
        marking: HwResult(
            true,
            r.valid
                ? (r.alreadyRetired ? 'На связи: код найден, но уже продан' : 'На связи: код найден, продавать можно')
                : 'На связи. Этот код продать нельзя: ${r.errorMessage ?? 'не найден в системе'}'),
      );
    } catch (e) {
      return (scan: scan, marking: HwResult(false, humanError(e)));
    }
  }
}

/// Тестовая печать — одна и та же в «Чековом принтере» и в подключении.
Future<void> printTestReceipt(ReceiptPrinter printer) => printer.printReceipt(ReceiptData(
      venueName: 'Тестовая печать',
      tableName: '—',
      employeeName: '—',
      closedAt: DateTime.now(),
      items: const [ReceiptLine('Тестовая строка', right: '0')],
      total: 0,
      paymentMethod: '—',
      footerNote: 'Если вы это видите — принтер настроен верно',
    ));

/// Что на этом устройстве уже проверено и когда (память устройства).
class HardwareMemory {
  HardwareMemory._();
  static const _key = 'zal_hw_check';
  static Map<String, ({bool ok, DateTime at})> marks = {};

  static Future<void> load() async {
    marks = {};
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_key);
      for (final e in (jsonDecode(raw ?? '{}') as Map).entries) {
        final v = e.value as Map;
        marks['${e.key}'] = (ok: v['ok'] == true, at: DateTime.fromMillisecondsSinceEpoch((v['at'] as num).toInt()));
      }
    } catch (_) {
      // Память испорчена — просто проверят ещё раз.
    }
  }

  static Future<void> set(String id, bool ok) async {
    marks[id] = (ok: ok, at: DateTime.now());
    try {
      await (await SharedPreferences.getInstance()).setString(
          _key, jsonEncode({for (final e in marks.entries) e.key: {'ok': e.value.ok, 'at': e.value.at.millisecondsSinceEpoch}}));
    } catch (_) {}
  }
}
