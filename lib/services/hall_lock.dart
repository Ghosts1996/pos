import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Закреплённый вид схемы: точка холста в середине экрана, масштаб и
/// размер экрана, при котором закрепили (на другом размере видна та же
/// часть зала).
class HallLockedView {
  final double cx, cy, scale, width, height;
  const HallLockedView(this.cx, this.cy, this.scale, this.width, this.height);

  List<double> toJson() => [cx, cy, scale, width, height];

  static HallLockedView? from(Object? v) {
    if (v is! List || v.length != 5 || v.any((x) => x is! num || !x.isFinite)) return null;
    final d = [for (final x in v) (x as num).toDouble()];
    return d[2] > 0 && d[3] > 0 && d[4] > 0 ? HallLockedView(d[0], d[1], d[2], d[3], d[4]) : null;
  }
}

/// «Замок» карты зала (только SaaS): закрепили — схема не двигается и не
/// меняет масштаб от случайного касания, столы нажимаются как обычно.
/// Память устройства `zal_hall_lock`: у каждой кассы свой экран.
class HallLock {
  HallLock._();

  static const _pref = 'zal_hall_lock';
  static bool locked = false;
  static final Map<String, HallLockedView> views = {};

  static Future<void> load() async {
    locked = false;
    views.clear();
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_pref);
      if (raw == null) return;
      final j = jsonDecode(raw) as Map<String, dynamic>;
      locked = j['locked'] == true;
      (j['views'] as Map? ?? const {}).forEach((k, v) {
        final view = HallLockedView.from(v);
        if (view != null) views['$k'] = view;
      });
    } catch (_) {
      // Память недоступна или испорчена — схема просто не закреплена.
    }
  }

  static Future<void> lock(String id, HallLockedView view) {
    locked = true;
    views[id] = view;
    return _save();
  }

  static Future<void> unlock() {
    locked = false;
    return _save();
  }

  static Future<void> _save() async {
    try {
      await (await SharedPreferences.getInstance()).setString(
          _pref, jsonEncode({'locked': locked, 'views': {for (final e in views.entries) e.key: e.value.toJson()}}));
    } catch (_) {}
  }
}
