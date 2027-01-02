import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../build_info.dart';
import '../models/fiscal_receipt.dart';
import 'fiscal_failed.dart';
import 'fiscal_hub.dart';
import 'guest_receipt.dart';
import 'kassa_service.dart';
import 'net_status.dart';

/// Очередь чеков, которые не дошли до кассы (нет интернета у облачной
/// кассы, выключен регистратор). Чек хранится на устройстве и уходит сам:
/// при возврате связи и раз в минуту. Номер чека — id стола, касса по нему
/// отличает повтор от нового чека.
class FiscalQueue {
  FiscalQueue._();

  static const _key = 'fiscal_queue_v1';

  /// Сколько чеков ждут отправки — для плашки на экране зала.
  static final ValueNotifier<int> pending = ValueNotifier(0);

  static Timer? _timer;
  static bool _flushing = false;

  static void start() {
    if (_timer != null) return;
    if (FiscalHub.remote) return FiscalHub.watchPending(); // чеки айфона пробивает касса заведения
    FiscalHub.start();
    unawaited(_load().then((q) => pending.value = q.length));
    unawaited(FiscalFailed.start());
    NetStatus.online.addListener(() {
      if (NetStatus.online.value) unawaited(flush());
    });
    _timer = Timer.periodic(const Duration(minutes: 1), (_) => flush());
  }

  /// Отправить чек сейчас, а если касса недоступна — поставить в очередь.
  static Future<FiscalReceiptResult> send(FiscalReceipt receipt) async {
    if (FiscalHub.remote) return FiscalHub.send(receipt);
    // Регистратор в зале доступен и без интернета — его пробуем всегда.
    final kassa = kassaFor(receipt);
    final cloud = kassa is! LocalKkt;
    // Лежит только сервер ZalPOS — у онлайн-кассы свой, чек пробиваем.
    if (cloud && !NetStatus.online.value && !NetStatus.serverOnly.value) {
      await enqueue(receipt);
      return const FiscalReceiptResult.queued();
    }
    final result = await sendSafe(kassa, receipt);
    if (result.unreachable) {
      await enqueue(receipt);
      return const FiscalReceiptResult.queued();
    }
    if (kSaasMode) unawaited(GuestReceipt.saveFiscal(receipt, result));
    return result;
  }

  /// Касса не приняла чек с кодом товара (режим общепита: старая прошивка,
  /// нет «Общественного питания» в её настройках) — тот же чек без кодов, как
  /// было раньше: продажа без кассового чека хуже. Кассир увидит [noCodes].
  static Future<FiscalReceiptResult> sendSafe(KassaService kassa, FiscalReceipt receipt) async {
    final result = await kassa.sendReceipt(receipt);
    if (result.success || result.unreachable || !receipt.hasHoreca) return result;
    final plain = await kassa.sendReceipt(receipt.withoutHoreca());
    if (!plain.success) return plain.unreachable ? plain : result;
    noCodes.value = result.errorMessage ?? 'без описания';
    return plain;
  }

  /// Почему касса не приняла код товара; null — таких чеков не было.
  static final ValueNotifier<String?> noCodes = ValueNotifier(null);

  static Future<List<Map<String, dynamic>>> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null) return [];
      return [for (final e in jsonDecode(raw) as List) Map<String, dynamic>.from(e as Map)];
    } catch (_) {
      return [];
    }
  }

  static Future<void> _save(List<Map<String, dynamic>> q) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(q));
    pending.value = q.length;
  }

  static Future<void> enqueue(FiscalReceipt receipt) async {
    final q = await _load();
    q.removeWhere((e) => (e['receipt'] as Map?)?['receiptId'] == receipt.receiptId);
    q.add({'receipt': receipt.toJson(), 'queuedAt': DateTime.now().toIso8601String()});
    await _save(q);
  }

  static Future<void> flush() async {
    if (_flushing) return;
    _flushing = true;
    try {
      var q = await _load();
      // Кассы, которые в этот раз не ответили: у двух юрлиц они свои, и
      // молчащая касса одного не должна держать чеки другого.
      final silent = <String>{};
      String entityOf(Map<String, dynamic> e) => ((e['receipt'] as Map?)?['entity'] ?? '').toString();
      while (true) {
        final entry = q.where((e) => !silent.contains(entityOf(e))).firstOrNull;
        if (entry == null) break;
        final receipt = FiscalReceipt.fromJson(Map<String, dynamic>.from(entry['receipt'] as Map));
        final result = await sendSafe(kassaFor(receipt), receipt);
        if (result.unreachable) {
          silent.add(entityOf(entry));
          continue;
        }
        q = await _load();
        q.removeWhere((e) => (e['receipt'] as Map?)?['receiptId'] == receipt.receiptId);
        await _save(q);
        // Касса отклонила (ошибка в данных, а не связь) — сам не пробьётся.
        if (kSaasMode && result.success) await GuestReceipt.saveFiscal(receipt, result);
        if (!result.success) await FiscalFailed.fromQueue(receipt, result.errorMessage ?? 'без описания');
      }
    } catch (_) {
      // Следующая попытка — по таймеру или при возврате связи.
    } finally {
      _flushing = false;
    }
  }
}
