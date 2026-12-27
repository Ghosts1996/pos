import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../services/win/attention_stub.dart' if (dart.library.ffi) '../services/win/attention_ffi.dart';
import '../services/web/web_host.dart';
import '../theme/app_colors.dart';

/// Одно сообщение поверх кассы.
class WinAlert {
  final int id;
  final String title, body;
  final bool urgent;
  final DateTime at;
  const WinAlert(this.id, this.title, this.body, this.urgent, this.at);
}

/// Уведомления кассы на Windows и на айфоне (веб-касса): система для них плагина не даёт, поэтому
/// касса показывает их сама — карточкой справа сверху на любом экране, со
/// звуком. Те же события, что приходят на Android: вызов гостя, заказ из
/// приложения, бронь, «готово» и напоминания по времени.
class WinAlerts {
  WinAlerts._();

  static final ValueNotifier<List<WinAlert>> now = ValueNotifier(const []);
  static final _timers = <int, Timer>{};
  static final _hide = <int, Timer>{};
  static final _seen = <int, DateTime>{};

  /// Тесты слушают вместо звука.
  static void Function({required bool urgent}) attention = kIsWeb ? WebHost.beep : winAttention;

  static void show(int id, String title, String body, {bool urgent = false}) {
    // То же событие второй раз (обновился список) — без второго звука.
    final t = DateTime.now(), was = _seen[id];
    if (was != null && t.difference(was) < const Duration(minutes: 1)) return;
    _seen
      ..removeWhere((_, x) => t.difference(x) > const Duration(minutes: 5))
      ..[id] = t;
    final list = [...now.value.where((a) => a.id != id), WinAlert(id, title, body, urgent, t)];
    now.value = list.length > 4 ? list.sublist(list.length - 4) : list;
    attention(urgent: urgent);
    _hide.remove(id)?.cancel();
    _hide[id] = Timer(Duration(seconds: kIsWeb ? 10 : urgent ? 40 : 15), () => close(id)); // на айфоне карточка закрывает верх экрана
  }

  static void schedule(int id, DateTime when, String title, String body, {bool urgent = false}) {
    _timers.remove(id)?.cancel();
    final wait = when.difference(DateTime.now());
    if (wait.isNegative || wait > const Duration(days: 2)) return;
    _timers[id] = Timer(wait, () {
      _timers.remove(id);
      show(id, title, body, urgent: urgent);
    });
  }

  /// Убрать с экрана.
  static void close(int id) {
    _hide.remove(id)?.cancel();
    if (now.value.any((a) => a.id == id)) now.value = [...now.value.where((a) => a.id != id)];
  }

  /// Событие кончилось: и показанное, и отложенное.
  static void cancel(int id) {
    _timers.remove(id)?.cancel();
    close(id);
  }

  static void cancelAll() {
    for (final id in {..._timers.keys, ...now.value.map((a) => a.id)}) {
      cancel(id);
    }
  }
}

/// Карточки уведомлений поверх экранов кассы.
class WinAlertsHost extends StatelessWidget {
  final Widget child;
  const WinAlertsHost({super.key, required this.child});

  @override
  Widget build(BuildContext context) => Stack(children: [
        child,
        Positioned(
          top: 12,
          right: 12,
          width: math.min(340, MediaQuery.sizeOf(context).width - 24),
          child: ValueListenableBuilder<List<WinAlert>>(
            valueListenable: WinAlerts.now,
            builder: (_, list, __) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [for (final a in list.reversed) _card(a)],
            ),
          ),
        ),
      ]);

  Widget _card(WinAlert a) => Padding(
        key: ValueKey('win-alert-${a.id}'),
        padding: const EdgeInsets.only(bottom: 8),
        child: Material(
          color: AppColors.surface,
          elevation: 12,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: a.urgent ? AppColors.accent : AppColors.border),
          ),
          child: InkWell(
            onTap: () => WinAlerts.close(a.id),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(a.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: AppColors.textPrimary, fontSize: 16, fontWeight: FontWeight.w700)),
                    if (a.body.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(a.body,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: AppColors.textMuted, fontSize: 14, height: 1.3)),
                    ],
                  ]),
                ),
                SizedBox(width: 40, height: 40, child: Icon(Icons.close, size: 20, color: AppColors.textMuted)),
              ]),
            ),
          ),
        ),
      );
}
