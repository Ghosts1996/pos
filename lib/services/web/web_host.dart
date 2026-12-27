import 'dart:async';

import 'package:flutter/foundation.dart';

import 'web_host_stub.dart' if (dart.library.js_interop) 'web_host_web.dart' as host;

/// Веб-касса на айфоне и айпаде: то, что умеет только страница вокруг
/// приложения (web/boot.js). На Android и Windows ничего не делает.
class WebHost {
  WebHost._();

  /// «iPhone», «iPad», «Mac» или пусто.
  static String get device => kIsWeb ? host.device() : '';

  /// Код заведения из его ссылки (…/kassa/?v=<код>).
  static String get venue => kIsWeb ? host.venue() : '';

  /// Память одна на все вкладки: вторая открытая касса отправляла бы те же
  /// записи ещё раз. false — касса уже открыта в другом окне.
  static Future<bool> takeOver() async => !kIsWeb || await host.takeOver();

  /// Вышла новая версия, и она уже скачана.
  static final ValueNotifier<bool> updateReady = ValueNotifier(false);

  static void start() {
    if (!kIsWeb) return;
    host.onUpdate(() => updateReady.value = true);
    // Касса открыта сутками — о новой версии спрашиваем сами, раз в полчаса.
    Timer.periodic(const Duration(minutes: 30), (_) => unawaited(host.checkUpdate()));
  }

  /// Спросить сервер о новой версии сейчас.
  static Future<void> checkUpdate() async {
    if (kIsWeb) await host.checkUpdate();
  }

  /// Звук события: у страницы нет уведомлений айфона, пока она не на экране.
  static void beep({required bool urgent}) {
    if (kIsWeb) host.beep(urgent);
  }

  /// Отдать файл через «Поделиться».
  static Future<void> saveFile(String name, String text, String type) async {
    if (kIsWeb) await host.saveFile(name, text, type);
  }

  /// Открыть новую версию (страница перезагрузится).
  static void applyUpdate() {
    if (kIsWeb) host.applyUpdate();
  }
}
