/// Справочник барных ингредиентов: вид напитка (key) → название, группа,
/// как его пишут на этикетках. Тот же список видов — в saas-gateway/bar.js
/// (KINDS): ИИ полки отвечает видом из него.
library;

enum BarGroup { spirit, liqueur, aperitif, bitters, wine, beer, syrup, juice, mixer, fresh, other }

extension BarGroupLabel on BarGroup {
  String get label => switch (this) {
        BarGroup.spirit => 'Крепкий алкоголь',
        BarGroup.liqueur => 'Ликёры',
        BarGroup.aperitif => 'Вермуты и аперитивы',
        BarGroup.bitters => 'Биттеры',
        BarGroup.wine => 'Вино',
        BarGroup.beer => 'Пиво и сидр',
        BarGroup.syrup => 'Сиропы',
        BarGroup.juice => 'Соки и пюре',
        BarGroup.mixer => 'Газировки и миксеры',
        BarGroup.fresh => 'Свежее и молочное',
        BarGroup.other => 'Другое',
      };
}

class BarIngredient {
  final String key;
  final String label;
  final BarGroup group;

  /// Слова на этикетке (нижний регистр): марки и названия.
  final List<String> words;
  const BarIngredient(this.key, this.label, this.group, [this.words = const []]);
}

const _s = BarGroup.spirit, _l = BarGroup.liqueur, _a = BarGroup.aperitif, _b = BarGroup.bitters;
const _w = BarGroup.wine, _beer = BarGroup.beer, _sy = BarGroup.syrup, _j = BarGroup.juice;
const _m = BarGroup.mixer, _f = BarGroup.fresh, _o = BarGroup.other;

/// Все ингредиенты. Порядок важен для [kindOfName]: более узкие — раньше.
const List<BarIngredient> kBarIngredients = [
  // Крепкий алкоголь
  BarIngredient('gin', 'Джин', _s, ['gin', 'джин', 'beefeater', 'bombay', 'tanqueray', 'hendrick', 'gordon', 'roku', 'monkey 47', 'greenall', 'barrister', 'botanist', 'sipsmith', 'plymouth', 'citadelle', 'gin sea']),
  BarIngredient('vodka', 'Водка', _s, ['vodka', 'водка', 'absolut', 'smirnoff', 'beluga', 'finlandia', 'grey goose', 'русский стандарт', 'царская', 'белуга', 'хаски', 'зелёная марка', 'tundra', 'onegin', 'мамонт']),
  BarIngredient('rum_spiced', 'Ром пряный', _s, ['spiced', 'пряный', 'captain morgan spiced', 'kraken', 'sailor jerry']),
  BarIngredient('rum_dark', 'Ром тёмный', _s, ['dark rum', 'тёмный ром', 'темный ром', 'black rum', 'oakheart', 'gold rum', 'золотой ром', 'añejo rum', 'anejo rum', 'diplomatico', 'zacapa', 'plantation', 'appleton', 'gosling', 'myers', 'havana club 7', 'bumbu']),
  BarIngredient('rum_white', 'Ром белый', _s, ['white rum', 'белый ром', 'rum', 'ром', 'bacardi', 'havana club', 'captain morgan', 'barcelo', 'blanco rum', 'carta blanca']),
  BarIngredient('mezcal', 'Мескаль', _s, ['mezcal', 'мескаль', 'del maguey', 'montelobos']),
  BarIngredient('tequila', 'Текила', _s, ['tequila', 'текила', 'olmeca', 'sauza', 'jose cuervo', 'patron', 'espolon', 'don julio', 'el jimador', 'sierra']),
  BarIngredient('bourbon', 'Бурбон', _s, ['bourbon', 'бурбон', 'jack daniel', 'jim beam', "maker's mark", 'makers mark', 'woodford', 'wild turkey', 'four roses', 'buffalo trace', 'bulleit', 'evan williams', 'tennessee']),
  BarIngredient('rye', 'Ржаной виски', _s, ['rye', 'ржаной', 'rittenhouse', 'sazerac rye', 'bulleit rye', 'old overholt']),
  BarIngredient('whisky_irish', 'Ирландский виски', _s, ['irish', 'ирландский', 'jameson', 'bushmills', 'tullamore', 'redbreast', 'teeling', 'powers']),
  BarIngredient('whisky_japan', 'Японский виски', _s, ['japanese', 'японский', 'suntory', 'hibiki', 'nikka', 'yamazaki', 'toki', 'hakushu']),
  BarIngredient('whisky_scotch', 'Шотландский виски', _s, ['scotch', 'шотланд', 'single malt', 'blended', 'johnnie walker', 'chivas', 'ballantine', 'grant', 'glenfiddich', 'glenlivet', 'macallan', 'laphroaig', 'talisker', 'monkey shoulder', 'dewar', 'whisky', 'whiskey', 'виски', 'white horse', 'famous grouse', 'william lawson']),
  BarIngredient('cognac', 'Коньяк', _s, ['cognac', 'коньяк', 'hennessy', 'martell', 'remy martin', 'courvoisier', 'camus', 'арарат', 'ной', 'кизляр', 'старейшина']),
  BarIngredient('calvados', 'Кальвадос', _s, ['calvados', 'кальвадос', 'pere magloire', 'boulard']),
  BarIngredient('cachaca', 'Кашаса', _s, ['cachaça', 'cachaca', 'кашаса', 'sagatiba', 'velho barreiro', 'leblon']),
  BarIngredient('pisco', 'Писко', _s, ['pisco', 'писко']),
  BarIngredient('absinthe', 'Абсент', _s, ['absinthe', 'абсент', 'xenta', 'pernod']),
  BarIngredient('brandy', 'Бренди', _s, ['brandy', 'бренди', 'torres', 'metaxa', 'метакса', 'armagnac', 'арманьяк', 'grappa', 'граппа']),
  // Ликёры
  BarIngredient('blue_curacao', 'Блю кюрасао', _l, ['blue curacao', 'блю кюрасао', 'curaçao blue', 'кюрасао']),
  BarIngredient('triple_sec', 'Трипл сек (апельсиновый ликёр)', _l, ['triple sec', 'трипл сек', 'cointreau', 'куантро', 'grand marnier', 'гран марнье', 'orange liqueur', 'апельсиновый ликёр', 'апельсиновый ликер']),
  BarIngredient('amaretto', 'Амаретто', _l, ['amaretto', 'амаретто', 'disaronno']),
  BarIngredient('coffee_liqueur', 'Кофейный ликёр', _l, ['kahlua', 'калуа', 'coffee liqueur', 'кофейный ликёр', 'кофейный ликер', 'tia maria', 'mr black']),
  BarIngredient('irish_cream', 'Сливочный ликёр', _l, ['baileys', 'бейлис', 'irish cream', 'сливочный ликёр', 'сливочный ликер', 'carolans', 'sheridan']),
  BarIngredient('maraschino', 'Мараскино', _l, ['maraschino', 'мараскино', 'luxardo maraschino']),
  BarIngredient('cacao_white', 'Какао-ликёр белый', _l, ['creme de cacao white', 'white cacao', 'белый какао', 'какао белый']),
  BarIngredient('cacao_dark', 'Какао-ликёр тёмный', _l, ['creme de cacao', 'cacao brown', 'шоколадный ликёр', 'шоколадный ликер', 'какао']),
  BarIngredient('menthe_green', 'Мятный ликёр', _l, ['creme de menthe', 'мятный ликёр', 'мятный ликер', 'menthe']),
  BarIngredient('cassis', 'Ликёр из чёрной смородины', _l, ['cassis', 'кассис', 'смородин']),
  BarIngredient('raspberry_liqueur', 'Малиновый ликёр', _l, ['chambord', 'шамбор', 'framboise', 'малиновый ликёр', 'малиновый ликер']),
  BarIngredient('peach_schnapps', 'Персиковый ликёр', _l, ['peach schnapps', 'персиковый', 'peachtree', 'de kuyper peach']),
  BarIngredient('elderflower', 'Ликёр бузины', _l, ['st-germain', 'st germain', 'сен жермен', 'elderflower liqueur', 'бузин']),
  BarIngredient('melon_liqueur', 'Дынный ликёр', _l, ['midori', 'мидори', 'melon liqueur', 'дынный']),
  BarIngredient('galliano', 'Гальяно', _l, ['galliano', 'гальяно']),
  BarIngredient('benedictine', 'Бенедиктин', _l, ['benedictine', 'бенедиктин', 'dom']),
  BarIngredient('chartreuse_green', 'Шартрез зелёный', _l, ['chartreuse verte', 'green chartreuse', 'шартрез', 'chartreuse']),
  BarIngredient('chartreuse_yellow', 'Шартрез жёлтый', _l, ['chartreuse jaune', 'yellow chartreuse']),
  BarIngredient('drambuie', 'Драмбуи', _l, ['drambuie', 'драмбуи']),
  BarIngredient('hazelnut_liqueur', 'Ореховый ликёр', _l, ['frangelico', 'франжелико', 'hazelnut', 'ореховый']),
  BarIngredient('limoncello', 'Лимончелло', _l, ['limoncello', 'лимончелло']),
  BarIngredient('sambuca', 'Самбука', _l, ['sambuca', 'самбука', 'molinari', 'ramazzotti sambuca']),
  BarIngredient('jagermeister', 'Егермейстер', _l, ['jägermeister', 'jagermeister', 'егермейстер', 'ягермейстер', 'бехеровка', 'becherovka', 'бальзам']),
  BarIngredient('apricot_brandy', 'Абрикосовый ликёр', _l, ['apricot', 'абрикос']),
  BarIngredient('cherry_liqueur', 'Вишнёвый ликёр', _l, ['cherry heering', 'cherry liqueur', 'вишнёвый', 'вишневый', 'kirsch']),
  BarIngredient('banana_liqueur', 'Банановый ликёр', _l, ['banana', 'банан']),
  BarIngredient('coconut_liqueur', 'Кокосовый ликёр', _l, ['malibu', 'малибу', 'coconut liqueur', 'кокосовый ликёр', 'кокосовый ликер']),
  BarIngredient('falernum', 'Фалернум', _l, ['falernum', 'фалернум']),
  // Вермуты, аперитивы, крепкие вина
  BarIngredient('vermouth_dry', 'Вермут сухой', _a, ['extra dry', 'dry vermouth', 'сухой вермут', 'noilly prat', 'dolin dry', 'martini dry']),
  BarIngredient('vermouth_bianco', 'Вермут бьянко', _a, ['bianco', 'бьянко']),
  BarIngredient('vermouth_sweet', 'Вермут красный', _a, ['rosso', 'россо', 'sweet vermouth', 'красный вермут', 'carpano', 'antica formula', 'cinzano', 'martini', 'вермут', 'vermouth']),
  BarIngredient('campari', 'Кампари', _a, ['campari', 'кампари', 'bitter']),
  BarIngredient('aperol', 'Апероль', _a, ['aperol', 'апероль']),
  BarIngredient('lillet_blanc', 'Лиллет блан', _a, ['lillet', 'лилле', 'cocchi americano']),
  BarIngredient('fernet', 'Фернет', _a, ['fernet', 'фернет', 'branca']),
  BarIngredient('sherry', 'Херес', _a, ['sherry', 'херес', 'jerez', 'fino', 'manzanilla', 'oloroso', 'amontillado', 'pedro ximenez']),
  BarIngredient('port', 'Портвейн', _a, ['port', 'portwine', 'портвейн', 'porto', 'tawny', 'ruby', 'sandeman', 'taylor', 'graham']),
  // Биттеры
  BarIngredient('angostura', 'Ангостура', _b, ['angostura', 'ангостура', 'aromatic bitters']),
  BarIngredient('orange_bitters', 'Апельсиновый биттер', _b, ['orange bitters', 'апельсиновый биттер', 'regans']),
  BarIngredient('peychauds', 'Пейшо', _b, ["peychaud", 'пейшо']),
  // Вино
  BarIngredient('sparkling', 'Игристое', _w, ['prosecco', 'просекко', 'cava', 'кава', 'champagne', 'шампанское', 'brut', 'брют', 'spumante', 'игрист', 'crémant', 'cremant', 'asti', 'асти', 'lambrusco', 'ламбруско', 'абрау']),
  BarIngredient('wine_rose', 'Вино розовое', _w, ['rosé', 'rose wine', 'розовое', 'rosado', 'rosato']),
  BarIngredient('wine_sweet', 'Вино сладкое и десертное', _w, ['sauternes', 'сотерн', 'tokaji', 'токай', 'ice wine', 'айсвайн', 'moscato', 'москато', 'мускат', 'десертное', 'сладкое']),
  BarIngredient('wine_red_light', 'Красное лёгкое', _w, ['pinot noir', 'пино нуар', 'gamay', 'гаме', 'beaujolais', 'божоле', 'chianti', 'кьянти', 'valpolicella', 'вальполичелла', 'dolcetto', 'barbera', 'барбера', 'cinsault', 'zweigelt', 'цвайгельт']),
  BarIngredient('wine_red_full', 'Красное плотное', _w, ['cabernet', 'каберне', 'merlot', 'мерло', 'malbec', 'мальбек', 'shiraz', 'syrah', 'шираз', 'сира', 'tempranillo', 'темпранильо', 'rioja', 'риоха', 'primitivo', 'примитиво', 'zinfandel', 'nebbiolo', 'небиоло', 'barolo', 'бароло', 'bordeaux', 'бордо', 'carmenere', 'карменер', 'saperavi', 'саперави', 'montepulciano', 'монтепульчано', 'красное', 'rosso', 'tinto', 'red wine']),
  BarIngredient('wine_white_rich', 'Белое полнотелое', _w, ['chardonnay', 'шардоне', 'viognier', 'вионье', 'meursault', 'chenin', 'шенен', 'fumé', 'oak']),
  BarIngredient('wine_white_crisp', 'Белое свежее', _w, ['sauvignon blanc', 'совиньон блан', 'riesling', 'рислинг', 'pinot grigio', 'пино гриджо', 'pinot gris', 'chablis', 'шабли', 'albariño', 'albarino', 'альбариньо', 'grüner', 'gruner', 'грюнер', 'vinho verde', 'винью верде', 'muscadet', 'aligote', 'алиготе', 'ркацители', 'gewurztraminer', 'гевюрцтраминер', 'белое', 'blanco', 'bianco', 'blanc', 'white wine']),
  // Пиво и сидр
  BarIngredient('cider', 'Сидр', _beer, ['cider', 'сидр']),
  BarIngredient('beer', 'Пиво', _beer, ['beer', 'пиво', 'lager', 'лагер', 'ipa', 'stout', 'стаут', 'ale', 'эль', 'pilsner', 'пилснер', 'weiss', 'вайс']),
  // Сиропы
  BarIngredient('grenadine', 'Гренадин', _sy, ['grenadine', 'гренадин']),
  BarIngredient('orgeat', 'Оршад (миндальный)', _sy, ['orgeat', 'оршад', 'миндаль', 'almond']),
  BarIngredient('honey_syrup', 'Медовый сироп', _sy, ['honey', 'мёд', 'медовый']),
  BarIngredient('agave', 'Сироп агавы', _sy, ['agave', 'агав']),
  BarIngredient('vanilla_syrup', 'Ванильный сироп', _sy, ['vanilla', 'ванил']),
  BarIngredient('cinnamon_syrup', 'Коричный сироп', _sy, ['cinnamon', 'корица', 'коричн']),
  BarIngredient('ginger_syrup', 'Имбирный сироп', _sy, ['ginger syrup', 'имбирный сироп']),
  BarIngredient('raspberry_syrup', 'Малиновый сироп', _sy, ['raspberry syrup', 'малиновый сироп', 'малина']),
  BarIngredient('passion_syrup', 'Сироп маракуйи', _sy, ['passion fruit syrup', 'маракуй']),
  BarIngredient('coconut_cream', 'Кокосовые сливки', _sy, ['coco lopez', 'cream of coconut', 'кокосовые сливки', 'кокосовый сироп', 'coconut']),
  BarIngredient('maple_syrup', 'Кленовый сироп', _sy, ['maple', 'кленов']),
  BarIngredient('caramel_syrup', 'Карамельный сироп', _sy, ['caramel', 'карамел']),
  BarIngredient('lavender_syrup', 'Лавандовый сироп', _sy, ['lavender', 'лаванд']),
  BarIngredient('elderflower_syrup', 'Сироп бузины', _sy, ['elderflower syrup', 'сироп бузины']),
  // Соки и пюре
  BarIngredient('orange_juice', 'Апельсиновый сок', _j, ['orange juice', 'апельсиновый сок', 'апельсин']),
  BarIngredient('grapefruit_juice', 'Грейпфрутовый сок', _j, ['grapefruit', 'грейпфрут']),
  BarIngredient('pineapple_juice', 'Ананасовый сок', _j, ['pineapple', 'ананас']),
  BarIngredient('cranberry_juice', 'Клюквенный сок', _j, ['cranberry', 'клюкв']),
  BarIngredient('tomato_juice', 'Томатный сок', _j, ['tomato', 'томат']),
  BarIngredient('apple_juice', 'Яблочный сок', _j, ['apple juice', 'яблочный сок', 'яблоко']),
  BarIngredient('passion_puree', 'Пюре маракуйи', _j, ['passion fruit puree', 'пюре маракуйи']),
  BarIngredient('strawberry_puree', 'Клубничное пюре', _j, ['strawberry', 'клубник']),
  BarIngredient('mango_puree', 'Пюре манго', _j, ['mango', 'манго']),
  BarIngredient('peach_puree', 'Персиковое пюре', _j, ['peach puree', 'персиковое пюре']),
  // Газировки и миксеры
  BarIngredient('tonic', 'Тоник', _m, ['tonic', 'тоник', 'schweppes tonic', 'fever-tree tonic']),
  BarIngredient('ginger_beer', 'Имбирное пиво', _m, ['ginger beer', 'имбирное пиво']),
  BarIngredient('ginger_ale', 'Имбирный эль', _m, ['ginger ale', 'имбирный эль']),
  BarIngredient('cola', 'Кола', _m, ['cola', 'кола', 'pepsi', 'пепси', 'добрый кола']),
  BarIngredient('lemonade', 'Лимонад (спрайт)', _m, ['sprite', 'спрайт', '7up', 'lemonade', 'лимонад']),
  BarIngredient('energy', 'Энергетик', _m, ['red bull', 'ред булл', 'burn', 'adrenaline', 'адреналин', 'энергетик', 'energy']),
  // Свежее и молочное
  BarIngredient('cream', 'Сливки', _f, ['cream', 'сливки']),
  BarIngredient('milk', 'Молоко', _f, ['milk', 'молоко']),
  BarIngredient('egg_white', 'Яичный белок', _f, ['egg', 'белок', 'aquafaba', 'аквафаба']),
  BarIngredient('espresso', 'Эспрессо', _f, ['espresso', 'эспрессо', 'кофе']),
  BarIngredient('mint', 'Мята', _f, ['mint', 'мята']),
  BarIngredient('basil', 'Базилик', _f, ['basil', 'базилик']),
  BarIngredient('cucumber', 'Огурец', _f, ['cucumber', 'огурец']),
  BarIngredient('ginger', 'Имбирь свежий', _f, ['ginger root', 'имбирь']),
  BarIngredient('worcestershire', 'Вустерский соус', _o, ['worcestershire', 'вустер', 'lea & perrins']),
  BarIngredient('tabasco', 'Табаско', _o, ['tabasco', 'табаско', 'hot sauce']),
  // Базовое: считаем, что на баре есть всегда (см. kBarStaples).
  BarIngredient('sugar_syrup', 'Сахарный сироп', _sy, ['sugar syrup', 'сахарный сироп', 'simple syrup']),
  BarIngredient('lemon_juice', 'Лимонный сок', _j, ['lemon', 'лимон']),
  BarIngredient('lime_juice', 'Сок лайма', _j, ['lime', 'лайм']),
  BarIngredient('soda', 'Содовая', _m, ['soda', 'содовая', 'газированная вода', 'sparkling water']),
  BarIngredient('sugar', 'Сахар', _o, ['sugar', 'сахар']),
  BarIngredient('salt', 'Соль', _o, ['salt', 'соль']),
  BarIngredient('other', 'Другое', _o),
];

/// Базовое бара: считаем, что есть всегда, пока на полке не отмечено
/// «закончилось».
const Set<String> kBarStaples = {'sugar_syrup', 'lemon_juice', 'lime_juice', 'soda', 'sugar', 'salt'};

final Map<String, BarIngredient> _byKey = {for (final i in kBarIngredients) i.key: i};

BarIngredient? barIngredient(String key) => _byKey[key];

String barLabel(String key) => _byKey[key]?.label ?? key;

bool isWineKind(String key) => _byKey[key]?.group == BarGroup.wine;

/// Вид по названию с этикетки («Martini Rosso» → vermouth_sweet).
/// Ищется самое длинное совпадение слова; не нашлось — пусто.
String kindOfName(String name) {
  final n = ' ${name.toLowerCase().replaceAll('ё', 'е')} ';
  var best = '';
  var bestLen = 0;
  for (final i in kBarIngredients) {
    for (final w in i.words) {
      final ww = w.replaceAll('ё', 'е');
      if (ww.length <= bestLen) continue;
      // Короткие слова (ром, gin) — только целым словом.
      final hit = ww.length <= 4 ? RegExp('(^|[^a-zа-я])${RegExp.escape(ww)}([^a-zа-я]|\$)').hasMatch(n) : n.contains(ww);
      if (hit) {
        best = i.key;
        bestLen = ww.length;
      }
    }
  }
  return best;
}
