import 'bar_ingredients.dart';
import 'cocktails.dart';

/// Подбор коктейлей из того, что есть на полке, — без ИИ и без токенов.
class CocktailMatch {
  final Cocktail cocktail;

  /// Обязательные ингредиенты, которых нет на полке (пусто — можно готовить).
  final List<String> missing;
  final int score;
  const CocktailMatch(this.cocktail, this.missing, this.score);
  bool get ready => missing.isEmpty;
}

/// Просьба гостя, разобранная по словам.
class GuestWish {
  final Set<String> tags;
  final Set<String> want;
  final Set<String> avoid;
  const GuestWish(this.tags, this.want, this.avoid);
  bool get isEmpty => tags.isEmpty && want.isEmpty && avoid.isEmpty;
}

class CocktailEngine {
  CocktailEngine._();

  /// Что есть на баре: виды бутылок «в наличии» + базовое (сахарный сироп,
  /// лимон, лайм, содовая, сахар, соль), если оно не отмечено «закончилось».
  static Set<String> haveFrom(Iterable<({String kind, bool inStock})> shelf) {
    final have = <String>{...kBarStaples};
    for (final i in shelf) {
      if (i.kind.isEmpty) continue;
      if (i.inStock) {
        have.add(i.kind);
      } else if (kBarStaples.contains(i.kind)) {
        // Базовое убираем, только если его нет ни в одной строке «в наличии».
        if (!shelf.any((x) => x.kind == i.kind && x.inStock)) have.remove(i.kind);
      }
    }
    return have;
  }

  /// Ингредиент не из справочника (вода, рассол, перец с кухни) — считаем,
  /// что он есть.
  static bool available(String key, Set<String> have) => barIngredient(key) == null || have.contains(key);

  static List<String> missingFor(Cocktail c, Set<String> have) => [
        for (final i in c.ingredients)
          if (!i.optional && !available(i.key, have)) i.key,
      ];

  /// Коктейли по полке и просьбе. [maxMissing] = 0 — только те, что можно
  /// приготовить сейчас; 1 — ещё и «не хватает одного».
  static List<CocktailMatch> match({
    required Set<String> have,
    Set<String> tags = const {},
    GuestWish? wish,
    String query = '',
    int maxMissing = 0,
  }) {
    final q = query.trim().toLowerCase();
    final allTags = {...tags, ...?wish?.tags};
    final out = <CocktailMatch>[];
    for (final c in kCocktails) {
      if (q.isNotEmpty && !c.name.toLowerCase().contains(q) && !c.en.toLowerCase().contains(q)) continue;
      if (allTags.isNotEmpty && !allTags.every((t) => c.tags.contains(t))) continue;
      final keys = {for (final i in c.ingredients) i.key};
      if (wish != null) {
        if (wish.avoid.any(keys.contains)) continue;
        if (wish.want.isNotEmpty && !wish.want.every(keys.contains)) continue;
      }
      final missing = missingFor(c, have);
      if (missing.length > maxMissing) continue;
      var score = 0;
      if (missing.isEmpty) score += 100;
      if (c.iba) score += 10;
      score += c.ingredients.where((i) => i.optional && have.contains(i.key)).length;
      out.add(CocktailMatch(c, missing, score));
    }
    out.sort((a, b) {
      final s = b.score.compareTo(a.score);
      return s != 0 ? s : a.cocktail.name.compareTo(b.cocktail.name);
    });
    return out;
  }

  static const Map<String, List<String>> _tagWords = {
    'sour': ['кисл', 'кисло', 'цитрус', 'sour'],
    'sweet': ['сладк', 'десерт', 'sweet'],
    'strong': ['крепк', 'покрепче', 'strong'],
    'fresh': ['свеж', 'освеж', 'лёгк', 'легк', 'лето', 'летн', 'fresh'],
    'creamy': ['сливоч', 'молоч', 'нежн', 'creamy'],
    'spicy': ['пря', 'остр', 'имбир', 'перц', 'spicy'],
    'bitter': ['горьк', 'горч', 'bitter'],
    'shot': ['шот', 'залпом', 'shot'],
    'long': ['длинн', 'лонг', 'высок', 'long'],
    'na': ['безалк', 'без алк', 'б/а', 'не пью', 'за рул', 'беремен', 'детск'],
  };

  /// «Что-то кислое на джине, но без апельсина» → теги, нужные и лишние виды.
  static GuestWish parseWish(String text) {
    final t = ' ${text.toLowerCase().replaceAll('ё', 'е')} ';
    final tags = <String>{};
    _tagWords.forEach((tag, words) {
      if (words.any((w) => t.contains(w.replaceAll('ё', 'е')))) tags.add(tag);
    });
    final want = <String>{};
    final avoid = <String>{};
    // «без …» — до запятой или следующего «без».
    for (final m in RegExp(r'без ([^,.;!?]+?)(?=,|\.|;|!|\?| и | но | без |$)').allMatches(t)) {
      final k = kindOfName(m.group(1)!);
      if (k.isNotEmpty && k != 'other') avoid.add(k);
    }
    final clean = t.replaceAll(RegExp(r'без [^,.;!?]+'), ' ');
    for (final word in clean.split(RegExp(r'[\s,.;!?]+'))) {
      if (word.length < 3) continue;
      final k = kindOfName(_stem(word));
      if (k.isNotEmpty && k != 'other' && !kBarStaples.contains(k)) want.add(k);
    }
    if (tags.contains('na')) want.clear();
    return GuestWish(tags, want, avoid);
  }

  /// «джином» → «джин», «текилой» → «текил»: падежи для поиска по справочнику.
  static String _stem(String w) {
    for (final end in ['ами', 'ями', 'ой', 'ей', 'ом', 'ем', 'ою', 'ую', 'ая', 'ое', 'ые', 'ых', 'ом', 'ах', 'ях', 'ом', 'у', 'а', 'е', 'ы']) {
      if (w.length > end.length + 3 && w.endsWith(end)) return w.substring(0, w.length - end.length);
    }
    return w;
  }
}
