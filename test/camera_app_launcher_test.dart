import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/camera_app_launcher.dart';

void main() {
  test('установленное приложение камеры открывается сразу, без магазина', () async {
    final asked = <String>[];
    final old = launchInstalledApp;
    launchInstalledApp = (pkg) async {
      asked.add(pkg);
      return true;
    };
    addTearDown(() => launchInstalledApp = old);
    expect(await openCameraApp(cameraOfficialApp('tapo')!), isTrue);
    expect(asked, ['com.tplink.iot']);
  });

  test('ссылка запуска — с пакетом, без выбора из всех приложений', () {
    final u = appLaunchUri('com.tplink.iot');
    expect(u, contains('package=com.tplink.iot'));
    expect(u, contains('category=android.intent.category.LAUNCHER'));
    expect(u, startsWith('intent:#Intent;'));
    expect(u, endsWith(';end'));
  });
}
