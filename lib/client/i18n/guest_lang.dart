import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../build_info.dart';

/// Язык интерфейса приложения гостя (8 языков), как в веб-версии гостя.
///
/// Словари — `assets/i18n/<язык>.json`, их собирает
/// `node tool/i18n/build-guest-i18n.js` из одного источника для веба и
/// Android. Ключ — русский текст экрана, «{}» — подставляемая часть
/// (число, сумма, имя): «Заказ №{}» переводит и «Заказ №17».
///
/// Тексты не надо оборачивать вручную: экраны гостя используют свой `Text`
/// (`tr_text.dart`), он переводит строку сам. Юридические тексты (согласия,
/// перечень позиций 18+) в словаре не лежат и остаются на русском.
class GuestLang extends ChangeNotifier {
  GuestLang._();
  static final GuestLang instance = GuestLang._();

  static const langs = <({String id, String name, String ru})>[
    (id: 'ru', name: 'Русский', ru: 'Русский'),
    (id: 'en', name: 'English', ru: 'Английский'),
    (id: 'zh', name: '中文', ru: 'Китайский'),
    (id: 'es', name: 'Español', ru: 'Испанский'),
    (id: 'de', name: 'Deutsch', ru: 'Немецкий'),
    (id: 'tr', name: 'Türkçe', ru: 'Турецкий'),
    (id: 'ar', name: 'العربية', ru: 'Арабский'),
    (id: 'os', name: 'Ирон æвзаг', ru: 'Осетинский'),
    (id: 'kk', name: 'Қазақ тілі', ru: 'Казахский'),
    (id: 'uz', name: 'Oʻzbekcha', ru: 'Узбекский'),
  ];
  static const _prefKey = 'zg_lang';

  String _code = 'ru';
  String get code => _code;
  bool get isRtl => _code == 'ar';
  String get name => langs.firstWhere((l) => l.id == _code, orElse: () => langs.first).name;

  final Map<String, String> _exact = {};
  final List<_Tpl> _tpls = [];
  bool _loaded = false;

  static final _cyr = RegExp('[А-Яа-яЁё]');
  static final _holeRe = RegExp(r'\{(\d?)\}');
  static String _norm(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  /// Язык, выбранный на этом телефоне в прошлый раз. Только SaaS.
  Future<void> restore() async {
    if (!kSaasMode || _loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_prefKey) ?? prefs.getString('zg_menu_lang');
      if (saved != null && saved != 'ru' && langs.any((l) => l.id == saved)) await set(saved, save: false);
    } catch (_) {}
  }

  /// Сменить язык. false — словарь не загрузился (язык прежний).
  Future<bool> set(String next, {bool save = true}) async {
    if (!langs.any((l) => l.id == next)) next = 'ru';
    if (next != 'ru') {
      try {
        final raw = await rootBundle.loadString('assets/i18n/$next.json');
        compile((jsonDecode(raw) as Map)['map'] as Map? ?? const {});
      } catch (e) {
        debugPrint('GuestLang: нет словаря $next: $e');
        return false;
      }
    } else {
      _exact.clear();
      _lowerMap = null;
      _tpls.clear();
    }
    _code = next;
    if (save) {
      try {
        await (await SharedPreferences.getInstance()).setString(_prefKey, next);
      } catch (_) {}
    }
    notifyListeners();
    return true;
  }

  /// Для тестов: язык без загрузки словаря из ресурсов.
  @visibleForTesting
  set debugCode(String value) {
    _code = value;
    notifyListeners();
  }

  @visibleForTesting
  void compile(Map map) {
    _exact.clear();
    _lowerMap = null;
    _tpls.clear();
    map.forEach((k, v) {
      final src = k.toString();
      final out = v.toString();
      if (!_holeRe.hasMatch(src)) {
        _exact[src] = out;
        return;
      }
      final parts = src.split(_holeRe);
      final literal = parts.join();
      if (!_cyr.hasMatch(literal)) return;
      final need = parts.fold<String>('', (a, b) => b.length > a.length ? b : a);
      _tpls.add(_Tpl(
        RegExp('^${parts.map(RegExp.escape).join('(.*?)')}\$', dotAll: true),
        out,
        need,
        literal.length,
        _cyr.allMatches(literal).length,
      ));
    });
    _tpls.sort((a, b) => b.len.compareTo(a.len));
  }

  /// Перевод строки; нет перевода — как есть.
  String tr(String text) {
    if (_code == 'ru' || text.isEmpty || !_cyr.hasMatch(text)) return text;
    // Несколько строк (правила заведения, описание) — по строке: перевод
    // заведения хранит каждую строку правил отдельно, без маркера «- ».
    if (text.contains('\n')) {
      return text.split('\n').map((line) {
        final m = RegExp(r'^(\s*(?:[-•*]\s*)?)(.*?)(\s*)$').firstMatch(line)!;
        final body = m.group(2)!;
        return body.isEmpty ? line : '${m.group(1)}${tr(body)}${m.group(3)}';
      }).join('\n');
    }
    final key = _norm(text);
    final hit = _exact[key];
    if (hit != null) return _keepEdges(text, hit);
    // «Доброй ночи,» — знак в конце; «АФИША» — заголовок заглавными.
    final punct = RegExp(r'^(.*?)([,:.!?…]+)$').firstMatch(key);
    if (punct != null) {
      final w = _exact[punct.group(1)!] ?? _upper(punct.group(1)!);
      if (w != null) return _keepEdges(text, '$w${punct.group(2)}');
    }
    final up = _upper(key);
    if (up != null) return _keepEdges(text, up);
    for (final tp in _tpls) {
      if (tp.need.isNotEmpty && !key.contains(tp.need)) continue;
      final m = tp.re.firstMatch(key);
      if (m == null) continue;
      final vals = [for (var i = 1; i <= m.groupCount; i++) m.group(i) ?? ''];
      // Короткий шаблон («{} в {}») не трогает русский текст заведения.
      if (tp.letters < 8 && vals.any((v) => _cyr.hasMatch(v) && !_exact.containsKey(_norm(v)))) continue;
      final ready = vals.map((v) => _exact[_norm(v)] ?? v).toList();
      var i = 0;
      final out = tp.out.replaceAllMapped(_holeRe, (mm) {
        final n = mm.group(1) ?? '';
        final v = n.isNotEmpty ? (int.parse(n) < ready.length ? ready[int.parse(n)] : '') : (i < ready.length ? ready[i] : '');
        i++;
        return v;
      });
      return _keepEdges(text, out);
    }
    // «5 позиций», «3 бонуса»: число и слово из словаря.
    final num = RegExp(r'^([·•\s]*[+−-]?[\d\s.,]+)\s(\S+)$').firstMatch(key);
    if (num != null) {
      final w = _exact[num.group(2)!];
      if (w != null) return _keepEdges(text, '${num.group(1)} $w');
    }
    // «Стол 4», «Стол 6 (VIP)»: слово «Стол» — из словаря, имя стола — как есть.
    final stol = _exact['Стол'];
    final tbl = RegExp(r'^([^А-Яа-яЁё]*)Стол\s+(.+)$').firstMatch(key);
    if (stol != null && tbl != null) {
      final rest = tbl.group(2)!;
      return _keepEdges(text, '${tbl.group(1)}$stol ${venueFallback?.call(rest) ?? rest}');
    }
    // Список блюд «Название ×2, Название ×1» (история визитов) — по позициям.
    if (key.contains(' ×')) {
      var any = false;
      final out = key.split(', ').map((p) {
        final m = RegExp(r'^(.+?) ×(\d+)$').firstMatch(p);
        if (m == null) return p;
        final name = m.group(1)!;
        final t = _exact[name] ?? venueFallback?.call(name);
        if (t == null) return p;
        any = true;
        return '$t ×${m.group(2)}';
      }).join(', ');
      if (any) return _keepEdges(text, out);
    }
    // Тексты заведения (афиша, правила, меню) — из перевода заведения.
    final venue = venueFallback?.call(text);
    return venue ?? text;
  }

  Map<String, String>? _lowerMap;

  /// Перевод текстов заведения (`MenuTranslate`); подключается при запуске.
  static String? Function(String text)? venueFallback;

  /// Пришёл перевод заведения — перерисовать надписи.
  void refresh() => notifyListeners();

  /// Текст заглавными («БЫСТРЫЕ ДЕЙСТВИЯ») — ищем без учёта регистра.
  String? _upper(String key) {
    if (key != key.toUpperCase() || key == key.toLowerCase()) return null;
    final m = _lowerMap ??= {for (final e in _exact.entries) e.key.toLowerCase(): e.value};
    final v = m[key.toLowerCase()];
    return v?.toUpperCase();
  }

  static String _keepEdges(String src, String out) {
    final lead = RegExp(r'^\s*').firstMatch(src)!.group(0)!;
    final tail = RegExp(r'\s*$').firstMatch(src)!.group(0)!;
    return '$lead$out$tail';
  }
}

class _Tpl {
  final RegExp re;
  final String out;
  final String need;
  final int len;
  final int letters;
  _Tpl(this.re, this.out, this.need, this.len, this.letters);
}

/// Подписка экранов на язык: при смене языка перерисовываются все `Text`
/// гостя, даже `const`.
class GuestLangScope extends InheritedNotifier<GuestLang> {
  GuestLangScope({super.key, required super.child}) : super(notifier: GuestLang.instance);

  static GuestLang of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<GuestLangScope>()?.notifier ?? GuestLang.instance;
}

/// Перевод строки для полей, подсказок и сообщений (`hintText`, `labelText`,
/// тосты): `tr(context, 'Ваше имя')`.
String tr(BuildContext? context, String text) =>
    (context != null ? GuestLangScope.of(context) : GuestLang.instance).tr(text);
