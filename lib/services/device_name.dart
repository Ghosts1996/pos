import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:shared_preferences/shared_preferences.dart';

import '../build_info.dart';
import 'app_auth.dart';
import 'app_scope.dart';
import 'web/web_host.dart';
import 'win/win_kind.dart';

/// Что это за устройство. Те же четыре слова — на кассе, в кабинете и у
/// владельца платформы (DEVICE_KINDS в saas/console/console.js).
enum DeviceKind {
  phone('Телефон'),
  tablet('Планшет'),
  mono('Моноблок'),
  pc('Компьютер');

  const DeviceKind(this.word);
  final String word;

  static DeviceKind? of(Object? v) => values.where((k) => k.name == v).firstOrNull;
}

/// Вид и имя этого устройства для других касс и кабинета.
class DeviceName {
  DeviceName._();
  static const _auto = 'zal_device_kind', _own = 'zal_device_kind_own';

  static String get os => kIsWeb ? WebHost.device : Platform.isWindows ? 'Windows' : Platform.isAndroid ? 'Android' : '';

  /// Тесты подменяют.
  static DeviceKind? debugKind;

  /// Какие виды бывают у этой системы: выбирать вручную — только из них.
  static List<DeviceKind> get choices => !kIsWeb && Platform.isWindows
      ? const [DeviceKind.mono, DeviceKind.pc, DeviceKind.tablet]
      : const [DeviceKind.phone, DeviceKind.tablet, DeviceKind.mono];

  static DeviceKind? webKind(String model) =>
      switch (model) { 'iPhone' => DeviceKind.phone, 'iPad' => DeviceKind.tablet, 'Mac' => DeviceKind.pc, _ => null };

  /// Телефон или планшет — по короткой стороне экрана; большой экран
  /// (от 14 дюймов) у Android — кассовый моноблок.
  static DeviceKind byScreen(double shortestSide) =>
      shortestSide >= 900 ? DeviceKind.mono : shortestSide >= 600 ? DeviceKind.tablet : DeviceKind.phone;

  /// Запомнить вид: служба кассы экрана не видит и сама телефон от планшета
  /// не отличит. Вызывает окно кассы при запуске.
  static Future<void> remember() async {
    try {
      DeviceKind? k;
      if (kIsWeb) {
        k = webKind(WebHost.device);
      } else if (Platform.isAndroid) {
        final v = PlatformDispatcher.instance.views.firstOrNull;
        if (v != null && !v.display.size.isEmpty) k = byScreen(v.display.size.shortestSide / v.display.devicePixelRatio);
      } else if (Platform.isWindows) {
        k = winIsMonoblock() ? DeviceKind.mono : DeviceKind.pc;
      }
      if (k != null) await (await SharedPreferences.getInstance()).setString(_auto, k.name);
    } catch (_) {}
  }

  /// null — ещё не знаем.
  static Future<DeviceKind?> kind() async {
    if (debugKind != null) return debugKind;
    try {
      final p = await SharedPreferences.getInstance();
      return DeviceKind.of(p.getString(_own)) ?? DeviceKind.of(p.getString(_auto)) ?? (kIsWeb ? webKind(WebHost.device) : Platform.isWindows ? DeviceKind.pc : null);
    } catch (_) {
      return !kIsWeb && Platform.isWindows ? DeviceKind.pc : null;
    }
  }

  /// Касса определила неверно — поправили вручную.
  static Future<void> choose(DeviceKind k) async {
    await (await SharedPreferences.getInstance()).setString(_own, k.name);
    await report();
  }

  /// Показать вид в кабинете («Устройства»).
  static Future<void> report() async {
    if (!kSaasMode || AppScope.tenantId == null || AppScope.isDemo) return;
    try {
      final k = await kind(), uid = AppAuth.instance.currentUser?.uid ?? '';
      if (k == null || uid.isEmpty) return;
      await AppScope.col('devices').doc(uid).update({'deviceKind': k.name});
    } catch (_) {}
  }

  /// «Моноблок Windows», «Телефон Android».
  static String title(DeviceKind? k, String os) => os == 'iPhone' ? 'Айфон' : os == 'iPad' ? 'Айпад' : '${k?.word ?? 'Устройство'}${os.isEmpty ? '' : ' $os'}';

  static String? _given;
  static String _givenFor = '';

  /// «Касса бар, планшет Android»; имени нет — «Планшет Android».
  static Future<String> label() async {
    final k = await kind();
    if (!kSaasMode) return title(k, os);
    final uid = AppAuth.instance.currentUser?.uid ?? '', t = AppScope.tenantId ?? '';
    if (uid.isNotEmpty && t.isNotEmpty && _givenFor != '$t/$uid') {
      try {
        final d = await AppScope.col('devices').doc(uid).get().timeout(const Duration(seconds: 5));
        _given = '${d.data()?['deviceName'] ?? ''}'.trim();
        _givenFor = '$t/$uid';
      } catch (_) {}
    }
    return withName(_given ?? '', k, os);
  }

  /// Имя уже говорит, что это («Планшет у бара»), — второй раз не пишем.
  static String withName(String name, DeviceKind? k, String os) {
    final what = title(k, os);
    if (name.isEmpty) return what;
    if (k != null && name.toLowerCase().contains(k.word.toLowerCase())) return name;
    return '$name, ${what[0].toLowerCase()}${what.substring(1)}';
  }
}
