/// Ответы ассистента зала по «Библии бармена» и «Библии мастера миксов» —
/// без ИИ и без интернета. Вопрос «как разжечь угли», «при какой
/// температуре подают игристое», «рецепт Негрони» находит главу справочника
/// или рецепт; те же главы уходят в подсказку ИИ, если он всё-таки нужен.
library;

import '../bar/bar_bible.dart';
import '../bar/bar_ingredients.dart';
import '../bar/cocktails.dart';
import '../hookah/hookah_bible.dart';

class StudyKnowledge {
  StudyKnowledge._();

  static String _norm(String s) => s
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(RegExp(r'[^a-zа-я0-9 ]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static const _stop = {
    'как',
    'что',
    'это',
    'для',
    'где',
    'при',
    'какой',
    'какая',
    'какое',
    'какие',
    'каком',
    'сколько',
    'можно',
    'нужно',
    'надо',
    'почему',
    'зачем',
    'чем',
    'его',
    'она',
    'они',
    'или',
    'так',
    'там',
    'тут',
    'все',
    'всё',
    'правильно',
    'расскажи',
    'скажи',
    'подскажи',
    'объясни',
    'такое',
    'значит',
    'про',
    'если',
    'был',
    'быть',
    'есть',
    'мне',
    'нам',
    'гостю',
    'гость',
    'делать',
    'сделать',
  };

  /// Основы слов (падежи не мешают), без служебных слов.
  static Set<String> _stems(String text) {
    final out = <String>{};
    for (final w in _norm(text).split(' ')) {
      if (w.length < 3 || _stop.contains(w)) continue;
      // «вода»/«воды», «колба»/«колбу»: без последней буквы, не длиннее 5.
      out.add(w.length >= 4 ? w.substring(0, (w.length - 1).clamp(3, 5)) : w);
    }
    return out;
  }

  static final _studyRe = RegExp(
      r'что так|чем отлич|как (правильно )?(пода|нали|разж|заби|мыт|мой|хран|приготов|сдела|вар|взби|завар|пить|пьют|забив|меня|чист|держ|собр)'
      r'|при как|температур|сколько|налива|какой бокал|в каком бокал|что знач|почему|зачем'
      r'|расскажи|как устро|горчит|мало дыма|пригор|выдержк|рецепт|пропорц|из чего дела|чем мыть|что налить|как подать');

  /// Похоже на вопрос «по учебнику».
  static bool looksLikeStudy(String question) => _studyRe.hasMatch(_norm(question));

  static List<BibleChapter> _chapters({required bool hookah}) => [
        ...kBarEncyclopedia,
        ...kBarMixology,
        if (hookah) ...kHookahAllChapters,
      ];

  /// Рецепт коктейля из справочника, если он назван в вопросе.
  static String? recipe(String question) {
    final q = ' ${_norm(question)} ';
    Cocktail? best;
    var len = 0;
    for (final c in kCocktails) {
      for (final n in [_norm(c.name), _norm(c.en)]) {
        if (n.length < 4) continue;
        final stem = n.length > 6 ? n.substring(0, n.length - 1) : n;
        if ((q.contains(' $n') || q.contains(' $stem')) && n.length > len) {
          best = c;
          len = n.length;
        }
      }
    }
    if (best == null) return null;
    final c = best;
    final parts = [
      for (final i in c.ingredients) '— ${barLabel(i.key)} ${i.amount}${i.optional ? ' (по желанию)' : ''}',
    ];
    return [
      '${c.name} (${c.en})',
      ...parts,
      'Метод: ${c.method.label.toLowerCase()}. ${c.method.how}',
      'Бокал: ${c.glass.label.toLowerCase()}${c.ice.isNotEmpty ? ', лёд: ${c.ice}' : ''}.',
      if (c.garnish.isNotEmpty) 'Гарнир: ${c.garnish}.',
      if (c.tip.isNotEmpty) c.tip,
      'Из справочника кассы · без ИИ.',
    ].join('\n');
  }

  /// Самые подходящие главы: (глава, очки), по убыванию.
  static List<(BibleChapter, int)> rank(String question, {required bool hookah}) {
    final q = _stems(question);
    if (q.isEmpty) return const [];
    final out = <(BibleChapter, int)>[];
    for (final c in _chapters(hookah: hookah)) {
      final title = _stems(c.title);
      final lead = _stems(c.lead);
      final body = _stems(c.points.join(' '));
      var score = 0;
      for (final w in q) {
        if (title.contains(w)) {
          score += 4;
        } else if (lead.contains(w)) {
          score += 2;
        } else if (body.contains(w)) {
          score += 1;
        }
      }
      if (score > 0) out.add((c, score));
    }
    out.sort((a, b) => b.$2.compareTo(a.$2));
    return out;
  }

  /// Ответ по справочнику или null.
  static String? answer(String question, {required bool hookah}) {
    if (!looksLikeStudy(question)) return null;
    final r = recipe(question);
    if (r != null && RegExp(r'рецепт|как (приготов|сдела|смеша)|из чего|состав|пропорц').hasMatch(_norm(question))) {
      return r;
    }
    final ranked = rank(question, hookah: hookah);
    if (ranked.isEmpty || ranked.first.$2 < 3) return null;
    final c = ranked.first.$1;
    final q = _stems(question);
    // Пункты, где есть слова вопроса; если таких нет — вся глава.
    final hits = c.points.where((p) => _stems(p).intersection(q).isNotEmpty).toList();
    final pts = hits.isEmpty ? c.points : hits.take(4).toList();
    return [
      c.title,
      c.lead,
      for (final p in pts) '— $p',
      'Из «Обучения» кассы · без ИИ.',
    ].join('\n');
  }

  /// Главы для подсказки ИИ (дёшево: две лучших, коротко).
  static String context(String question, {required bool hookah}) {
    final ranked = rank(question, hookah: hookah).where((r) => r.$2 >= 3).take(2);
    return [
      for (final (c, _) in ranked) 'СПРАВОЧНИК «${c.title}»: ${c.lead} ${c.points.join(' ')}',
    ].join('\n');
  }
}
