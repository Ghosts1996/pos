import '../../client/i18n/guest_lang.dart';
import '../../models/client_models.dart';
import '../../models/venue_models.dart';
import '../../utils/money.dart';
import '../../utils/table_label.dart' show bonusesLabel;

/// Частые вопросы гостя — без ИИ: адрес, часы, телефон, бонусы, ответы из
/// «Вопросов и ответов» заведения. Ответ мгновенный, точный и не тратит ни
/// токены, ни дневной лимит вопросов гостя. Не уверены — null, спросим ИИ.
class GuestBrain {
  GuestBrain._();

  static String _norm(String s) =>
      s.toLowerCase().replaceAll('ё', 'е').replaceAll(RegExp(r'[^a-zа-я0-9%]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

  static final _hours = RegExp(
      r'(до|со|с|во) скольки|часы работы|график работы|режим работы|когда (вы )?(открыва|закрыва|работа)|(вы )?(сейчас )?(открыты|работаете)( ли)?( (сейчас|сегодня|завтра))?$|как (вы )?работаете$');
  static final _where = RegExp(r'^(а )?(какой (у вас )?адрес|ваш адрес|адрес)|где вы (наход|располож)|где (находит|расположен)|как (к вам |до вас )?(добраться|доехать|пройти|проехать)');
  static final _phone = RegExp(r'(ваш|какой) (у вас )?(номер телефона|телефон|номер)|^телефон|как (вам )?позвонить|номер телефона$');
  static final _balance = RegExp(r'(сколько|какой) (у меня )?(бонус|балл|баланс|уровень)|мой (баланс|уровень)|мои бонусы|баланс бонусов');
  static final _bonusHow = RegExp(r'как (работа|начисля|потрат|списа|получ|копит)\S* (мои |эти )?(бонус|балл)|бонус\S* как работ|что такое бонус|как потратить бонус|программа лояльности');

  static const _days = ['понедельник', 'вторник', 'среду', 'четверг', 'пятницу', 'субботу', 'воскресенье'];

  /// Ответ без ИИ или null. [profile] читаем, только когда он нужен.
  static Future<String?> answer(String question, {required VenueProfile venue, required Future<ClientProfile?> Function() profile, DateTime? at}) async {
    // Ответы — по-русски: на другом языке отвечает ИИ.
    if (GuestLang.instance.code != 'ru') return null;
    final q = _norm(question);
    // Длинный вопрос почти всегда сложнее шаблона.
    if (q.isEmpty || q.split(' ').length > 9) return null;

    final faq = _faq(q, venue.faq);
    if (faq != null) return faq;
    if (_balance.hasMatch(q)) {
      final p = await profile();
      if (p == null) return null;
      return 'У вас ${bonusesLabel(p.bonusBalance.floor())}, уровень «${p.tier}». 1 бонус — это 1 ₽ при оплате на кассе.';
    }
    if (_bonusHow.hasMatch(q)) {
      if (ClientProfile.accrualOff) {
        return 'Бонусы за визиты у нас сейчас не начисляются. Накопленные можно потратить при оплате на кассе: 1 бонус — это 1 ₽.';
      }
      final tiers = ClientProfile.tiers.map((t) => '— ${t.name}: с ${rub(t.from)} — ${_pct(t.cashback)}%').join('\n');
      return '1 бонус — это 1 ₽. После оплаты счёта часть суммы возвращается бонусами, а чем больше сумма всех визитов, тем выше процент:\n$tiers\n'
          'Потратить бонусы можно при оплате на кассе: скажите сотруднику.';
    }
    if (_hours.hasMatch(q)) return _hoursText(venue, at ?? DateTime.now());
    if (_where.hasMatch(q) && venue.address.trim().isNotEmpty) {
      return 'Мы здесь: ${venue.address.trim()}.${venue.phone.trim().isEmpty ? '' : ' Не получается найти — звоните: ${venue.phone.trim()}.'}';
    }
    if (_phone.hasMatch(q) && venue.phone.trim().isNotEmpty) return 'Наш телефон: ${venue.phone.trim()}.';
    return null;
  }

  static String _pct(double v) => (v == v.roundToDouble() ? '${v.round()}' : '$v').replaceAll('.', ',');

  /// Вопрос из списка заведения: почти те же слова.
  static String? _faq(String q, List<VenueFaq> faq) {
    const filler = {'какой', 'какая', 'какие', 'есть', 'вас', 'нас', 'можно', 'как', 'что', 'это', 'для', 'или', 'мне', 'там'};
    Set<String> words(String s) =>
        {for (final w in _norm(s).split(' ')) if (w.length > 2 && !filler.contains(w)) w.length > 5 ? w.substring(0, 5) : w};
    final a = words(q);
    if (a.isEmpty) return null;
    for (final f in faq) {
      if (f.answer.trim().isEmpty) continue;
      final b = words(f.question);
      if (b.isEmpty) continue;
      final common = a.intersection(b).length;
      // Одно слово на одно слово («парковка»), иначе — хотя бы два общих.
      final same = common >= 2 || (a.length == 1 && b.length == 1);
      if (same && common / (a.length > b.length ? a.length : b.length) >= 0.75) return f.answer.trim();
    }
    return null;
  }

  static String? _hoursText(VenueProfile v, DateTime now) {
    String day(int wd) => (v.workingHours[wd] ?? '').trim();
    if (![for (var d = 1; d <= 7; d++) day(d)].any((h) => h.isNotEmpty)) return null;
    // После полуночи ещё идёт вчерашняя смена — подробности за нас скажет ИИ.
    final today = day(now.weekday);
    final head = today.isEmpty ? 'Сегодня выходной.' : 'Сегодня работаем: $today.';
    final all = [for (var d = 1; d <= 7; d++) day(d)];
    if (all.toSet().length == 1) return '${head.substring(0, head.length - 1)}, и так каждый день.';
    return '$head\n${[
      for (var d = 1; d <= 7; d++) '— в ${_days[d - 1]}: ${all[d - 1].isEmpty ? 'выходной' : all[d - 1]}',
    ].join('\n')}'.replaceAll('в вторник', 'во вторник');
  }
}
