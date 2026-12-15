import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/i18n/guest_lang.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('заглавные, запятая, тексты заведения', () async {
    SharedPreferences.setMockInitialValues({});
    await GuestLang.instance.set('es');
    final g = GuestLang.instance;
    expect(g.tr('Доброй ночи,'), 'Buenas noches,');
    expect(g.tr('БЫСТРЫЕ ДЕЙСТВИЯ'), 'ACCIONES RÁPIDAS');
    expect(g.tr('Главная') != 'Главная', true);
    GuestLang.venueFallback = (t) => t == 'Можно приносить свою еду.' ? 'Se puede traer comida.' : null;
    expect(g.tr('Можно приносить свою еду.'), 'Se puede traer comida.');
    GuestLang.venueFallback = null;
    GuestLang.instance.debugCode = 'ru';
  });
}
