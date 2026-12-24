import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Деньги, которые терминал (или QR на кассе) уже списал, а чек ещё не закрыт
/// (SaaS). Раньше об этом помнил только открытый экран оплаты: телефон сел,
/// касса перезапустилась, кассир вышел — и с гостя могли взять второй раз.
/// Память устройства `zal_terminal_held`, по номеру счёта, сутки.
class TerminalHeld {
  final double amount;
  final List<String> banks;
  final DateTime at;
  const TerminalHeld(this.amount, this.banks, this.at);

  static const _pref = 'zal_terminal_held';
  static const _keep = Duration(hours: 24);

  static Future<Map<String, dynamic>> _all(SharedPreferences p) async {
    try {
      final raw = p.getString(_pref);
      final m = raw == null ? <String, dynamic>{} : (jsonDecode(raw) as Map<String, dynamic>);
      final old = DateTime.now().subtract(_keep).millisecondsSinceEpoch;
      m.removeWhere((_, v) => v is! Map || ((v['at'] as num?) ?? 0) < old);
      return m;
    } catch (_) {
      return {};
    }
  }

  static Future<TerminalHeld?> of(String sessionId) async {
    try {
      final v = (await _all(await SharedPreferences.getInstance()))[sessionId];
      final sum = v is Map ? ((v['sum'] as num?) ?? 0).toDouble() : 0.0;
      if (sum < 0.005) return null;
      return TerminalHeld(
        sum,
        [for (final b in (v['banks'] as List? ?? const [])) '$b'],
        DateTime.fromMillisecondsSinceEpoch((v['at'] as num).toInt()),
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> save(String sessionId, double amount, Iterable<String> banks) async {
    try {
      final p = await SharedPreferences.getInstance();
      final m = await _all(p);
      m[sessionId] = {'sum': amount, 'banks': banks.toList(), 'at': DateTime.now().millisecondsSinceEpoch};
      await p.setString(_pref, jsonEncode(m));
    } catch (_) {
      // Память недоступна — помнит сам экран оплаты.
    }
  }

  static Future<void> clear(String sessionId) async {
    try {
      final p = await SharedPreferences.getInstance();
      final m = await _all(p);
      if (m.remove(sessionId) != null) await p.setString(_pref, jsonEncode(m));
    } catch (_) {
      // Через сутки запись уберётся сама.
    }
  }
}
