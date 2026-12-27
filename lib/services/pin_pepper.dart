import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:shared_preferences/shared_preferences.dart';

import '../build_info.dart';
import '../utils/pin_hash.dart';
import 'app_scope.dart';
import 'gateway_api.dart';

/// Секрет заведения для хеша PIN (pinHash2, saas-gateway/pin-pepper.js).
///
/// Только SaaS. Секрет хранится в памяти устройства — вход по PIN без
/// интернета работает как раньше; с сервера обновляется в фоне. Касса
/// получает его как подключённое устройство заведения.
class PinPepper {
  PinPepper._();

  static const _prefix = 'zal_pin_pepper_';
  static Future<void>? _loading;
  static String? _loadedFor;

  /// Почему секрет не получен (текст для кассира), null — получен или не просили.
  static String? lastError;

  /// Секрет из памяти устройства (сразу) + обновление с сервера (в фоне).
  /// [wait] — дождаться ответа сервера (не дольше 6 с), если в памяти пусто.
  static Future<void> ensure({bool wait = false}) async {
    if (!kSaasMode || kIsWeb) return; // веб-касса: PIN проверяет сервер (WebPin)
    final t = AppScope.tenantId;
    if (t == null || t.isEmpty) return;
    if (_loadedFor != t) {
      PinHash.pepper = null;
      PinHash.v1Off = false;
      try {
        final prefs = await SharedPreferences.getInstance();
        final saved = prefs.getString('$_prefix$t') ?? '';
        if (saved.isNotEmpty) PinHash.pepper = saved;
        PinHash.v1Off = prefs.getBool('$_prefix${t}_v1off') ?? false;
      } catch (_) {}
      _loadedFor = t;
      _loading = null;
    }
    _loading ??= _fetch(t);
    if (wait && PinHash.pepper == null) {
      await _loading!.timeout(const Duration(seconds: 6), onTimeout: () {});
    }
  }

  static Future<void> _fetch(String t) async {
    try {
      final r = await GatewayApi.post('pinPepper', {'tenantId': t}, const Duration(seconds: 15));
      final p = (r['pepper'] ?? '').toString();
      if (p.length < 32 || AppScope.tenantId != t) {
        lastError = 'сервер не прислал ключ PIN';
        _loading = null;
        return;
      }
      lastError = null;
      PinHash.pepper = p;
      PinHash.v1Off = r['v1Off'] == true;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_prefix$t', p);
      await prefs.setBool('$_prefix${t}_v1off', PinHash.v1Off);
    } catch (e) {
      lastError = e is GatewayException ? e.message : e.toString();
      // Нет связи или старый сервер — работаем по сохранённому (или по v1);
      // следующая попытка — при следующем входе.
      _loading = null;
    }
  }

  /// Спросить сервер заново (не дольше 8 с). true — секрет изменился или
  /// появился: PIN стоит проверить ещё раз.
  static Future<bool> refresh() async {
    if (!kSaasMode) return false;
    final t = AppScope.tenantId;
    if (t == null || t.isEmpty) return false;
    final before = PinHash.pepper;
    _loadedFor = t;
    _loading = _fetch(t);
    await _loading!.timeout(const Duration(seconds: 8), onTimeout: () {});
    final now = PinHash.pepper;
    return now != null && now.isNotEmpty && now != before;
  }

  /// Для тестов.
  static void resetForTest() {
    _loading = null;
    _loadedFor = null;
    PinHash.pepper = null;
    PinHash.v1Off = false;
  }
}
