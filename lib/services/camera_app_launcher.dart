import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';

/// Официальное приложение камеры: название и пакет Android.
class CameraOfficialApp {
  final String name;
  final String androidPackage;
  const CameraOfficialApp(this.name, this.androidPackage);
}

/// Марка камеры (id из kCameraVendors) → её официальное приложение.
const kCameraOfficialApps = <String, CameraOfficialApp>{
  'tapo': CameraOfficialApp('Tapo', 'com.tplink.iot'),
  'vigi': CameraOfficialApp('VIGI', 'com.tplink.vigi'),
  'xiaomi': CameraOfficialApp('Mi Home', 'com.xiaomi.smarthome'),
  'aqara': CameraOfficialApp('Aqara Home', 'com.lumiunited.aqarahome.play'),
  'reolink': CameraOfficialApp('Reolink', 'com.mcu.reolink'),
  'ezviz-cloud': CameraOfficialApp('EZVIZ', 'com.ezviz'),
  'imou-cloud': CameraOfficialApp('Imou Life', 'com.mm.android.smartlifeiot'),
  'hikvision': CameraOfficialApp('Hik-Connect', 'com.connect.enduser'),
  'ltv': CameraOfficialApp('Hik-Connect', 'com.connect.enduser'),
  'annke': CameraOfficialApp('Hik-Connect', 'com.connect.enduser'),
  'dahua': CameraOfficialApp('DMSS', 'com.mm.android.DMSS'),
  'rvi': CameraOfficialApp('DMSS', 'com.mm.android.DMSS'),
  'xmeye': CameraOfficialApp('XMEye', 'com.mobile.myeye'),
  'eufy': CameraOfficialApp('Eufy Security', 'com.oceanwing.battery.cam'),
};

/// Официальное приложение камеры этой марки (или null).
CameraOfficialApp? cameraOfficialApp(String vendor) => kCameraOfficialApps[vendor.trim().toLowerCase()];

/// Открыть официальное приложение камеры: установлено — оно само,
/// нет — страница в магазине приложений. Тесты подменяют.
Future<bool> Function(CameraOfficialApp app) openCameraApp = (app) async {
  final pkg = app.androidPackage;
  // Установлено — открываем само приложение (MAIN/LAUNCHER нужного
  // пакета). Раньше первым шёл market://launch — AppGallery и RuStore
  // открывали на нём страницу в магазине, даже если приложение стоит.
  if (await launchInstalledApp(pkg)) return true;
  final tries = <Uri>[
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) ...[
      Uri.parse('rustore://apps.rustore.ru/app/$pkg'),
      Uri.parse('appmarket://details?id=$pkg'),
      Uri.parse('market://details?id=$pkg'),
    ],
    Uri.parse('https://play.google.com/store/apps/details?id=$pkg'),
  ];
  for (final u in tries) {
    try {
      if (await launchUrl(u, mode: LaunchMode.externalApplication)) return true;
    } catch (_) {}
  }
  return false;
};

/// Запустить установленное приложение по пакету (только Android). Нет его —
/// false (система отвечает ошибкой «не найдено», касса не падает).
///
/// Именно через intent-ссылку (`parseAndLaunch`): обычный `launch()` пакета
/// сначала проверяет, «видит» ли касса приложение, а на Android 11+ чужие
/// приложения без особого разрешения не видны — пакет снимался, и система
/// показывала выбор из всех приложений телефона (видео владельца 11.12.2026).
Future<bool> Function(String androidPackage) launchInstalledApp = (pkg) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
  if (!RegExp(r'^[A-Za-z][\w.]{2,120}$').hasMatch(pkg)) return false;
  try {
    await AndroidIntent.parseAndLaunch(appLaunchUri(pkg));
    return true;
  } catch (_) {
    return false;
  }
};

/// Intent-ссылка «открыть приложение пакета»: главный экран приложения,
/// новая задача (FLAG_ACTIVITY_NEW_TASK).
String appLaunchUri(String pkg) =>
    'intent:#Intent;action=android.intent.action.MAIN;category=android.intent.category.LAUNCHER;'
    'launchFlags=0x10000000;package=$pkg;end';
