import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../build_info.dart';
import 'app_scope.dart';
import 'chestny_znak_api_service.dart';
import 'egais_service.dart';
import 'kassa_service.dart';
import 'payment_terminal_service.dart';
import 'printer_service.dart';

/// Настройки оборудования заведения (settings/integrations) — живьём, только
/// SaaS. Раньше касса читала их один раз при запуске: онлайн-кассу подключили
/// на одном устройстве, а остальные до перезапуска считали, что её нет, и
/// закрывали оплаченные счета без кассового чека. То же — если в момент
/// запуска не было связи.
class LiveIntegrations {
  LiveIntegrations._();

  static StreamSubscription<Object?>? _sub;
  static Timer? _again;
  static final Map<String, String> _seen = {};

  /// Растёт, когда поменялась касса или терминал: открытый экран оплаты
  /// пересматривает, пробивать ли чек.
  static final ValueNotifier<int> changes = ValueNotifier(0);

  static void watch() {
    if (!kSaasMode) return;
    _sub?.cancel();
    _again?.cancel();
    _seen.clear();
    try {
      _sub = AppScope.col('settings').doc('integrations').snapshots().listen(
            (d) => d.data() == null ? null : apply(d.data()!),
            onError: (Object _) => _retry(),
          );
    } catch (_) {
      _retry(); // заведение ещё не выбрано
    }
  }

  static void _retry() {
    _again?.cancel();
    _again = Timer(const Duration(seconds: 20), watch);
  }

  @visibleForTesting
  static void stop() {
    _sub?.cancel();
    _again?.cancel();
    _seen.clear();
  }

  /// Пересобирает только то, что поменялось: терминал не должен
  /// пересоздаться посреди оплаты оттого, что поправили принтер.
  static void apply(Map<String, dynamic> data) {
    bool changed(String group, bool Function(String key) mine) {
      final keys = data.keys.where(mine).toList()..sort();
      final now = jsonEncode([for (final k in keys) [k, data[k]]], toEncodable: (v) => '$v');
      if (_seen[group] == now) return false;
      _seen[group] = now;
      return true;
    }

    var money = false;
    if (changed('kassa', (k) => k.startsWith('kassa') && k != 'kassaPrints' || k == 'deliveryAutoFiscal')) {
      kassaService = buildKassaService({'kassa2': null, ...data});
      money = true;
    }
    if (changed('terminal', (k) => k.startsWith('terminal'))) {
      paymentTerminalService = buildTerminalService(data);
      money = true;
    }
    if (changed('egais', (k) => k.startsWith('egais') || k.startsWith('utm'))) activeEgaisService = buildEgaisService(data);
    if (changed('cz', (k) => k.startsWith('cz'))) applyChestnyZnakSettings(data);
    // Всё остальное — печать, ящик, сигналы, агрегаторы.
    if (changed('print', (k) => !RegExp('^(kassa(?!Prints)|terminal|egais|utm|cz)').hasMatch(k))) applyPrinterSettings(data);
    if (money) changes.value++;
  }
}
