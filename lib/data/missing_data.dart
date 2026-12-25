import 'dart:async';

import 'package:flutter/material.dart';

/// Что из показанного на экране может быть неполным: связи нет, а в памяти
/// устройства этого списка или настройки не было. Без пометки отчёт за месяц
/// или склад без интернета выглядели бы пустыми, будто продаж и товаров нет.
/// Отметка — за верхним экраном; плашку рисует MissingDataFrame.
class MissingData {
  MissingData._();

  static final ValueNotifier<int> revision = ValueNotifier(0);
  static final NavigatorObserver observer = _PageObserver();
  static final List<_Page> _pages = [];
  static bool _queued = false;

  /// Подписка [key] отдала экрану то, что нашлось в памяти.
  static void note(Object key) {
    if (_pages.isEmpty || !_pages.last.live.add(key)) return;
    _changed();
  }

  /// Сервер отказал в данных, которые кассе заведения видны всегда: устройство
  /// отключили или вход чужой. Отказ в остальном (ключи, чужие настройки) —
  /// обычное дело, о нём экран скажет сам.
  static void deny(String path) {
    final p = path.split('/');
    if (_pages.isEmpty || p.length < 3 || p.first != 'tenants' || !_core.contains(p[2])) return;
    if (_pages.last.denied) return;
    _pages.last.denied = true;
    _changed();
  }

  static const _core = {'tables', 'menuCategories', 'menuItems', 'sessions', 'employees', 'inventoryItems', 'shifts', 'reservations'};

  static bool get denied => _pages.isNotEmpty && _pages.last.denied;

  /// Сервер ответил на подписку [key] (или её больше не слушают).
  static void clear(Object key) {
    var had = false;
    for (final p in _pages) {
      if (p.live.remove(key)) had = true;
    }
    if (had) _changed();
  }

  /// Разовый запрос не прошёл, экран получил то, что нашлось в памяти. Движок
  /// переспросит сам и, если на сервере то же самое, снимет отметку
  /// ([settle]); иначе экран нужно открыть заново. null — отмечать нечего.
  static Object? noteOnce() {
    if (_pages.isEmpty) return null;
    final note = Object();
    _pages.last.once.add(note);
    _changed();
    return note;
  }

  static void settle(Object note) {
    var had = false;
    for (final p in _pages) {
      if (p.once.remove(note)) had = true;
    }
    if (had) _changed();
  }

  /// У экрана своя плашка «Нет интернета» (зал) — вторую не показываем.
  static void mute(Route<dynamic>? r) {
    for (final p in _pages) {
      if (p.route == r && !p.muted) {
        p.muted = true;
        _changed();
      }
    }
  }

  /// На верхнем экране есть неполные данные: придут сами ([waiting]) или
  /// экран нужно открыть заново ([stale]).
  static bool get waiting => _pages.isNotEmpty && !_pages.last.muted && _pages.last.live.isNotEmpty;
  static bool get stale => _pages.isNotEmpty && !_pages.last.muted && _pages.last.once.isNotEmpty;

  /// Верхний экран — для кнопки «Обновить» на плашке.
  static Route<dynamic>? get top => _pages.isEmpty ? null : _pages.last.route;

  /// Открыть экран заново можно, если на нём ничего не вводят: экран с
  /// несохранённой правкой сам не даёт себя закрыть.
  static bool canReopen(Route<dynamic> r) =>
      r is MaterialPageRoute && r.isCurrent && r.navigator != null && r.popDisposition != RoutePopDisposition.doNotPop;

  static void reopen(Route<dynamic> r) {
    if (!canReopen(r)) return;
    final same = r as MaterialPageRoute;
    r.navigator!.pushReplacement<void, void>(MaterialPageRoute(builder: same.builder, settings: same.settings));
  }

  // Отметка приходит и во время построения экрана — перерисовываем после.
  static void _changed() {
    if (_queued) return;
    _queued = true;
    scheduleMicrotask(() {
      _queued = false;
      revision.value++;
    });
  }
}

class _Page {
  final Route<dynamic> route;
  final Set<Object> live = {};
  bool denied = false;
  final Set<Object> once = {};
  bool muted = false;
  _Page(this.route);
}

class _PageObserver extends NavigatorObserver {
  void _remove(Route<dynamic>? r) {
    MissingData._pages.removeWhere((p) => p.route == r);
    MissingData._changed();
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is! PageRoute) return;
    MissingData._pages.add(_Page(route));
    MissingData._changed();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _remove(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) => _remove(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final i = MissingData._pages.indexWhere((p) => p.route == oldRoute);
    if (newRoute is PageRoute) {
      if (i >= 0) {
        MissingData._pages[i] = _Page(newRoute);
      } else {
        MissingData._pages.add(_Page(newRoute));
      }
      MissingData._changed();
    } else if (i >= 0) {
      _remove(oldRoute);
    }
  }
}
