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
  final tries = <Uri>[
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) ...[
      Uri.parse('market://launch?id=$pkg'),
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
