import 'bar_ingredients.dart';

/// Вино к блюду — матрица сочетаний, целиком на кассе, без ИИ.
/// Блюда узнаются по словам в названии позиций чека; вина — по виду бутылки
/// на «Барной полке» (wine_red_light, wine_red_full, …).

class WineStyle {
  final String kind;
  final String label;
  final String serve;
  const WineStyle(this.kind, this.label, this.serve);
}

const Map<String, WineStyle> kWineStyles = {
  'sparkling': WineStyle('sparkling', 'Игристое (брют)', '6–8 °C, во флюте'),
  'wine_white_crisp': WineStyle('wine_white_crisp', 'Белое свежее', '8–10 °C'),
  'wine_white_rich': WineStyle('wine_white_rich', 'Белое полнотелое', '10–12 °C'),
  'wine_rose': WineStyle('wine_rose', 'Розовое', '8–10 °C'),
  'wine_red_light': WineStyle('wine_red_light', 'Красное лёгкое', '14–16 °C, чуть прохладнее комнаты'),
  'wine_red_full': WineStyle('wine_red_full', 'Красное плотное', '16–18 °C, дать подышать 10–15 минут'),
  'wine_sweet': WineStyle('wine_sweet', 'Сладкое, десертное', '8–10 °C, маленький бокал'),
  'port': WineStyle('port', 'Портвейн', '14–16 °C, маленький бокал'),
  'sherry': WineStyle('sherry', 'Херес', 'фино — 7–9 °C, олоросо — 12–14 °C'),
};

class DishKind {
  final String id;
  final String label;
  final List<String> words;

  /// Стили вина по убыванию — лучшее первым.
  final List<String> styles;
  final String why;
  final String pitch;
  const DishKind(this.id, this.label, this.words, this.styles, this.why, this.pitch);
}

const List<DishKind> kDishKinds = [
  DishKind('steak', 'Стейк и красное мясо', ['стейк', 'рибай', 'стриплойн', 'говядин', 'телятин', 'тартар', 'бургер', 'вырезк', 'мачете', 'антрекот', 'шашлык', 'beef', 'steak'],
      ['wine_red_full', 'wine_red_light'],
      'Танины плотного красного «смягчают» жир и белок мяса — вкус становится сочнее, а вино — мягче.',
      'К стейку советую плотное красное — оно раскроет сочность мяса.'),
  DishKind('lamb', 'Баранина', ['баранин', 'ягнят', 'каре ягн', 'lamb'],
      ['wine_red_full', 'wine_red_light'],
      'Пряный жир баранины любит насыщенные, чуть пряные вина — сира, каберне, саперави.',
      'К баранине — насыщенное красное с пряной ноткой, классическое сочетание.'),
  DishKind('pork', 'Свинина и колбаски', ['свинин', 'свиная', 'рёбр', 'ребр', 'колбас', 'сосиск', 'бекон', 'карбонад', 'pork'],
      ['wine_red_light', 'wine_white_rich', 'wine_rose'],
      'Свинина нежнее говядины — ей подходят лёгкие красные и полнотелые белые.',
      'К свинине хорошо лёгкое красное — не перебьёт вкус мяса.'),
  DishKind('poultry', 'Птица', ['курин', 'цыпл', 'курица', 'индейк', 'утк', 'утин', 'chicken', 'duck', 'цезарь с кур'],
      ['wine_white_rich', 'wine_red_light', 'wine_rose'],
      'Курица и индейка — полнотелое белое или лёгкое красное; утка — пино нуар.',
      'К птице советую мягкое белое или лёгкое красное — нежно и сбалансированно.'),
  DishKind('fish', 'Белая рыба', ['треск', 'судак', 'дорадо', 'сибас', 'палтус', 'минтай', 'тилап', 'рыба', 'fish'],
      ['wine_white_crisp', 'sparkling', 'wine_rose'],
      'Свежая кислотность белого вина работает как лимон к рыбе — подчёркивает вкус.',
      'К рыбе — свежее белое, оно сыграет как капля лимона.'),
  DishKind('salmon', 'Лосось и жирная рыба', ['лосос', 'сёмг', 'семг', 'форел', 'тунец', 'угорь', 'salmon'],
      ['wine_white_rich', 'wine_rose', 'wine_red_light'],
      'Жирной рыбе нужно вино с телом — полнотелое белое, розовое или даже лёгкое красное.',
      'К лососю отлично подойдёт розовое или шардоне.'),
  DishKind('seafood', 'Морепродукты', ['кревет', 'миди', 'устриц', 'кальмар', 'осьмин', 'гребеш', 'краб', 'лобстер', 'морепрод', 'shrimp'],
      ['wine_white_crisp', 'sparkling', 'wine_rose'],
      'Минеральные свежие белые и брют — классика к морепродуктам и устрицам.',
      'К морепродуктам — свежее белое или брют, очень по-средиземноморски.'),
  DishKind('sushi', 'Суши и роллы', ['ролл', 'суши', 'сашими', 'нигири', 'филадельф', 'калифорн', 'темпур'],
      ['wine_white_crisp', 'sparkling', 'wine_rose'],
      'К рису, рыбе и соевому соусу — свежее белое с лёгкой сладостью (рислинг) или брют.',
      'К роллам хорошо идёт рислинг или игристое — свежо и легко.'),
  DishKind('pasta_tomato', 'Паста и блюда с томатами', ['болоньез', 'аррабьят', 'томат', 'лазань', 'маринара', 'наполетан'],
      ['wine_red_light', 'wine_red_full', 'wine_rose'],
      'Кислотность томатов требует вина с такой же кислотностью — итальянские красные (кьянти).',
      'К пасте с томатами — итальянское красное, как в Италии.'),
  DishKind('pasta_cream', 'Паста со сливками и грибами', ['карбонар', 'сливоч', 'альфредо', 'гриб', 'трюфел', 'ризотто', 'жюльен'],
      ['wine_white_rich', 'wine_red_light', 'sparkling'],
      'Сливочным и грибным блюдам подходит маслянистое полнотелое белое или пино нуар.',
      'К сливочной пасте — шардоне, оно повторит её мягкость.'),
  DishKind('pizza', 'Пицца', ['пицц', 'маргарит', 'пепперон', 'pizza'],
      ['wine_red_light', 'wine_rose', 'sparkling'],
      'Пицце — простое сочное красное или ламбруско.',
      'К пицце отлично идёт лёгкое красное — как в Неаполе.'),
  DishKind('cheese_hard', 'Твёрдые сыры', ['пармезан', 'чеддер', 'гауд', 'маасдам', 'сырн тарел', 'сырная тарел', 'грана', 'пекорино'],
      ['wine_red_full', 'port', 'wine_white_rich'],
      'Выдержанные сыры дружат с плотными красными и портвейном.',
      'К сырной тарелке советую плотное красное или портвейн.'),
  DishKind('cheese_soft', 'Мягкие и голубые сыры', ['бри', 'камамбер', 'горгонзол', 'дорблю', 'рокфор', 'моцарел', 'буррат', 'страчател'],
      ['wine_sweet', 'sparkling', 'wine_white_crisp'],
      'Голубые сыры — со сладким вином (контраст солёного и сладкого), моцарелла — со свежим белым.',
      'К голубому сыру — бокал десертного вина, это классика.'),
  DishKind('salad', 'Салаты и овощи', ['салат', 'овощ', 'греческ', 'цезарь', 'капрезе', 'боул', 'хумус', 'фалафел'],
      ['wine_white_crisp', 'wine_rose', 'sparkling'],
      'Зелень и заправки с кислинкой — свежее белое (совиньон блан) или розовое.',
      'К салату — свежее белое, совиньон блан подчеркнёт зелень.'),
  DishKind('spicy', 'Острое и азиатское', ['остр', 'том ям', 'карри', 'вок', 'кимчи', 'чили', 'тайск', 'пад тай', 'хинкал', 'шаурм'],
      ['wine_white_crisp', 'wine_rose', 'sparkling'],
      'Остроту гасит лёгкая сладость и свежесть — рислинг, гевюрцтраминер, розовое. Танины и крепость усиливают жжение.',
      'К острому — полусухой рислинг или розовое, они смягчат остроту.'),
  DishKind('dessert_choc', 'Шоколадные десерты', ['шоколад', 'брауни', 'фондан', 'тирамису', 'чизкейк шоколад', 'торт'],
      ['port', 'wine_sweet', 'wine_red_full'],
      'Вино должно быть слаще десерта: портвейн и десертные вина.',
      'К шоколадному десерту — бокал портвейна.'),
  DishKind('dessert_fruit', 'Фруктовые десерты и выпечка', ['чизкейк', 'панакот', 'мороже', 'штрудел', 'фрукт', 'ягод', 'тарт', 'макарун', 'эклер', 'пирог', 'медовик'],
      ['wine_sweet', 'sparkling'],
      'Лёгкие десерты — с москато, асти или десертным белым.',
      'К десерту — сладкое игристое или москато.'),
  DishKind('snacks', 'Закуски и снеки', ['брускет', 'тапас', 'чипс', 'гренк', 'крылыш', 'наггет', 'начос', 'кесадиль', 'фри', 'оливк', 'хамон', 'прошутто', 'мясная тарел'],
      ['sparkling', 'wine_rose', 'wine_white_crisp'],
      'Солёные закуски отлично идут с брютом и розовым — освежают между кусочками.',
      'К закускам — игристое, оно освежит после каждого кусочка.'),
];

class WinePick {
  final WineStyle style;

  /// Бутылки с полки этого стиля (названия).
  final List<String> bottles;
  final int rank;
  const WinePick(this.style, this.bottles, this.rank);
}

class PairingResult {
  final DishKind dish;
  final List<WinePick> picks;
  const PairingResult(this.dish, this.picks);

  /// Лучший стиль, который есть на полке.
  WinePick? get best => picks.where((p) => p.bottles.isNotEmpty).firstOrNull;
}

class WinePairing {
  WinePairing._();

  /// Виды блюд по названиям позиций чека (порядок — как встретились).
  static List<DishKind> dishesOf(Iterable<String> itemNames) {
    final out = <DishKind>[];
    for (final raw in itemNames) {
      final n = raw.toLowerCase().replaceAll('ё', 'е');
      for (final d in kDishKinds) {
        if (out.contains(d)) continue;
        if (d.words.any((w) => n.contains(w.replaceAll('ё', 'е')))) out.add(d);
      }
    }
    return out;
  }

  /// Вина к виду блюда: стили по порядку, у каждого — бутылки с полки.
  /// [shelf] — (вид, название) бутылок «в наличии».
  static PairingResult pair(DishKind dish, Iterable<({String kind, String name})> shelf) {
    final picks = <WinePick>[];
    for (var i = 0; i < dish.styles.length; i++) {
      final kind = dish.styles[i];
      final style = kWineStyles[kind] ?? WineStyle(kind, barLabel(kind), '');
      picks.add(WinePick(style, [for (final b in shelf) if (b.kind == kind) b.name], i));
    }
    return PairingResult(dish, picks);
  }

  /// Одно вино на весь стол: стиль, который подходит к наибольшему числу
  /// блюд (ранг ниже — лучше) и есть на полке.
  static WinePick? forTable(List<DishKind> dishes, Iterable<({String kind, String name})> shelf) {
    if (dishes.isEmpty) return null;
    final score = <String, int>{};
    for (final d in dishes) {
      for (var i = 0; i < d.styles.length; i++) {
        score[d.styles[i]] = (score[d.styles[i]] ?? 0) + (d.styles.length - i) * 10;
      }
    }
    final list = shelf.toList();
    final ranked = score.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    for (final e in ranked) {
      final bottles = [for (final b in list) if (b.kind == e.key) b.name];
      if (bottles.isNotEmpty) return WinePick(kWineStyles[e.key] ?? WineStyle(e.key, barLabel(e.key), ''), bottles, 0);
    }
    return null;
  }
}
