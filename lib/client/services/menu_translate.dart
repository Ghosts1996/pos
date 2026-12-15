import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../build_info.dart';
import '../../services/gateway_api.dart';
import '../i18n/guest_lang.dart';

/// Автоперевод меню гостя (RU / EN / 中文 / TR / DE / AR / Ирон) — как в веб-версии гостя.
///
/// Перевод делает ИИ заведения на сервере и хранит его там же
/// (`/guestMenuTranslate`): сервер отдаёт словарь «русский текст → перевод».
/// Переводятся только названия и описания позиций и разделов; в заказ и на
/// кухню уходит русское название. Перечень позиций 18+ остаётся на русском
/// (ст. 19 закона № 15-ФЗ). Только SaaS.
class MenuTranslate extends ChangeNotifier {
  MenuTranslate._();
  static final MenuTranslate instance = MenuTranslate._();

  static const langs = [('ru', 'RU'), ('en', 'EN'), ('zh', '中文'), ('es', 'ES'), ('tr', 'TR'), ('de', 'DE'), ('ar', 'AR'), ('os', 'Ирон'), ('kk', 'ҚАЗ'), ('uz', 'UZ')];
  static const _prefKey = 'zg_menu_lang';

  String lang = 'ru';
  /// null — ещё не спрашивали; true/false — ответ сервера.
  bool? available;
  bool busy = false;
  String error = '';
  final Map<String, Map<String, String>> _dict = {};
  final Set<String> _followTried = {};
  String _tenant = '';
  bool _probing = false;

  /// Перевод строки на выбранный язык; нет перевода — как есть.
  String tr(String text) {
    if (lang == 'ru' || text.isEmpty) return text;
    return _dict[lang]?[text.trim()] ?? text;
  }

  /// Гость сменил язык приложения — подгрузить перевод заведения на него.
  void followGuestLang() {
    final code = GuestLang.instance.code;
    if (busy || available != true || _dict.containsKey(code) || !_followTried.add('$_tenant|$code')) return;
    if (code != 'ru' && langs.any((l) => l.$1 == code)) choose(code, silent: true);
  }

  /// Для надписей приложения: перевод текста заведения или null.
  String? venueText(String text) {
    final code = GuestLang.instance.code;
    if (code == 'ru' || text.isEmpty) return null;
    return _dict[code]?[text.trim()];
  }

  @override
  void notifyListeners() {
    super.notifyListeners();
    GuestLang.instance.refresh();
  }

  /// Спрашивает сервер, есть ли у заведения перевод (один раз на заведение),
  /// и включает язык, выбранный гостем в прошлый раз.
  Future<void> probe(String tenantId) async {
    if (!kSaasMode || tenantId.isEmpty) return;
    if (_tenant != tenantId) {
      _tenant = tenantId;
      _dict.clear();
      available = null;
      lang = 'ru';
    }
    if (available != null || _probing) return;
    _probing = true;
    try {
      final r = await GatewayApi.post('guestMenuTranslate', {'lang': 'en', 'probe': true});
      available = r['available'] == true;
    } catch (_) {
      available = false;
    } finally {
      _probing = false;
    }
    notifyListeners();
    if (available == true) {
      // Меню — на языке интерфейса, который выбрал гость (кнопка «Язык»).
      final want = GuestLang.instance.code;
      if (want != 'ru' && langs.any((l) => l.$1 == want)) await choose(want, silent: true);
    }
  }

  Future<void> choose(String next, {bool silent = false}) async {
    error = '';
    if (next == 'ru' || _dict.containsKey(next)) {
      lang = next;
      await _save();
      notifyListeners();
      return;
    }
    busy = true;
    if (!silent) notifyListeners();
    try {
      final r = await GatewayApi.post('guestMenuTranslate', {'lang': next}, const Duration(seconds: 90));
      if (r['available'] == false) {
        available = false;
        error = 'Перевод меню в этом заведении недоступен';
      } else {
        final map = r['map'];
        _dict[next] = {
          if (map is Map)
            for (final e in map.entries)
              if (e.value is String) e.key.toString(): e.value as String,
        };
        lang = next;
        await _save();
      }
    } catch (e) {
      error = 'Не удалось перевести меню: ${e is GatewayException ? e.message : e}';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> _save() async {
    try {
      (await SharedPreferences.getInstance()).setString(_prefKey, lang);
    } catch (_) {}
  }

  @visibleForTesting
  void debugSet({required String lang, Map<String, String> dict = const {}, bool? available = true}) {
    this.lang = lang;
    this.available = available;
    if (lang != 'ru') _dict[lang] = Map.of(dict);
    notifyListeners();
  }
}
