import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/employee.dart';
import '../../utils/constants.dart';
import '../../utils/pin_hash.dart';
import '../app_scope.dart';
import '../firestore_service.dart' show FirestoreService, PinKeyMissingException;
import '../gateway_api.dart';
import '../pin_guard.dart';

/// PIN на веб-кассе (айфон) проверяет сервер (saas-gateway/web-devices.js):
/// память страницы читается с компьютера, и по секрету заведения PIN
/// администратора перебрали бы за минуты. Неверные попытки тоже считает он.
///
/// Без интернета входят те, кто уже входил на этом айфоне, — по отметке,
/// которая годится только здесь. Администраторов на устройстве не запоминаем:
/// их PIN нужен для возвратов и долгов.
class WebPin {
  WebPin._();

  static bool get enabled => kIsWeb || debugOn;

  @visibleForTesting
  static bool debugOn = false;

  static String get _key => 'zal_web_pins_${AppScope.tenantId}';

  static Future<Employee?> find(String pin) async {
    final Map<String, dynamic> r;
    try {
      r = await GatewayApi.post('pinCheck', {'pin': pin}, const Duration(seconds: 12));
    } on GatewayOffline {
      return _offline(pin);
    } on GatewayException catch (e) {
      throw WebPinProblem(e.message);
    }
    if (r['locked'] == true) {
      final wait = Duration(milliseconds: (r['waitMs'] as num?)?.toInt() ?? 60000);
      await PinGuard.instance.adopt(wait, (r['fails'] as num?)?.toInt() ?? PinGuard.freeTries);
      throw WebPinProblem('Слишком много неверных PIN. Подождите ${PinGuard.waitText(wait)}');
    }
    final id = r['employeeId'];
    if (r['ok'] != true || id is! String) return null;
    final e = await FirestoreService().employeeById(id);
    if (e != null) await _remember(e, pin);
    return e;
  }

  static Future<Map<String, dynamic>> _load(SharedPreferences p) async {
    try {
      return Map<String, dynamic>.from(jsonDecode(p.getString(_key) ?? '{}') as Map);
    } catch (_) {
      return {};
    }
  }

  static String _hash(String pin, String salt) => PinHash.hashSync(pin, 'web:$salt');

  static Future<void> _remember(Employee e, String pin) async {
    final p = await SharedPreferences.getInstance();
    final m = await _load(p);
    final people = Map<String, dynamic>.from(m['people'] as Map? ?? const {});
    if (e.role == AppConstants.roleAdmin) {
      people.remove(e.id);
    } else {
      final rnd = Random.secure();
      m['salt'] ??= [for (var i = 0; i < 16; i++) rnd.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
      people[e.id] = _hash(pin, m['salt'] as String);
    }
    m['people'] = people;
    await p.setString(_key, jsonEncode(m));
  }

  static Future<Employee?> _offline(String pin) async {
    final m = await _load(await SharedPreferences.getInstance());
    final people = m['people'] as Map? ?? const {};
    if (people.isNotEmpty) {
      final h = _hash(pin, '${m['salt']}');
      for (final x in people.entries) {
        if (x.value != h) continue;
        final e = await FirestoreService().employeeById('${x.key}');
        // Повысили до администратора — без связи уже не пускаем.
        if (e != null && e.role != AppConstants.roleAdmin) return e;
      }
    }
    throw WebPinProblem('Нет интернета. Без него на айфон входят те, кто уже входил здесь, кроме администратора');
  }
}

/// Проверить PIN не удалось — это не «неверный PIN», попытка не считается.
class WebPinProblem extends PinKeyMissingException {
  WebPinProblem(this.text) : super(text);
  final String text;
  @override
  String toString() => text;
}
