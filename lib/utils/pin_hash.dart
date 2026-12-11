import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:pointycastle/export.dart';

import '../services/app_scope.dart';

/// PIN сотрудника в базе хранится только хэшем: PBKDF2-HMAC-SHA256,
/// 20 000 итераций, соль — заведение. Соль общая на заведение, чтобы вход
/// оставался одним запросом «pinHash == …» (и без интернета — по копии на
/// устройстве), а PIN двух заведений не совпадали по хэшу.
///
/// Тот же расчёт — в кабинете (WebCrypto) и на сервере (демо-заведения):
/// менять параметры только синхронно во всех трёх местах.
class PinHash {
  PinHash._();

  static const iterations = 20000;

  static String saltFor(String tenantId) => 'zalpos-pin:$tenantId';

  static String hashSync(String pin, String tenantId) {
    final d = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
      ..init(Pbkdf2Parameters(Uint8List.fromList(utf8.encode(saltFor(tenantId))), iterations, 32));
    final out = d.process(Uint8List.fromList(utf8.encode(pin)));
    return out.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static String _run(List<String> a) => hashSync(a[0], a[1]);

  /// Хэш PIN для текущего заведения — в фоновом потоке, чтобы не дёргать
  /// экран ввода PIN.
  static Future<String> of(String pin) => compute(_run, [pin, AppScope.tenantId ?? 'single']);

  // ---------------------------------------------------------------- v2 (SaaS)
  // pinHash2: в соль добавлен секрет заведения (saas-gateway/pin-pepper.js).
  // Документы сотрудников читает и управляющий из кабинета, а PIN — 4–6 цифр:
  // без секрета хеш перебирается за секунды. Секрет есть только у касс
  // заведения и владельца/администратора (см. PinPepper).

  /// Секрет текущего заведения (null — ещё не получен; тогда только v1).
  static String? pepper;

  /// Сервер убрал старые хеши (все кассы обновлены) — v1 больше не пишем.
  static bool v1Off = false;

  static String hashSync2(String pin, String tenantId, String pepper) {
    final d = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
      ..init(Pbkdf2Parameters(Uint8List.fromList(utf8.encode('zalpos-pin2:$tenantId:$pepper')), iterations, 32));
    final out = d.process(Uint8List.fromList(utf8.encode(pin)));
    return out.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static String _run2(List<String> a) => hashSync2(a[0], a[1], a[2]);

  /// pinHash2 для текущего заведения или null, если секрета нет.
  static Future<String?> of2(String pin) async {
    final p = pepper;
    if (p == null || p.isEmpty) return null;
    return compute(_run2, [pin, AppScope.tenantId ?? 'single', p]);
  }

  /// Поля PIN для записи в документ сотрудника: pinHash2 (есть секрет) и,
  /// пока в заведении есть кассы старых версий, pinHash.
  static Future<Map<String, String>> fields(String pin) async {
    final v2 = await of2(pin);
    return {
      if (v2 != null) 'pinHash2': v2,
      if (v2 == null || !v1Off) 'pinHash': await of(pin),
    };
  }
}
