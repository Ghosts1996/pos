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

  test('стол и список блюд в истории визитов (осетинский)', () async {
    SharedPreferences.setMockInitialValues({});
    await GuestLang.instance.set('os');
    final g = GuestLang.instance;
    expect(g.tr('Стол 4'), 'Стъол 4');
    expect(g.tr('Стол 6 (VIP)'), 'Стъол 6 (VIP)');
    expect(g.tr('07.12.2026 · Стол 4'), '07.12.2026 · Стъол 4');
    GuestLang.venueFallback = (t) => t == 'Цезарь' ? 'Цезарь (os)' : null;
    expect(g.tr('Цезарь ×1, Неизвестное ×2'), 'Цезарь (os) ×1, Неизвестное ×2');
    expect(g.tr('Неизвестное ×2'), 'Неизвестное ×2');
    expect(g.tr('Чаевые').contains('Чаевые'), false);
    GuestLang.venueFallback = null;
    GuestLang.instance.debugCode = 'ru';
  });

  test('правила заведения в несколько строк — по строке', () async {
    SharedPreferences.setMockInitialValues({});
    await GuestLang.instance.set('es');
    final g = GuestLang.instance;
    const m = {'Вход строго с 18 лет!': 'Entrada solo mayores de 18.', 'Можно приносить свою еду.': 'Se puede traer comida.'};
    GuestLang.venueFallback = (t) => m[t];
    expect(g.tr('Вход строго с 18 лет!\n- Можно приносить свою еду.\nЧто-то без перевода'),
        'Entrada solo mayores de 18.\n- Se puede traer comida.\nЧто-то без перевода');
    expect(g.tr('Сменить номер можно только через администратора').contains('администратора'), false);
    GuestLang.venueFallback = null;
    GuestLang.instance.debugCode = 'ru';
  });
}
