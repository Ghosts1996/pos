/// База рецептов коктейлей для «Барной полки» — целиком на кассе, без ИИ.
/// Классика IBA, современные твисты, шоты, лонги, безалкогольные.
///
/// Состав пишется строкой: «gin 50|vermouth_dry 10|orange_bitters 1d».
/// Число — мл, «Nd» — капли (дэши), «top» — долить, «Nшт»/текст — как есть,
/// «?» после вида — по желанию (подбор его не требует).
library;

enum BarMethod { shake, stir, build, blend, muddle, throwing }

extension BarMethodInfo on BarMethod {
  String get label => switch (this) {
        BarMethod.shake => 'Шейк',
        BarMethod.stir => 'Стир',
        BarMethod.build => 'Билд',
        BarMethod.blend => 'Бленд',
        BarMethod.muddle => 'Мадл',
        BarMethod.throwing => 'Фроулинг',
      };
  String get how => switch (this) {
        BarMethod.shake => 'Взбить в шейкере со льдом 10–12 секунд, процедить.',
        BarMethod.stir => 'Перемешать барной ложкой в стакане со льдом 20–30 секунд, процедить.',
        BarMethod.build => 'Собрать прямо в бокале со льдом, слегка перемешать.',
        BarMethod.blend => 'Взбить в блендере с колотым льдом до гладкости.',
        BarMethod.muddle => 'Подавить мадлером фрукты или травы в бокале, добавить лёд и остальное.',
        BarMethod.throwing => 'Перелить 5–6 раз между частями шейкера с высоты — напиток насыщается воздухом.',
      };
}

enum BarGlass { rocks, highball, collins, martini, coupe, flute, snifter, hurricane, shot, wine, mug, irish, tiki }

extension BarGlassInfo on BarGlass {
  String get label => switch (this) {
        BarGlass.rocks => 'Рокс (олд фэшн)',
        BarGlass.highball => 'Хайбол',
        BarGlass.collins => 'Коллинз (слинг)',
        BarGlass.martini => 'Коктейльная рюмка (мартинка)',
        BarGlass.coupe => 'Шале (купе)',
        BarGlass.flute => 'Флюте',
        BarGlass.snifter => 'Снифтер',
        BarGlass.hurricane => 'Харрикейн',
        BarGlass.shot => 'Шот',
        BarGlass.wine => 'Винный бокал',
        BarGlass.mug => 'Медная кружка',
        BarGlass.irish => 'Бокал для айриш кофе',
        BarGlass.tiki => 'Тики-кружка или харрикейн',
      };
}

/// Теги для фильтра «Что хочет гость».
const Map<String, String> kCocktailTags = {
  'sour': 'Кислое',
  'sweet': 'Сладкое',
  'strong': 'Крепкое',
  'fresh': 'Освежающее',
  'creamy': 'Сливочное',
  'spicy': 'Пряное',
  'bitter': 'Горьковатое',
  'shot': 'Шоты',
  'long': 'Лонги',
  'na': 'Безалкогольное',
};

class CocktailIng {
  final String key;
  final String amount;
  final double? ml;
  final bool optional;
  const CocktailIng(this.key, this.amount, this.ml, this.optional);
}

class Cocktail {
  final String name;
  final String en;
  final String spec;
  final BarMethod method;
  final BarGlass glass;
  final String ice;
  final String garnish;
  final Set<String> tags;
  final String pitch;
  final bool iba;
  final String tip;
  const Cocktail(this.name, this.en, this.spec, this.method, this.glass, this.ice, this.garnish, this.tags, this.pitch,
      {this.iba = false, this.tip = ''});

  String get id => en.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');

  List<CocktailIng> get ingredients => parseSpec(spec);

  bool get alcoholFree => tags.contains('na');
}

/// «gin 50|soda top|mint 8шт?» → состав.
List<CocktailIng> parseSpec(String spec) {
  final out = <CocktailIng>[];
  for (final raw in spec.split('|')) {
    final t = raw.trim();
    if (t.isEmpty) continue;
    final sp = t.indexOf(' ');
    var key = sp < 0 ? t : t.substring(0, sp);
    final rest = sp < 0 ? '' : t.substring(sp + 1).trim();
    final optional = key.endsWith('?');
    if (optional) key = key.substring(0, key.length - 1);
    double? ml;
    String amount;
    final num = double.tryParse(rest.replaceAll(',', '.'));
    if (num != null) {
      ml = num;
      amount = '${_fmt(num)} мл';
    } else if (RegExp(r'^\d+d$').hasMatch(rest)) {
      amount = '${rest.substring(0, rest.length - 1)} дэш';
    } else if (rest == 'top') {
      amount = 'долить';
    } else {
      amount = rest;
    }
    out.add(CocktailIng(key, amount, ml, optional));
  }
  return out;
}

String _fmt(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toString().replaceAll('.', ',');

const _sh = BarMethod.shake, _st = BarMethod.stir, _bu = BarMethod.build, _bl = BarMethod.blend;
const _md = BarMethod.muddle;
const _r = BarGlass.rocks, _hb = BarGlass.highball, _co = BarGlass.collins, _mt = BarGlass.martini;
const _cp = BarGlass.coupe, _fl = BarGlass.flute, _hu = BarGlass.hurricane;
const _sht = BarGlass.shot, _wn = BarGlass.wine, _mug = BarGlass.mug, _ir = BarGlass.irish, _tk = BarGlass.tiki;

const _cube = 'кубики', _big = 'один крупный куб', _none = 'без льда', _crush = 'колотый лёд';

const List<Cocktail> kCocktails = [
  // ── Классика IBA: короткие ──────────────────────────────────────────
  Cocktail('Негрони', 'Negroni', 'gin 30|campari 30|vermouth_sweet 30', _st, _r, _big, 'цедра апельсина', {'bitter', 'strong'},
      'Итальянская классика: горько-сладкий, крепкий, его пьют медленно — отличный аперитив перед ужином.', iba: true),
  Cocktail('Бульвардье', 'Boulevardier', 'bourbon 45|campari 30|vermouth_sweet 30', _st, _r, _big, 'цедра апельсина', {'bitter', 'strong'},
      'Как негрони, только на бурбоне — теплее, с ванилью и карамелью.', iba: true),
  Cocktail('Олд фэшн', 'Old Fashioned', 'bourbon 45|sugar_syrup 7|angostura 2d', _st, _r, _big, 'цедра апельсина, вишня', {'strong', 'sweet'},
      'Старейший коктейль: бурбон, капля сладости и биттер. Для тех, кто любит вкус виски.', iba: true),
  Cocktail('Манхэттен', 'Manhattan', 'rye 50|vermouth_sweet 20|angostura 1d', _st, _mt, _none, 'коктейльная вишня', {'strong'},
      'Нью-йоркская классика: ржаной виски и красный вермут, мягкий и бархатный.', iba: true),
  Cocktail('Сухой мартини', 'Dry Martini', 'gin 60|vermouth_dry 10|orange_bitters? 1d', _st, _mt, _none, 'оливка или цедра лимона', {'strong'},
      'Самый строгий коктейль: ледяной джин с ноткой сухого вермута.', iba: true),
  Cocktail('Водка мартини', 'Vodka Martini', 'vodka 60|vermouth_dry 10', _st, _mt, _none, 'оливка или цедра лимона', {'strong'},
      'Чистый, ледяной, очень сухой — для любителей водки.'),
  Cocktail('Веспер', 'Vesper', 'gin 45|vodka 15|lillet_blanc 7.5', _st, _mt, _none, 'длинная цедра лимона', {'strong'},
      'Мартини Джеймса Бонда: джин, водка и Лиллет — крепкий и элегантный.', iba: true),
  Cocktail('Сазерак', 'Sazerac', 'rye 50|sugar_syrup 7|peychauds 3d|absinthe 1d', _st, _r, _none, 'цедра лимона (выжать и убрать)', {'strong', 'spicy'},
      'Новоорлеанская классика: ржаной виски, абсент в бокале, пряный аромат аниса.', iba: true),
  Cocktail('Ржавый гвоздь', 'Rusty Nail', 'whisky_scotch 45|drambuie 25', _bu, _r, _big, 'цедра лимона', {'strong', 'sweet'},
      'Шотландский виски с медово-травяным ликёром — тёплый дижестив после ужина.', iba: true),
  Cocktail('Крёстный отец', 'Godfather', 'whisky_scotch 35|amaretto 35', _bu, _r, _big, 'без гарнира', {'strong', 'sweet'},
      'Виски и миндальный амаретто — мягкий, ореховый, для неспешного вечера.', iba: true),
  Cocktail('Чёрный русский', 'Black Russian', 'vodka 50|coffee_liqueur 20', _bu, _r, _cube, 'без гарнира', {'strong', 'sweet'},
      'Водка и кофейный ликёр — бодрит и греет.', iba: true),
  Cocktail('Белый русский', 'White Russian', 'vodka 50|coffee_liqueur 20|cream 30', _bu, _r, _cube, 'без гарнира', {'creamy', 'sweet'},
      'Кофейно-сливочный, мягкий — любимый коктейль Большого Лебовски.', iba: true),
  Cocktail('Бренди Александр', 'Brandy Alexander', 'cognac 30|cacao_dark 30|cream 30', _sh, _cp, _none, 'тёртый мускатный орех', {'creamy', 'sweet'},
      'Десерт в бокале: коньяк, шоколадный ликёр и сливки.', iba: true),
  Cocktail('Кузнечик', 'Grasshopper', 'menthe_green 20|cacao_white 20|cream 20', _sh, _cp, _none, 'листик мяты', {'creamy', 'sweet'},
      'Мятно-шоколадный и сливочный — как десерт «After Eight».', iba: true),
  Cocktail('Стингер', 'Stinger', 'cognac 50|menthe_green 20', _st, _cp, _none, 'листик мяты', {'strong', 'fresh'},
      'Коньяк с мятой — свежий дижестив.', iba: true),
  Cocktail('Сайдкар', 'Sidecar', 'cognac 50|triple_sec 20|lemon_juice 20', _sh, _cp, _none, 'сахарная окантовка', {'sour', 'strong'},
      'Парижская классика 1920-х: коньяк, апельсиновый ликёр и лимон.', iba: true),
  Cocktail('Маргарита', 'Margarita', 'tequila 50|triple_sec 20|lime_juice 15', _sh, _cp, _none, 'соляная окантовка, долька лайма', {'sour', 'fresh'},
      'Текила, апельсиновый ликёр и лайм с солёным краем — самый популярный коктейль мира.', iba: true),
  Cocktail('Томми маргарита', "Tommy's Margarita", 'tequila 60|lime_juice 30|agave 15', _sh, _r, _cube, 'долька лайма', {'sour', 'fresh'},
      'Чистая маргарита без ликёра: текила, лайм и агава.'),
  Cocktail('Дайкири', 'Daiquiri', 'rum_white 60|lime_juice 20|sugar_syrup 15', _sh, _cp, _none, 'колесо лайма', {'sour', 'fresh'},
      'Кубинская классика: белый ром, лайм и сахар — освежает и бодрит.', iba: true),
  Cocktail('Хемингуэй дайкири', 'Hemingway Daiquiri', 'rum_white 60|grapefruit_juice 15|maraschino 15|lime_juice 20', _sh, _cp, _none, 'колесо лайма', {'sour', 'fresh'},
      'Дайкири, который пил Хемингуэй: без сахара, с грейпфрутом и вишнёвым мараскино.', iba: true),
  Cocktail('Виски сауэр', 'Whiskey Sour', 'bourbon 45|lemon_juice 25|sugar_syrup 20|egg_white? 15|angostura? 2d', _sh, _r, _cube, 'капли ангостуры на пене', {'sour'},
      'Бурбон, лимон и бархатная пена — кисло-сладкий баланс.', iba: true),
  Cocktail('Писко сауэр', 'Pisco Sour', 'pisco 60|lime_juice 30|sugar_syrup 20|egg_white 25|angostura 2d', _sh, _cp, _none, 'капли ангостуры на пене', {'sour'},
      'Перуанский национальный коктейль: виноградный писко, лайм и пышная пена.', iba: true),
  Cocktail('Амаретто сауэр', 'Amaretto Sour', 'amaretto 45|lemon_juice 25|sugar_syrup? 10|egg_white? 15', _sh, _r, _cube, 'вишня и долька апельсина', {'sour', 'sweet'},
      'Миндальный, кисло-сладкий и мягкий — нравится почти всем.'),
  Cocktail('Джин сауэр', 'Gin Sour', 'gin 50|lemon_juice 25|sugar_syrup 20|egg_white? 15', _sh, _r, _cube, 'цедра лимона', {'sour', 'fresh'},
      'Джин с лимоном и лёгкой пеной — свежо и чисто.'),
  Cocktail('Последнее слово', 'Last Word', 'gin 22.5|chartreuse_green 22.5|maraschino 22.5|lime_juice 22.5', _sh, _cp, _none, 'вишня', {'sour', 'spicy'},
      'Равные доли четырёх ингредиентов: травяной, кислый и яркий.', iba: true),
  Cocktail('Авиэйшн', 'Aviation', 'gin 45|maraschino 15|lemon_juice 15|cassis? 5', _sh, _cp, _none, 'вишня', {'sour', 'fresh'},
      'Небесно-голубой оттенок, цветочный и кислый вкус — классика 1910-х.', iba: true),
  Cocktail('Космополитен', 'Cosmopolitan', 'vodka 40|triple_sec 15|lime_juice 15|cranberry_juice 30', _sh, _mt, _none, 'цедра апельсина', {'sour', 'fresh'},
      'Розовый, клюквенный, освежающий — коктейль из «Секса в большом городе».', iba: true),
  Cocktail('Френч мартини', 'French Martini', 'vodka 45|raspberry_liqueur 15|pineapple_juice 15', _sh, _mt, _none, 'малина', {'sweet', 'fresh'},
      'Водка, малина и ананас с бархатной пенкой — нежный и фруктовый.', iba: true),
  Cocktail('Порнстар мартини', 'Porn Star Martini', 'vodka 45|passion_puree 30|vanilla_syrup 15|lime_juice 15|sparkling? 60', _sh, _cp, _none, 'половинка маракуйи; игристое — отдельным шотом', {'sweet', 'fresh'},
      'Маракуйя и ваниль, к нему — глоток игристого. Самый заказываемый коктейль Британии.', iba: true),
  Cocktail('Эспрессо мартини', 'Espresso Martini', 'vodka 50|coffee_liqueur 20|espresso 30|sugar_syrup? 10', _sh, _mt, _none, '3 кофейных зерна', {'strong', 'sweet'},
      'Водка, свежий эспрессо и кофейный ликёр — бодрит и радует.', iba: true),
  Cocktail('Лимонный дроп', 'Lemon Drop', 'vodka 45|triple_sec 15|lemon_juice 20|sugar_syrup 10', _sh, _mt, _none, 'сахарная окантовка', {'sour', 'sweet'},
      'Как лимонная конфета: кисло-сладкий и освежающий.', iba: true),
  Cocktail('Кайпиринья', 'Caipirinha', 'cachaca 60|lime_juice 20|sugar 2 ч. л.', _md, _r, _crush, 'дольки лайма в бокале', {'sour', 'fresh'},
      'Бразильская классика: кашаса и лайм, подавленный с сахаром.', iba: true),
  Cocktail('Кайпироска', 'Caipiroska', 'vodka 60|lime_juice 20|sugar 2 ч. л.', _md, _r, _crush, 'дольки лайма', {'sour', 'fresh'},
      'Кайпиринья на водке — простой и свежий.'),
  Cocktail('Брамбл', 'Bramble', 'gin 40|lemon_juice 15|sugar_syrup 10|raspberry_liqueur 15', _bu, _r, _crush, 'ягоды малины, долька лимона', {'sour', 'fresh'},
      'Джин с лимоном, сверху — ягодный ликёр стекает по льду.', iba: true),
  Cocktail('Пеницилин', 'Penicillin', 'whisky_scotch 60|lemon_juice 22|honey_syrup 22|ginger_syrup 10', _sh, _r, _big, 'засахаренный имбирь', {'sour', 'spicy'},
      'Виски, мёд, лимон и имбирь — согревает, как лекарство от простуды.', iba: true),
  Cocktail('Голд раш', 'Gold Rush', 'bourbon 60|lemon_juice 22|honey_syrup 22', _sh, _r, _big, 'цедра лимона', {'sour', 'sweet'},
      'Бурбон с мёдом и лимоном — мягкий и понятный.'),
  Cocktail('Пчелиные коленки', "Bee's Knees", 'gin 50|lemon_juice 22|honey_syrup 22', _sh, _cp, _none, 'цедра лимона', {'sour', 'sweet'},
      'Джин, мёд и лимон — эпоха сухого закона.'),
  Cocktail('Корпс ревайвер №2', 'Corpse Reviver #2', 'gin 22.5|lillet_blanc 22.5|triple_sec 22.5|lemon_juice 22.5|absinthe 1d', _sh, _cp, _none, 'цедра апельсина', {'sour', 'fresh'},
      'Равные доли и капля абсента — бодрящий и цитрусовый.', iba: true),
  Cocktail('Клевер клаб', 'Clover Club', 'gin 45|raspberry_syrup 15|lemon_juice 15|egg_white 15', _sh, _cp, _none, '2 малины', {'sour', 'sweet'},
      'Розовый, малиновый, с пышной пеной.', iba: true),
  Cocktail('Белая леди', 'White Lady', 'gin 40|triple_sec 30|lemon_juice 20|egg_white? 15', _sh, _cp, _none, 'без гарнира', {'sour'},
      'Джин и апельсиновый ликёр с лимоном — светлый и цитрусовый.', iba: true),
  Cocktail('Гимлет', 'Gimlet', 'gin 60|lime_juice 20|sugar_syrup 15', _sh, _cp, _none, 'колесо лайма', {'sour', 'fresh'},
      'Джин и лайм — моряцкая классика, очень свежая.'),
  Cocktail('Бакарди', 'Bacardi', 'rum_white 45|lime_juice 20|grenadine 10', _sh, _cp, _none, 'без гарнира', {'sour', 'sweet'},
      'Дайкири с гранатовым гренадином — розовый и кисло-сладкий.', iba: true),
  Cocktail('Мэри Пикфорд', 'Mary Pickford', 'rum_white 60|pineapple_juice 60|maraschino 10|grenadine 5', _sh, _cp, _none, 'вишня', {'sweet', 'fresh'},
      'Ром и ананас — тропический, мягкий.', iba: true),
  Cocktail('Джек Роуз', 'Jack Rose', 'calvados 50|grenadine 15|lemon_juice 15', _sh, _cp, _none, 'долька яблока', {'sour', 'sweet'},
      'Яблочный кальвадос с гранатом и лимоном.', iba: true),
  Cocktail('Френч коннекшн', 'French Connection', 'cognac 35|amaretto 35', _bu, _r, _big, 'без гарнира', {'strong', 'sweet'},
      'Коньяк и амаретто — тёплый ореховый дижестив.', iba: true),
  Cocktail('Хэнки-пэнки', 'Hanky Panky', 'gin 45|vermouth_sweet 45|fernet 7.5', _st, _cp, _none, 'цедра апельсина', {'bitter', 'strong'},
      'Джин и вермут с каплей горького фернета.', iba: true),
  Cocktail('Мартинес', 'Martinez', 'gin 45|vermouth_sweet 45|maraschino 5|angostura 2d', _st, _cp, _none, 'цедра лимона', {'strong'},
      'Предок мартини: мягче и слаще.', iba: true),
  Cocktail('Бобби Бернс', 'Bobby Burns', 'whisky_scotch 45|vermouth_sweet 25|benedictine 7.5', _st, _cp, _none, 'цедра лимона', {'strong', 'spicy'},
      'Шотландский манхэттен с травяным бенедиктином.'),
  Cocktail('Вью Карре', 'Vieux Carré', 'rye 30|cognac 30|vermouth_sweet 30|benedictine 5|angostura 1d|peychauds 1d', _st, _r, _big, 'цедра лимона', {'strong', 'spicy'},
      'Новый Орлеан в бокале: виски, коньяк, вермут и травы.', iba: true),
  Cocktail('Бумажный самолётик', 'Paper Plane', 'bourbon 22.5|aperol 22.5|amaretto 22.5|lemon_juice 22.5', _sh, _cp, _none, 'без гарнира', {'sour', 'bitter'},
      'Равные доли бурбона, апероля и амаретто с лимоном — современная классика.', iba: true),
  Cocktail('Голая и знаменитая', 'Naked and Famous', 'mezcal 22.5|chartreuse_yellow 22.5|aperol 22.5|lime_juice 22.5', _sh, _cp, _none, 'без гарнира', {'sour', 'bitter'},
      'Дымный мескаль, травяной шартрез и апероль — яркий и необычный.'),
  Cocktail('Оахака олд фэшн', 'Oaxaca Old Fashioned', 'tequila 45|mezcal 15|agave 7|angostura 2d', _st, _r, _big, 'цедра апельсина', {'strong', 'spicy'},
      'Текила с дымным мескалем — олд фэшн по-мексикански.'),
  Cocktail('Мескаль негрони', 'Mezcal Negroni', 'mezcal 30|campari 30|vermouth_sweet 30', _st, _r, _big, 'цедра апельсина', {'bitter', 'strong'},
      'Негрони с дымом: вместо джина — мескаль.'),
  Cocktail('Белый негрони', 'White Negroni', 'gin 45|lillet_blanc 30|vermouth_bianco 15', _st, _r, _big, 'цедра грейпфрута', {'bitter', 'strong'},
      'Светлый и цветочный вариант негрони.'),
  Cocktail('Негрони сбальято', 'Negroni Sbagliato', 'campari 30|vermouth_sweet 30|sparkling 60', _bu, _r, _cube, 'долька апельсина', {'bitter', 'fresh'},
      '«Ошибочный» негрони: вместо джина — игристое. Лёгкий и горьковатый.', iba: true),
  Cocktail('Американо', 'Americano', 'campari 30|vermouth_sweet 30|soda top', _bu, _hb, _cube, 'долька апельсина', {'bitter', 'long'},
      'Кампари и вермут с содовой — лёгкий итальянский аперитив.', iba: true),
  Cocktail('Тодди', 'Hot Toddy', 'whisky_scotch 45|honey_syrup 20|lemon_juice 15|горячая вода 120', _bu, _ir, _none, 'долька лимона с гвоздикой', {'spicy', 'sweet'},
      'Горячий виски с мёдом и лимоном — согревает в холод.'),
  Cocktail('Айриш кофе', 'Irish Coffee', 'whisky_irish 40|espresso 80|sugar_syrup 15|cream 30', _bu, _ir, _none, 'слой взбитых сливок', {'creamy', 'sweet'},
      'Горячий кофе с ирландским виски под шапкой сливок.', iba: true),
  // ── Лонги и хайболы ─────────────────────────────────────────────────
  Cocktail('Мохито', 'Mojito', 'rum_white 45|lime_juice 20|sugar_syrup 20|mint 8 листьев|soda top', _md, _co, _crush, 'веточка мяты, долька лайма', {'fresh', 'long', 'sour'},
      'Ром, мята и лайм с содовой — самый освежающий кубинский лонг.', iba: true),
  Cocktail('Куба либре', 'Cuba Libre', 'rum_white 50|cola 120|lime_juice 10', _bu, _hb, _cube, 'долька лайма', {'long', 'sweet'},
      'Ром с колой и лаймом — просто и вкусно.', iba: true),
  Cocktail('Дарк энд сторми', "Dark 'n' Stormy", 'rum_dark 60|ginger_beer 100|lime_juice? 10', _bu, _hb, _cube, 'долька лайма', {'long', 'spicy'},
      'Тёмный ром и острое имбирное пиво — пряный шторм.', iba: true),
  Cocktail('Московский мул', 'Moscow Mule', 'vodka 45|ginger_beer 120|lime_juice 10', _bu, _mug, _cube, 'долька лайма, мята', {'long', 'fresh', 'spicy'},
      'Водка, имбирное пиво и лайм в медной кружке.', iba: true),
  Cocktail('Мексиканский мул', 'Mexican Mule', 'tequila 45|ginger_beer 120|lime_juice 15', _bu, _mug, _cube, 'долька лайма', {'long', 'fresh', 'spicy'},
      'Мул на текиле — пряный и свежий.'),
  Cocktail('Кентукки мул', 'Kentucky Mule', 'bourbon 45|ginger_beer 120|lime_juice 15', _bu, _mug, _cube, 'мята', {'long', 'spicy'},
      'Мул на бурбоне — с ванилью и имбирём.'),
  Cocktail('Джин-тоник', 'Gin & Tonic', 'gin 50|tonic 150', _bu, _wn, _cube, 'долька лайма или огурец', {'long', 'fresh', 'bitter'},
      'Джин и тоник со льдом — классика на все времена.'),
  Cocktail('Водка-тоник', 'Vodka Tonic', 'vodka 50|tonic 150', _bu, _hb, _cube, 'долька лайма', {'long', 'fresh'},
      'Чистый и освежающий хайбол.'),
  Cocktail('Апероль шприц', 'Aperol Spritz', 'aperol 60|sparkling 90|soda 30', _bu, _wn, _cube, 'долька апельсина', {'long', 'fresh', 'bitter'},
      'Яркий итальянский аперитив: апероль, игристое и содовая.', iba: true),
  Cocktail('Кампари шприц', 'Campari Spritz', 'campari 50|sparkling 90|soda 30', _bu, _wn, _cube, 'долька апельсина', {'long', 'bitter'},
      'Шприц погорче и посуше — для ценителей.'),
  Cocktail('Хьюго', 'Hugo', 'elderflower 20|sparkling 100|soda 30|mint 5 листьев', _bu, _wn, _cube, 'мята, лайм', {'long', 'fresh', 'sweet'},
      'Цветочный шприц с бузиной и мятой — летний и лёгкий.'),
  Cocktail('Лимончелло шприц', 'Limoncello Spritz', 'limoncello 50|sparkling 90|soda 30', _bu, _wn, _cube, 'долька лимона, базилик', {'long', 'fresh', 'sweet'},
      'Солнечный лимонный шприц.'),
  Cocktail('Том Коллинз', 'Tom Collins', 'gin 45|lemon_juice 30|sugar_syrup 15|soda top', _bu, _co, _cube, 'долька лимона, вишня', {'long', 'fresh', 'sour'},
      'Джин-лимонад с содовой — высокий и бодрящий.', iba: true),
  Cocktail('Джин физз', 'Gin Fizz', 'gin 45|lemon_juice 30|sugar_syrup 10|soda top', _sh, _hb, _none, 'долька лимона', {'fresh', 'sour'},
      'Взбитый джин с лимоном и пузырьками.', iba: true),
  Cocktail('Френч 75', 'French 75', 'gin 30|lemon_juice 15|sugar_syrup 15|sparkling 60', _sh, _fl, _none, 'длинная цедра лимона', {'fresh', 'sour'},
      'Джин и лимон, долитые игристым, — праздничный и бодрящий.', iba: true),
  Cocktail('Кир рояль', 'Kir Royal', 'cassis 10|sparkling 90', _bu, _fl, _none, 'ягода', {'fresh', 'sweet'},
      'Игристое с каплей смородинового ликёра — праздничный аперитив.', iba: true),
  Cocktail('Беллини', 'Bellini', 'peach_puree 50|sparkling 100', _bu, _fl, _none, 'без гарнира', {'fresh', 'sweet'},
      'Венецианская классика: персиковое пюре и игристое.', iba: true),
  Cocktail('Россини', 'Rossini', 'strawberry_puree 50|sparkling 100', _bu, _fl, _none, 'клубника', {'fresh', 'sweet'},
      'Беллини с клубникой — романтичный и ягодный.'),
  Cocktail('Мимоза', 'Mimosa', 'orange_juice 75|sparkling 75', _bu, _fl, _none, 'долька апельсина', {'fresh'},
      'Игристое с апельсиновым соком — для бранча.', iba: true),
  Cocktail('Шампань коктейль', 'Champagne Cocktail', 'cognac 10|angostura 2d|sugar 1 кубик|sparkling 90', _bu, _fl, _none, 'цедра апельсина', {'fresh', 'strong'},
      'Кубик сахара с биттером, коньяк и игристое — старинная классика.', iba: true),
  Cocktail('Отвёртка', 'Screwdriver', 'vodka 50|orange_juice 100', _bu, _hb, _cube, 'долька апельсина', {'long', 'sweet'},
      'Водка с апельсиновым соком — проще некуда.', iba: true),
  Cocktail('Харви Уолбенгер', 'Harvey Wallbanger', 'vodka 45|orange_juice 90|galliano 15', _bu, _hb, _cube, 'долька апельсина', {'long', 'sweet'},
      'Отвёртка с ванильно-анисовым гальяно сверху.', iba: true),
  Cocktail('Текила санрайз', 'Tequila Sunrise', 'tequila 45|orange_juice 90|grenadine 15', _bu, _hb, _cube, 'долька апельсина, вишня', {'long', 'sweet'},
      'Красиво перетекает от красного к оранжевому — как рассвет.', iba: true),
  Cocktail('Палома', 'Paloma', 'tequila 50|grapefruit_juice 100|lime_juice 10|soda? 30|salt щепотка', _bu, _hb, _cube, 'долька грейпфрута, соль на краю', {'long', 'fresh', 'sour'},
      'Мексиканская любимица: текила и грейпфрут.', iba: true),
  Cocktail('Секс на пляже', 'Sex on the Beach', 'vodka 40|peach_schnapps 20|orange_juice 40|cranberry_juice 40', _bu, _hb, _cube, 'долька апельсина', {'long', 'sweet'},
      'Персик, апельсин и клюква — сладкий и фруктовый.', iba: true),
  Cocktail('Морской бриз', 'Sea Breeze', 'vodka 40|cranberry_juice 120|grapefruit_juice 30', _bu, _hb, _cube, 'долька лайма', {'long', 'fresh', 'sour'},
      'Клюква и грейпфрут — освежающий и кисловатый.', iba: true),
  Cocktail('Кейп кодер', 'Cape Codder', 'vodka 45|cranberry_juice 120|lime_juice? 10', _bu, _hb, _cube, 'долька лайма', {'long', 'sour'},
      'Водка с клюквой — ягодный и простой.'),
  Cocktail('Кровавая Мэри', 'Bloody Mary', 'vodka 45|tomato_juice 90|lemon_juice 15|worcestershire 3d|tabasco 2d|salt щепотка', _st, _hb, _cube, 'стебель сельдерея, лимон', {'long', 'spicy'},
      'Острый томатный коктейль — бранч и утро после вечеринки.', iba: true),
  Cocktail('Лонг-Айленд айс ти', 'Long Island Iced Tea', 'vodka 15|gin 15|rum_white 15|tequila 15|triple_sec 15|lemon_juice 25|sugar_syrup 15|cola top', _bu, _co, _cube, 'долька лимона', {'long', 'strong'},
      'Пять крепких напитков под видом холодного чая — очень крепкий.', iba: true),
  Cocktail('Пина колада', 'Piña Colada', 'rum_white 50|coconut_cream 30|pineapple_juice 50', _bl, _hu, _crush, 'ананас, вишня', {'creamy', 'sweet', 'long'},
      'Ром, кокос и ананас — отпуск в бокале.', iba: true),
  Cocktail('Май тай', 'Mai Tai', 'rum_dark 30|rum_white 30|triple_sec 15|orgeat 15|lime_juice 30', _sh, _tk, _crush, 'мята, долька лайма', {'sour', 'strong'},
      'Тики-классика: два рома, миндальный оршад и лайм.', iba: true),
  Cocktail('Зомби', 'Zombie', 'rum_white 45|rum_dark 45|lime_juice 20|falernum 15|grenadine 10|grapefruit_juice 20|cinnamon_syrup 10|absinthe 1d', _sh, _tk, _crush, 'мята', {'strong', 'spicy'},
      'Крепкий тики-коктейль с корицей — не больше одного за вечер!', iba: true),
  Cocktail('Плантаторский пунш', "Planter's Punch", 'rum_dark 45|orange_juice 35|pineapple_juice 35|lemon_juice 20|grenadine 10|angostura 2d', _sh, _hu, _cube, 'долька апельсина', {'long', 'sweet'},
      'Ямайский ромовый пунш с соками.', iba: true),
  Cocktail('Сингапурский слинг', 'Singapore Sling', 'gin 30|cherry_liqueur 15|triple_sec 7.5|benedictine 7.5|pineapple_juice 120|lime_juice 15|grenadine 10|angostura 1d', _sh, _hu, _cube, 'ананас, вишня', {'long', 'sweet'},
      'Розовый тропический лонг из отеля «Раффлз».', iba: true),
  Cocktail('Голубая лагуна', 'Blue Lagoon', 'vodka 40|blue_curacao 20|lemonade 120', _bu, _hb, _cube, 'долька лимона', {'long', 'sweet'},
      'Ярко-голубой, цитрусовый и сладкий.'),
  Cocktail('Олд кубан', 'Old Cuban', 'rum_dark 45|lime_juice 22|sugar_syrup 30|mint 6 листьев|angostura 2d|sparkling 60', _sh, _cp, _none, 'мята', {'fresh', 'sour'},
      'Мохито для взрослых: тёмный ром, мята и игристое.', iba: true),
  Cocktail('Саутсайд', 'Southside', 'gin 60|lime_juice 30|sugar_syrup 20|mint 6 листьев', _sh, _cp, _none, 'листик мяты', {'fresh', 'sour'},
      'Джиновый «мохито» без газа — мятный и чистый.', iba: true),
  Cocktail('Мятный джулеп', 'Mint Julep', 'bourbon 60|sugar_syrup 15|mint 10 листьев', _md, _r, _crush, 'пучок мяты', {'strong', 'fresh'},
      'Бурбон и мята на горе колотого льда — гордость Кентукки.', iba: true),
  Cocktail('Виски хайбол', 'Whisky Highball', 'whisky_scotch 45|soda 150', _bu, _hb, _cube, 'цедра лимона', {'long', 'fresh'},
      'Японская любимица: виски с содовой, лёгкий и чистый.'),
  Cocktail('Виски кола', 'Whisky Cola', 'bourbon 50|cola 120', _bu, _hb, _cube, 'долька лайма', {'long', 'sweet'},
      'Бурбон с колой — проверенная пара.'),
  Cocktail('Базил смэш', 'Basil Smash', 'gin 60|lemon_juice 25|sugar_syrup 20|basil 10 листьев', _md, _r, _cube, 'веточка базилика', {'fresh', 'sour'},
      'Ярко-зелёный, травяной и свежий — с базиликом.'),
  Cocktail('Огуречный джин', 'Cucumber Gin Cooler', 'gin 45|cucumber 3 кружка|lime_juice 15|sugar_syrup 15|soda top', _md, _co, _cube, 'ленточка огурца', {'fresh', 'long'},
      'Огурец, лайм и джин — максимально освежающий.'),
  Cocktail('Розовый джин-тоник', 'Pink Gin Tonic', 'gin 50|raspberry_syrup 10|tonic 150', _bu, _wn, _cube, 'ягоды', {'long', 'fresh', 'sweet'},
      'Ягодный джин-тоник — красиво и легко.'),
  Cocktail('Шприц Венециано', 'Spritz Veneziano', 'aperol 60|sparkling 60|soda 30|orange_juice? 20', _bu, _wn, _cube, 'зелёная оливка, апельсин', {'long', 'bitter'},
      'Венецианский шприц по-старому — с оливкой.'),
  Cocktail('Бэмбу', 'Bamboo', 'sherry 45|vermouth_dry 45|angostura 1d|orange_bitters 1d', _st, _cp, _none, 'цедра лимона', {'bitter'},
      'Херес и сухой вермут — лёгкий аперитив на винной основе.'),
  Cocktail('Шерри коблер', 'Sherry Cobbler', 'sherry 90|sugar_syrup 15|orange_juice? 15', _sh, _co, _crush, 'ягоды и цитрусы', {'fresh', 'long'},
      'Херес на колотом льду с фруктами — легенда XIX века.'),
  Cocktail('Портвейн тоник', 'Porto Tonic', 'port 50|tonic 100', _bu, _wn, _cube, 'долька апельсина, мята', {'long', 'fresh'},
      'Белый или рубиновый портвейн с тоником — португальский хит.'),
  Cocktail('Кальвадос тоник', 'Calvados Tonic', 'calvados 45|tonic 120', _bu, _hb, _cube, 'долька яблока', {'long', 'fresh'},
      'Яблочный и горьковатый хайбол.'),
  Cocktail('Мичелада', 'Michelada', 'beer 300|lime_juice 20|tomato_juice? 30|tabasco 2d|worcestershire 2d|salt окантовка', _bu, _hb, _cube, 'соляной край, лайм', {'spicy', 'long'},
      'Мексиканское пиво с лаймом и острым — освежает в жару.'),
  Cocktail('Шенди', 'Shandy', 'beer 200|lemonade 200', _bu, _hb, _none, 'долька лимона', {'long', 'fresh'},
      'Пиво с лимонадом — лёгкий и не крепкий.'),
  // ── Шоты ───────────────────────────────────────────────────────────
  Cocktail('Б-52', 'B-52', 'coffee_liqueur 15|irish_cream 15|triple_sec 15', _bu, _sht, _none, 'слоями; можно поджечь верхний слой', {'shot', 'sweet', 'creamy'},
      'Трёхслойный шот: кофе, сливки и апельсин.'),
  Cocktail('Бейби Гиннесс', 'Baby Guinness', 'coffee_liqueur 25|irish_cream 10', _bu, _sht, _none, 'сливочный ликёр сверху по ложке', {'shot', 'sweet'},
      'Выглядит как маленькая кружка стаута.'),
  Cocktail('Камикадзе', 'Kamikaze', 'vodka 30|triple_sec 30|lime_juice 30', _sh, _sht, _none, 'без гарнира', {'shot', 'sour'},
      'Кисло-сладкий шот, пьётся залпом.'),
  Cocktail('Лимон дроп шот', 'Lemon Drop Shot', 'vodka 30|lemon_juice 15|sugar_syrup 10', _sh, _sht, _none, 'сахарный край', {'shot', 'sour'},
      'Лимонная конфета в шоте.'),
  Cocktail('Текила бум', 'Tequila Slammer', 'tequila 25|lemonade 25', _bu, _sht, _none, 'накрыть ладонью, стукнуть о стол', {'shot'},
      'Шипучий шот «с ударом» — для весёлой компании.'),
  Cocktail('Зелёный мексиканец', 'Mexican Green', 'melon_liqueur 25|tequila 10|lime_juice 5', _bu, _sht, _none, 'долька лайма', {'shot', 'sweet'},
      'Яркий дынный шот.'),
  Cocktail('Медуза', 'Jellyfish', 'sambuca 20|irish_cream 10|grenadine 1d', _bu, _sht, _none, 'капля гренадина в центре', {'shot', 'sweet'},
      'Красиво «плавает» капля гренадина.'),
  Cocktail('Ягербомб', 'Jägerbomb', 'jagermeister 40|energy 200', _bu, _sht, _none, 'шот опустить в бокал с энергетиком', {'shot', 'sweet'},
      'Шот травяного ликёра в энергетике — для долгой ночи.'),
  Cocktail('Пиклбэк', 'Pickleback', 'whisky_irish 40|рассол 30', _bu, _sht, _none, 'запивка отдельно', {'shot', 'spicy'},
      'Виски и запивка из рассола — неожиданно вкусно.'),
  Cocktail('Зелёный чай (шот)', 'Green Tea Shot', 'whisky_irish 15|peach_schnapps 15|lemonade 15|sugar_syrup? 5', _sh, _sht, _none, 'без гарнира', {'shot', 'sweet'},
      'Персиковый шот со вкусом зелёного чая.'),
  Cocktail('Хиросима', 'Hiroshima', 'sambuca 20|irish_cream 15|absinthe 10|grenadine 1d', _bu, _sht, _none, 'слоями, капля гренадина', {'shot', 'strong'},
      'Эффектный слоистый шот с «облаком».'),
  // ── Сладкие, сливочные, десертные ──────────────────────────────────
  Cocktail('Розовая белка', 'Pink Squirrel', 'cacao_white 30|amaretto 30|cream 30', _sh, _cp, _none, 'тёртый орех', {'creamy', 'sweet'},
      'Миндально-сливочный и нежно-розовый.'),
  Cocktail('Мудслайд', 'Mudslide', 'vodka 30|coffee_liqueur 30|irish_cream 30|cream? 30', _sh, _r, _cube, 'шоколадная крошка', {'creamy', 'sweet'},
      'Кофе, сливочный ликёр и водка — шоколадный десерт.'),
  Cocktail('Бейлис фраппе', 'Baileys Frappe', 'irish_cream 50|milk 50|espresso? 30', _bl, _hu, _crush, 'взбитые сливки', {'creamy', 'sweet'},
      'Холодный кофейно-сливочный коктейль.'),
  Cocktail('Тирамису', 'Tiramisu Martini', 'irish_cream 30|coffee_liqueur 20|cream 30|vanilla_syrup 10', _sh, _mt, _none, 'какао сверху', {'creamy', 'sweet'},
      'Как итальянский десерт: кофе, сливки и какао.'),
  Cocktail('Шоколадный мартини', 'Chocolate Martini', 'vodka 40|cacao_dark 30|irish_cream? 15', _sh, _mt, _none, 'шоколадная окантовка', {'sweet', 'creamy'},
      'Шоколадный десерт в мартинке.'),
  Cocktail('Олд фэшн с солёной карамелью', 'Salted Caramel Old Fashioned', 'bourbon 50|caramel_syrup 10|angostura 2d|salt щепотка', _st, _r, _big, 'цедра апельсина', {'sweet', 'strong'},
      'Олд фэшн с солёной карамелью.'),
  Cocktail('Кокосовый сауэр', 'Malibu Sour', 'coconut_liqueur 45|lemon_juice 20|pineapple_juice 30', _sh, _r, _cube, 'ананас', {'sweet', 'sour'},
      'Кокос и ананас с кислинкой.'),
  Cocktail('Ореховый кофе', 'Frangelico Coffee', 'hazelnut_liqueur 30|espresso 60|cream 20', _bu, _ir, _none, 'взбитые сливки', {'creamy', 'sweet'},
      'Кофе с ореховым ликёром и сливками.'),
  Cocktail('Медовый сауэр', 'Honey Whiskey Sour', 'whisky_scotch 45|lemon_juice 25|honey_syrup 20', _sh, _r, _cube, 'цедра лимона', {'sour', 'sweet'},
      'Виски с мёдом и лимоном — мягкий и тёплый.'),
  Cocktail('Йеллоу бёрд', 'Yellow Bird', 'rum_white 30|galliano 15|triple_sec 15|lime_juice 15', _sh, _cp, _none, 'долька лайма', {'sweet', 'sour'},
      'Солнечный ромовый коктейль с ванильным гальяно.'),
  Cocktail('Банановая колада', 'Banana Colada', 'rum_white 40|banana_liqueur 20|coconut_cream 30|pineapple_juice 50', _bl, _hu, _crush, 'долька банана', {'creamy', 'sweet', 'long'},
      'Пина колада с бананом.'),
  Cocktail('Манговый дайкири', 'Mango Daiquiri', 'rum_white 45|mango_puree 40|lime_juice 20|sugar_syrup 10', _bl, _hu, _crush, 'долька манго', {'sweet', 'fresh'},
      'Ледяной фруктовый дайкири с манго.'),
  Cocktail('Клубничный дайкири', 'Strawberry Daiquiri', 'rum_white 45|strawberry_puree 40|lime_juice 20|sugar_syrup 10', _bl, _hu, _crush, 'клубника', {'sweet', 'fresh'},
      'Клубничный фроузен — летний хит.'),
  Cocktail('Маракуйя маргарита', 'Passion Fruit Margarita', 'tequila 45|triple_sec 15|passion_puree 30|lime_juice 15', _sh, _cp, _none, 'половинка маракуйи', {'sour', 'sweet'},
      'Маргарита с тропической маракуйей.'),
  Cocktail('Острая маргарита', 'Spicy Margarita', 'tequila 50|triple_sec 15|lime_juice 20|agave 10|перец халапеньо 2 кружка', _md, _r, _cube, 'перец, соль на краю', {'spicy', 'sour'},
      'Маргарита с жгучим халапеньо.'),
  Cocktail('Коллинз с бузиной', 'Elderflower Collins', 'gin 40|elderflower 15|lemon_juice 20|soda top', _bu, _co, _cube, 'долька лимона', {'fresh', 'long', 'sweet'},
      'Джин с цветами бузины — нежный и свежий.'),
  Cocktail('Лавандовый джин', 'Lavender Gin Sour', 'gin 45|lavender_syrup 15|lemon_juice 20|egg_white? 15', _sh, _cp, _none, 'веточка лаванды', {'sour', 'fresh'},
      'Цветочный сауэр с лавандой.'),
  Cocktail('Кленовый олд фэшн', 'Maple Old Fashioned', 'bourbon 50|maple_syrup 10|angostura 2d|orange_bitters? 1d', _st, _r, _big, 'цедра апельсина', {'strong', 'sweet'},
      'Олд фэшн с кленовым сиропом — осенний.'),
  Cocktail('Бурбон смэш', 'Bourbon Smash', 'bourbon 50|lemon_juice 20|sugar_syrup 15|mint 6 листьев', _md, _r, _crush, 'мята', {'fresh', 'sour'},
      'Бурбон, лимон и мята — летний смэш.'),
  Cocktail('Лимонад с джином и базиликом', 'Gin Basil Lemonade', 'gin 40|lemon_juice 20|sugar_syrup 20|basil 6 листьев|soda top', _md, _co, _cube, 'базилик', {'fresh', 'long'},
      'Базиликовый лимонад с джином.'),
  Cocktail('Абсент фраппе', 'Absinthe Frappé', 'absinthe 30|sugar_syrup 15|mint? 5 листьев|вода 30', _sh, _r, _crush, 'мята', {'fresh', 'strong'},
      'Аниса и мята на колотом льду.'),
  Cocktail('Ти панч', "Ti' Punch", 'rum_white 50|sugar_syrup 10|lime_juice 5', _bu, _r, _none, 'долька лайма', {'strong', 'sour'},
      'Мартиникский ром с лаймом и сахаром — короткий и крепкий.'),
  Cocktail('Горячий пряный ром', 'Hot Buttered Rum', 'rum_dark 50|honey_syrup 20|cinnamon_syrup 10|горячая вода 120', _bu, _ir, _none, 'палочка корицы', {'spicy', 'sweet'},
      'Горячий пряный ром — согревает зимой.'),
  Cocktail('Глинтвейн', 'Mulled Wine', 'wine_red_full 150|honey_syrup 20|cinnamon_syrup 10|orange_juice 20', _bu, _ir, _none, 'долька апельсина, корица, гвоздика', {'spicy', 'sweet'},
      'Горячее вино со специями — зимняя классика.'),
  Cocktail('Сангрия', 'Sangria', 'wine_red_full 120|orange_juice 40|brandy? 20|sugar_syrup 15|soda 40', _bu, _wn, _cube, 'кусочки фруктов', {'long', 'fresh', 'sweet'},
      'Испанская сангрия с фруктами — на компанию.'),
  Cocktail('Белая сангрия', 'White Sangria', 'wine_white_crisp 120|elderflower? 15|orange_juice 30|soda 40', _bu, _wn, _cube, 'фрукты и мята', {'long', 'fresh'},
      'Лёгкая сангрия на белом вине.'),
  Cocktail('Кир', 'Kir', 'cassis 15|wine_white_crisp 120', _bu, _wn, _none, 'без гарнира', {'fresh', 'sweet'},
      'Белое вино со смородиновым ликёром — бургундский аперитив.', iba: true),
  // ── Безалкогольные ─────────────────────────────────────────────────
  Cocktail('Мохито б/а', 'Virgin Mojito', 'lime_juice 25|sugar_syrup 25|mint 10 листьев|soda top', _md, _co, _crush, 'мята, лайм', {'na', 'fresh', 'long'},
      'Освежающий мятный лимонад без алкоголя.'),
  Cocktail('Пина колада б/а', 'Virgin Piña Colada', 'coconut_cream 40|pineapple_juice 100|lime_juice? 10', _bl, _hu, _crush, 'ананас', {'na', 'creamy', 'sweet'},
      'Кокос и ананас — тропический десерт без алкоголя.'),
  Cocktail('Безалкогольная Мэри', 'Virgin Mary', 'tomato_juice 150|lemon_juice 15|worcestershire 3d|tabasco 2d|salt щепотка', _st, _hb, _cube, 'сельдерей', {'na', 'spicy'},
      'Острый томатный коктейль без водки.'),
  Cocktail('Ширли Темпл', 'Shirley Temple', 'grenadine 20|lemonade 150|lime_juice? 10', _bu, _hb, _cube, 'вишня', {'na', 'sweet', 'long'},
      'Гранатовый лимонад с вишенкой — детский и взрослый хит.'),
  Cocktail('Рой Роджерс', 'Roy Rogers', 'grenadine 20|cola 180', _bu, _hb, _cube, 'вишня', {'na', 'sweet', 'long'},
      'Кола с гренадином.'),
  Cocktail('Сан-Франциско', 'San Francisco', 'orange_juice 50|pineapple_juice 50|grapefruit_juice 30|lemon_juice 15|grenadine 10', _sh, _hu, _cube, 'долька апельсина', {'na', 'sweet', 'fresh'},
      'Фруктовый безалкогольный коктейль со «сменой цвета».'),
  Cocktail('Маракуйя лимонад', 'Passion Lemonade', 'passion_puree 40|lime_juice 20|sugar_syrup 15|soda top', _bu, _co, _cube, 'половинка маракуйи', {'na', 'fresh', 'long'},
      'Яркий тропический лимонад.'),
  Cocktail('Огуречный лимонад', 'Cucumber Cooler', 'cucumber 4 кружка|lime_juice 20|sugar_syrup 20|mint 6 листьев|soda top', _md, _co, _cube, 'огурец, мята', {'na', 'fresh', 'long'},
      'Огурец, мята и лайм — свежесть без алкоголя.'),
  Cocktail('Ягодный морс со льдом', 'Berry Cooler', 'cranberry_juice 120|raspberry_syrup 15|lime_juice 15|soda 60', _bu, _hb, _cube, 'ягоды', {'na', 'fresh', 'sour'},
      'Кисло-сладкий ягодный лонг.'),
  Cocktail('Имбирный лимонад', 'Ginger Lemonade', 'ginger_syrup 20|lemon_juice 25|sugar_syrup 10|soda top', _bu, _co, _cube, 'долька лимона', {'na', 'spicy', 'long'},
      'Бодрящий имбирно-лимонный.'),
  Cocktail('Безалкогольный мул', 'Nojito Mule', 'ginger_beer 150|lime_juice 20|mint 6 листьев', _bu, _mug, _cube, 'лайм, мята', {'na', 'spicy', 'fresh'},
      'Имбирное пиво с лаймом в медной кружке.'),
  Cocktail('Клубничный милкшейк', 'Strawberry Shake', 'strawberry_puree 50|milk 120|vanilla_syrup 15', _bl, _hu, _crush, 'клубника, сливки', {'na', 'creamy', 'sweet'},
      'Холодный клубничный коктейль на молоке.'),
  Cocktail('Эспрессо-тоник', 'Espresso Tonic', 'espresso 40|tonic 120|orange_juice? 20', _bu, _hb, _cube, 'цедра апельсина', {'na', 'bitter', 'fresh'},
      'Эспрессо-тоник — бодрящий и горьковатый.'),
  Cocktail('Яблочный физз', 'Apple Fizz', 'apple_juice 100|lime_juice 15|cinnamon_syrup? 10|soda 60', _bu, _hb, _cube, 'долька яблока', {'na', 'fresh', 'long'},
      'Яблоко с пузырьками и ноткой корицы.'),
  Cocktail('Манго ласси', 'Mango Lassi', 'mango_puree 80|milk 100|honey_syrup? 10', _bl, _hu, _crush, 'мята', {'na', 'creamy', 'sweet'},
      'Индийский манговый напиток — нежный и густой.'),
];
