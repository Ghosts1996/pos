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
}
