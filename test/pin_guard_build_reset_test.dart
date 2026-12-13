import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/pin_guard.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('пауза за неверные PIN прошлой версии кассы снимается после обновления', () async {
    if (!kSaasMode) return;
    final until = DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({'pin_guard_fails': 9, 'pin_guard_until': until});
    PinGuard.instance.resetForTest();
    expect(await PinGuard.instance.remaining(), Duration.zero);
    // В той же версии счётчик живёт как раньше.
    SharedPreferences.setMockInitialValues({'pin_guard_fails': 9, 'pin_guard_until': until, 'pin_guard_build': kBuildNumber});
    PinGuard.instance.resetForTest();
    expect(await PinGuard.instance.remaining() > Duration.zero, isTrue);
  });
}
