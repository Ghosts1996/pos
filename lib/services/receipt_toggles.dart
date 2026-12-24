import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Тумблеры чека на экране оплаты (SaaS): как кассир оставил, так и откроется
/// в следующий раз — и после перезапуска кассы. Память устройства
/// `zal_receipt_toggles`: у кассы с принтером и у телефона официанта — свои.
///
/// Вместе с выбором хранится значение по умолчанию, при котором его сделали.
/// Умолчание сменилось (подключили онлайн-кассу, поменяли «Интеграции») —
/// прежний выбор больше не действует: иначе подключённая касса молча не
/// пробивала бы чеки, потому что тумблер выключили, когда её ещё не было.
class ReceiptToggles {
  ReceiptToggles._();

  static const printed = 'print', splitHookah = 'split', fiscal = 'fiscal', fields = 'fields';
  static const _pref = 'zal_receipt_toggles';
  static final Map<String, List<bool>> _saved = {};

  static Future<void> load() async {
    _saved.clear();
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_pref);
      if (raw == null) return;
      (jsonDecode(raw) as Map<String, dynamic>).forEach((k, v) {
        if (v is List && v.length == 2 && v.every((x) => x is bool)) _saved[k] = v.cast<bool>();
      });
    } catch (_) {
      // Память недоступна или испорчена — тумблеры стоят по умолчанию.
    }
  }

  /// Положение тумблера: запомненное или [byDefault].
  static bool get(String key, {required bool byDefault}) {
    final v = _saved[key];
    return v != null && v[1] == byDefault ? v[0] : byDefault;
  }

  static Future<void> set(String key, bool value, {required bool byDefault}) async {
    _saved[key] = [value, byDefault];
    try {
      await (await SharedPreferences.getInstance()).setString(_pref, jsonEncode(_saved));
    } catch (_) {
      // До перезапуска выбор помнит сама касса.
    }
  }
}
