import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/bar/bar_ingredients.dart';
import 'package:hookah_pos/services/bar/bar_shelf.dart';
import 'package:hookah_pos/services/bar/cocktail_engine.dart';
import 'package:hookah_pos/services/bar/cocktails.dart';
import 'package:hookah_pos/services/bar/wine_pairing.dart';
import 'package:hookah_pos/utils/constants.dart';

// «Барная полка»: справочник коктейлей, подбор из того, что на полке,
// просьба гостя словами, вино к блюду и разбор ответа распознавания.
void main() {
  test('коктейлей больше 120, названия и id не повторяются', () {
    expect(kCocktails.length, greaterThanOrEqualTo(120));
    expect(kCocktails.map((c) => c.name).toSet().length, kCocktails.length);
    expect(kCocktails.map((c) => c.id).toSet().length, kCocktails.length);
    expect(kCocktails.where((c) => c.alcoholFree).length, greaterThanOrEqualTo(10));
  });

  test('каждый латинский ключ состава есть в справочнике, у рецепта есть всё нужное', () {
    final latin = RegExp(r'^[a-z_]+$');
    for (final c in kCocktails) {
      expect(c.ingredients, isNotEmpty, reason: c.name);
      expect(c.pitch.trim(), isNotEmpty, reason: c.name);
      expect(c.garnish.trim(), isNotEmpty, reason: c.name);
      for (final t in c.tags) {
        expect(kCocktailTags.containsKey(t), isTrue, reason: '${c.name}: тег $t');
      }
      for (final i in c.ingredients) {
        if (latin.hasMatch(i.key)) {
          expect(barIngredient(i.key), isNotNull, reason: '${c.name}: ${i.key}');
        }
      }
      // Безалкогольный — без крепкого и вина.
      if (c.alcoholFree) {
        for (final i in c.ingredients) {
          final g = barIngredient(i.key)?.group;
          expect(g == BarGroup.spirit || g == BarGroup.liqueur || g == BarGroup.aperitif || g == BarGroup.wine, isFalse, reason: '${c.name}: ${i.key}');
        }
      }
    }
  });

  test('разбор пропорций: мл, дэши, долить, по желанию', () {
    final ings = parseSpec('gin 50|lime_juice 25|sugar_syrup 15|angostura 2d|soda top|mint? 6');
    expect(ings.map((i) => i.key), ['gin', 'lime_juice', 'sugar_syrup', 'angostura', 'soda', 'mint']);
    expect(ings[0].ml, 50);
    expect(ings[0].amount, '50 мл');
    expect(ings[3].amount, contains('дэш'));
    expect(ings[4].amount, contains('долить'));
    expect(ings.last.optional, isTrue);
  });

  test('подбор: только то, что можно приготовить, и «не хватает одного»', () {
    final have = CocktailEngine.haveFrom([
      (kind: 'gin', inStock: true),
      (kind: 'tonic', inStock: true),
      (kind: 'vodka', inStock: false),
    ]);
    expect(have, containsAll(['gin', 'tonic', 'lime_juice', 'soda']));
    expect(have.contains('vodka'), isFalse);
    final ready = CocktailEngine.match(have: have);
    expect(ready, isNotEmpty);
    for (final m in ready) {
      expect(m.missing, isEmpty, reason: m.cocktail.name);
      expect(m.cocktail.ingredients.where((i) => !i.optional).every((i) => CocktailEngine.available(i.key, have)), isTrue);
    }
    expect(ready.any((m) => m.cocktail.ingredients.any((i) => i.key == 'gin')), isTrue);
    final one = CocktailEngine.match(have: have, maxMissing: 1);
    expect(one.length, greaterThan(ready.length));
    expect(one.every((m) => m.missing.length <= 1), isTrue);
    // Готовые — первыми.
    final firstMissing = one.indexWhere((m) => m.missing.isNotEmpty);
    expect(one.skip(firstMissing).every((m) => m.missing.isNotEmpty), isTrue);
  });

  test('пустая полка — только коктейли из базовых продуктов', () {
    final have = CocktailEngine.haveFrom(const []);
    for (final m in CocktailEngine.match(have: have)) {
      for (final i in m.cocktail.ingredients.where((i) => !i.optional)) {
        expect(barIngredient(i.key) == null || kBarStaples.contains(i.key), isTrue, reason: '${m.cocktail.name}: ${i.key}');
      }
    }
  });

  test('просьба гостя словами', () {
    final w = CocktailEngine.parseWish('кислое на джине, без апельсина');
    expect(w.tags, contains('sour'));
    expect(w.want, contains('gin'));
    final have = {for (final i in kBarIngredients) i.key};
    final list = CocktailEngine.match(have: have, wish: w);
    expect(list, isNotEmpty);
    for (final m in list) {
      final keys = m.cocktail.ingredients.map((i) => i.key).toSet();
      expect(keys.contains('gin'), isTrue);
      expect(m.cocktail.tags.contains('sour'), isTrue);
      for (final a in w.avoid) {
        expect(keys.contains(a), isFalse);
      }
    }
    final na = CocktailEngine.parseWish('что-нибудь безалкогольное');
    expect(na.tags, contains('na'));
    final naList = CocktailEngine.match(have: have, wish: na);
    expect(naList, isNotEmpty);
    expect(naList.every((m) => m.cocktail.alcoholFree), isTrue);
  });

  test('вид напитка по названию с этикетки', () {
    expect(kindOfName('Beefeater London Dry Gin'), 'gin');
    expect(kindOfName('Водка Царская'), 'vodka');
    expect(kindOfName('Campari'), 'campari');
    expect(kindOfName('Просекко Martini'), 'sparkling');
    expect(kindOfName('Что-то непонятное'), '');
  });

  test('вино к блюду: стейк — красное, рыба — белое, бутылки с полки', () {
    final dishes = WinePairing.dishesOf(['Стейк рибай', 'Дорадо на гриле', 'Кола']);
    expect(dishes.map((d) => d.id), containsAll(['steak', 'fish']));
    final shelf = [(kind: 'wine_red_full', name: 'Каберне'), (kind: 'wine_white_rich', name: 'Шардоне'), (kind: 'wine_white_crisp', name: 'Рислинг')];
    final steak = WinePairing.pair(dishes.firstWhere((d) => d.id == 'steak'), shelf);
    expect(steak.picks.first.style.kind, startsWith('wine_red'));
    expect(steak.picks.expand((p) => p.bottles), contains('Каберне'));
    final fish = WinePairing.pair(dishes.firstWhere((d) => d.id == 'fish'), shelf);
    expect(fish.picks.first.style.kind, startsWith('wine_white'));
    expect(fish.picks.expand((p) => p.bottles), isNotEmpty);
    final table = WinePairing.forTable(dishes, shelf);
    expect(table, isNotNull);
    expect(table!.bottles, isNotEmpty);
    expect(WinePairing.forTable(const [], shelf), isNull);
    for (final d in kDishKinds) {
      expect(d.styles, isNotEmpty, reason: d.id);
      for (final s in d.styles) {
        expect(kWineStyles.containsKey(s), isTrue, reason: '${d.id}: $s');
      }
    }
  });

  test('ответ распознавания: ИИ, без ИИ (строки), повторы убираются', () {
    final ai = BarShelf.itemsFromScan({
      'items': [
        {'name': 'Beefeater', 'brand': 'Beefeater', 'kind': 'gin', 'volumeMl': 700},
        {'name': 'Beefeater', 'brand': 'Beefeater', 'kind': 'gin'},
        {'name': 'Aperol', 'kind': 'unknown'},
        {'name': 'x'},
      ],
    });
    expect(ai.length, 2);
    expect(ai.first.kind, 'gin');
    expect(ai.first.volumeMl, 700);
    expect(ai[1].kind, 'aperol');
    final ocr = BarShelf.itemsFromScan({
      'items': [],
      'lines': ['BACARDI CARTA BLANCA rum', 'ВНИМАНИЕ ЧРЕЗМЕРНОЕ', 'Jägermeister'],
    });
    expect(ocr.map((i) => i.kind), contains('rum_white'));
    expect(ocr.length, greaterThanOrEqualTo(1));
  });

  test('полки в меню персонала по должности', () {
    const admin = AppConstants.roleAdmin;
    expect(AppConstants.seesBarShelf(position: AppConstants.positionBartender), isTrue);
    expect(AppConstants.seesMixShelf(position: AppConstants.positionBartender), isFalse);
    expect(AppConstants.seesMixShelf(position: AppConstants.positionHookahMaster), isTrue);
    expect(AppConstants.seesBarShelf(position: AppConstants.positionHookahMaster), isFalse);
    expect(AppConstants.seesBarShelf(position: AppConstants.positionUniversal), isTrue);
    expect(AppConstants.seesMixShelf(position: AppConstants.positionUniversal), isTrue);
    expect(AppConstants.seesBarShelf(position: AppConstants.positionWaiter), isFalse);
    expect(AppConstants.seesMixShelf(position: AppConstants.positionCook), isFalse);
    expect(AppConstants.seesBarShelf(position: AppConstants.positionWaiter, role: admin), isTrue);
    expect(AppConstants.seesMixShelf(position: AppConstants.positionHost, role: admin), isTrue);
  });
}
