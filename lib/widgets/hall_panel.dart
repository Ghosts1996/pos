import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/reservation_model.dart';
import '../models/session_model.dart';
import '../models/table_model.dart';
import '../theme/app_colors.dart';
import '../utils/bill_split.dart';
import '../utils/constants.dart';
import '../utils/hall_layout.dart';
import '../utils/table_label.dart';
import 'app_backdrop.dart';
import 'clock_ticker.dart';
import 'dish_photo.dart';
import 'hall_table_art.dart';
import 'soft_shadow.dart';

String _rub(double v) => formatKopecks((v * 100).round());

/// Всё, что зал знает о столе прямо сейчас.
class HallTableInfo {
  final TableModel table;
  final SessionModel? session;
  final TableState state;
  final ReservationModel? reservation;
  final bool call;

  /// Гость прислал заказ из приложения — ждёт «В чек».
  final bool order;
  const HallTableInfo({required this.table, this.session, required this.state, this.reservation, this.call = false, this.order = false});

  HallSignal get signal => hallSignal(state, call: call, order: order, toServe: toServe);

  int get checks => table.activeSessionIds.length;

  /// Готово на кухне и ждёт официанта.
  int get toServe => session?.orderItems.fold<int>(0, (a, i) => a + i.toServe) ?? 0;

  DateTime? get end => session?.plannedEnd ?? table.busyUntil;

  /// Сколько осталось; null — стол без ограничения времени.
  Duration? rest(DateTime now) {
    final e = end;
    if (!state.isBusy || e == null) return null;
    final r = e.difference(now);
    return AppConstants.isUnlimitedRemaining(r) ? null : r;
  }

  /// Доля оставшегося времени, 0…1.
  double? left(DateTime now) {
    final r = rest(now), s = session;
    if (r == null) return null;
    final total = s == null ? 0 : s.plannedEnd.difference(s.startTime).inSeconds;
    return total > 0 ? (r.inSeconds / total).clamp(0.0, 1.0) : 1;
  }

  bool get urgent => call || order || state == TableState.overdue || state == TableState.ending || toServe > 0;

  /// Кто за столом: подпись счёта, у брони — имя гостя.
  String get who => (state.isBusy ? session?.guestTag : reservation?.guestName)?.trim() ?? '';

  /// Подпись под названием: гости, время, бронь. Имя — отдельно ([who]).
  /// [live] — с секундами: карточка перерисовывает строку раз в секунду.
  String caption(DateTime now, {bool zone = false, bool live = false}) {
    final s = session;
    final parts = <String>[];
    if (state.isBusy) {
      final r = rest(now);
      if (r != null) {
        parts.add(r.isNegative ? 'время вышло ${hallTimeLabel(r).substring(1)} назад' : 'ещё ${live ? hallClockLabel(r) : hallTimeLabel(r)}');
      } else if (s != null) {
        parts.add('сидят ${live ? hallClockLabel(now.difference(s.startTime)) : hallTimeLabel(now.difference(s.startTime))}');
      }
      if (checks > 1) {
        parts.add('$checks ${pluralRu(checks, 'чек', 'чека', 'чеков')}');
      } else if (s != null && s.guests > 0) {
        parts.add('${s.guests} ${pluralRu(s.guests, 'гость', 'гостя', 'гостей')}');
      }
    } else if (reservation != null) {
      final r = reservation!;
      parts.add('бронь ${hhmm(r.startTime)}');
      parts.add('${r.guestsCount} ${pluralRu(r.guestsCount, 'гость', 'гостя', 'гостей')}');
    } else {
      parts.add('свободен, ${seatsLabel(table.seats)}');
    }
    if (zone && table.zone.isNotEmpty) parts.add(table.zone);
    return parts.join(', ');
  }

  Color get tone => switch (signal) {
        HallSignal.ending => HallArt.now.ending,
        HallSignal.reserved => AppColors.textMuted,
        final s => HallArt.now.tone(s) ?? AppColors.textMuted,
      };
}

/// Карточка выбранного стола под схемой (телефон) или справа от неё
/// (планшет, моноблок). Стол не выбран — «Сейчас в зале».
class HallPanel extends StatelessWidget {
  const HallPanel({
    super.key,
    required this.info,
    required this.all,
    required this.now,
    required this.photos,
    required this.wide,
    required this.onOpen,
    required this.onMenu,
    required this.onPay,
    required this.onStart,
    required this.onPick,
    this.hidden = false,
    this.onHide,
  });

  final HallTableInfo? info;
  final List<HallTableInfo> all;
  final DateTime now;

  /// Фото блюд по id позиции меню.
  final Map<String, String> photos;
  final bool wide;
  final VoidCallback onOpen, onMenu, onPay, onStart;
  final ValueChanged<TableModel> onPick;

  /// Полоска «сколько занято» свёрнута до стрелки (телефон).
  final bool hidden;
  final ValueChanged<bool>? onHide;

  @override
  Widget build(BuildContext context) => info == null ? _summary(context) : _table(context, info!);

  static const _title = TextStyle(fontSize: 24, fontWeight: FontWeight.w700, letterSpacing: -0.7, height: 1.12);

  Widget _money(double v, {double size = 24}) => FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerRight,
        child: Text(_rub(v),
            maxLines: 1,
            style: _title.copyWith(fontSize: size, color: AppColors.textPrimary, fontFeatures: const [FontFeature.tabularFigures()])),
      );

  Widget _table(BuildContext context, HallTableInfo i) {
    final s = i.session;
    final low = MediaQuery.sizeOf(context).height < 700;
    final lines = s?.orderItems ?? const <OrderItem>[];
    final head = InkWell(
      key: const Key('hall-panel-open'),
      borderRadius: BorderRadius.circular(18),
      onTap: i.state.isBusy ? onOpen : onStart,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Expanded(
              flex: 3,
              child: Text(hallTitle(i.table.name),
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: _title.copyWith(color: AppColors.textPrimary)),
            ),
            if (s != null && s.totalWithDiscount > 0) ...[
              const SizedBox(width: 12),
              Expanded(flex: 2, child: Align(alignment: Alignment.centerRight, child: _money(s.totalWithDiscount))),
            ],
            if (i.state.isBusy) Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
          ]),
          const SizedBox(height: 3),
          // Имя — первым и во всю ширину карточки: его не должно обрезать.
          if (i.state.isBusy) TickerBuilder(builder: (_, t) => _caption(i, t, live: true)) else _caption(i, now),
        ]),
      ),
    );
    final buttons = Row(children: [
      if (i.state.isBusy && i.checks > 1)
        Expanded(child: _big('Выбрать чек', onOpen))
      else if (i.state.isBusy && lines.isEmpty)
        Expanded(child: _big('Добавить блюда', onMenu))
      else if (i.state.isBusy) ...[
        OutlinedButton(
          key: const Key('hall-panel-menu'),
          style: OutlinedButton.styleFrom(minimumSize: const Size(0, 56), padding: const EdgeInsets.symmetric(horizontal: 24)),
          onPressed: onMenu,
          child: const Text('Меню', style: TextStyle(fontSize: 16.5)),
        ),
        const SizedBox(width: 10),
        Expanded(child: _big('Оплатить', onPay)),
      ] else
        Expanded(child: _big('Открыть стол', onStart)),
    ]);
    if (wide) {
      return _side(
        head: head,
        body: lines.isEmpty
            ? const SizedBox.shrink()
            : ListView.separated(
                padding: const EdgeInsets.symmetric(vertical: 4),
                itemCount: lines.length,
                separatorBuilder: (_, __) => const Divider(),
                itemBuilder: (_, n) => _line(lines[n]),
              ),
        foot: buttons,
      );
    }
    return _bottom(low, [
      head,
      if (lines.isNotEmpty && i.checks <= 1) ...[
        SizedBox(height: low ? 8 : 12),
        SizedBox(height: low ? 52 : 64, child: _dishes(lines)),
      ],
      SizedBox(height: low ? 10 : 14),
      buttons,
    ]);
  }

  Widget _caption(HallTableInfo i, DateTime at, {bool live = false}) => Text.rich(
        TextSpan(children: [
          if (i.who.isNotEmpty)
            TextSpan(text: '${i.who}, ', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
          TextSpan(text: i.caption(at, live: live)),
        ]),
        maxLines: wide ? 2 : 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: i.tone, fontFeatures: const [FontFeature.tabularFigures()]),
      );

  Widget _big(String label, VoidCallback onTap) => FilledButton(
        key: const Key('hall-panel-main'),
        style: FilledButton.styleFrom(minimumSize: const Size(0, 56), padding: const EdgeInsets.symmetric(horizontal: 14)),
        onPressed: onTap,
        child: FittedBox(fit: BoxFit.scaleDown, child: Text(label, maxLines: 1, style: const TextStyle(fontSize: 17))),
      );

  /// Что в счёте: до четырёх фото, а у меню без фото — названиями.
  Widget _dishes(List<OrderItem> lines) {
    final pics = lines.where((l) => (photos[l.menuItemId] ?? '').isNotEmpty).toList();
    if (pics.isEmpty) {
      return Align(
        alignment: Alignment.centerLeft,
        child: Text(
          lines.map((l) => l.qty > 1 ? '${l.name} × ${l.qty}' : l.name).join(', '),
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 14.5, height: 1.35, color: AppColors.textPrimary.withValues(alpha: 0.86)),
        ),
      );
    }
    final shown = pics.take(4).toList();
    final more = lines.length - shown.length;
    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      for (final (n, l) in shown.indexed) ...[
        if (n > 0) const SizedBox(width: 8),
        Expanded(
          child: Stack(fit: StackFit.expand, children: [
            DishPhoto(url: photos[l.menuItemId]!, name: l.name, radius: 18),
            if (l.qty > 1 || (n == shown.length - 1 && more > 0))
              Positioned(
                right: 6,
                top: 6,
                child: Container(
                  constraints: const BoxConstraints(minWidth: 24),
                  height: 24,
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(horizontal: 7),
                  decoration: BoxDecoration(color: const Color(0xC7180F08), borderRadius: BorderRadius.circular(12)),
                  child: Text(n == shown.length - 1 && more > 0 ? 'ещё $more' : '${l.qty}',
                      style: const TextStyle(color: Color(0xFFFDF3E2), fontSize: 12.5, fontWeight: FontWeight.w700, height: 1.1)),
                ),
              ),
          ]),
        ),
      ],
    ]);
  }

  Widget _line(OrderItem l) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(children: [
          DishPhoto(url: photos[l.menuItemId] ?? '', name: l.name, radius: 14, width: 46, height: 46),
          const SizedBox(width: 13),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(l.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600, height: 1.2, color: AppColors.textPrimary)),
              if (l.qty > 1 || l.toServe > 0)
                Text(l.toServe > 0 ? 'готово, заберите' : '${l.qty} × ${_rub(l.price)}',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: l.toServe > 0 ? FontWeight.w700 : FontWeight.w500,
                        color: l.toServe > 0 ? AppColors.success : AppColors.textMuted)),
            ]),
          ),
          const SizedBox(width: 8),
          Text(_rub(l.total),
              style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.textPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()])),
        ]),
      );

  /// «Сейчас в зале»: сколько занято, гостей и денег в счетах, и что скоро.
  Widget _summary(BuildContext context) {
    final low = MediaQuery.sizeOf(context).height < 700;
    final busy = all.where((i) => i.state.isBusy).toList();
    final guests = busy.fold<int>(0, (a, i) => a + (i.session?.guests ?? 0));
    final sum = busy.fold<double>(0, (a, i) => a + (i.session?.totalWithDiscount ?? 0));
    final next = _next();
    Widget cell(String value, String label, {int flex = 1}) => Expanded(
          flex: flex,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(value,
                    maxLines: 1,
                    style: _title.copyWith(
                        fontSize: wide ? 22 : 19, letterSpacing: -0.4, color: AppColors.textPrimary, fontFeatures: const [FontFeature.tabularFigures()]))),
            const SizedBox(height: 1),
            Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: wide ? 13 : 12.5, color: AppColors.textMuted)),
          ]),
        );
    final cells = Row(children: [
      cell('${busy.length} из ${all.length}', 'занято', flex: 4),
      const SizedBox(width: 10),
      cell('$guests', pluralRu(guests, 'гость', 'гостя', 'гостей'), flex: 3),
      const SizedBox(width: 10),
      cell(_rub(sum), 'в счетах', flex: 5),
      if (!wide) _info(context),
    ]);
    final soon = [
      for (final e in next.take(wide ? 6 : 1))
        InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => onPick(e.$1.table),
          child: SizedBox(
            height: wide ? 44 : 40,
            child: Row(children: [
              Icon(e.$2, size: 19, color: e.$4),
              const SizedBox(width: 11),
              Expanded(
                child: Text(e.$3,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: wide ? 15 : 14.5, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
              ),
              if (!wide && next.length > 1)
                Text('ещё ${next.length - 1}', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textMuted)),
              Icon(Icons.chevron_right_rounded, size: 20, color: AppColors.textMuted),
            ]),
          ),
        ),
    ];
    final title = Row(children: [
      Expanded(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text('Сейчас в зале', maxLines: 1, style: _title.copyWith(color: AppColors.textPrimary)),
        ),
      ),
      _info(context),
    ]);
    if (wide) {
      return _side(
        head: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [title, const SizedBox(height: 14), cells]),
        body: ListView(padding: const EdgeInsets.only(top: 10), children: [
          const Divider(),
          const SizedBox(height: 6),
          if (soon.isEmpty) _hint() else ...soon,
        ]),
        foot: null,
      );
    }
    final urgent = next.where((e) => e.$1.urgent).firstOrNull?.$4;
    // Одна строка событий есть всегда: появилось событие — схема не прыгает.
    return GestureDetector(
      onVerticalDragEnd: onHide == null
          ? null
          : (d) {
              final v = d.primaryVelocity ?? 0;
              if (v.abs() > 150 && (v > 0) != hidden) onHide!(v > 0);
            },
      child: AnimatedSize(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: hidden
            ? Center(heightFactor: 1, child: _grip(urgent))
            : RaisedPanel(
                key: const Key('hall-summary'),
                margin: const EdgeInsets.fromLTRB(8, 0, 8, 6),
                padding: EdgeInsets.zero,
                child: Stack(alignment: Alignment.topCenter, children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(18, onHide == null ? 10 : 20, 8, low ? 2 : 6),
                    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      cells,
                      Divider(height: low ? 6 : 10, endIndent: 10),
                      if (soon.isEmpty) SizedBox(height: 40, child: Align(alignment: Alignment.centerLeft, child: _hint())) else ...soon,
                    ]),
                  ),
                  if (onHide != null) _grip(null),
                ]),
              ),
      ),
    );
  }

  /// Ручка полоски: стрелка вниз прячет, вверх — поднимает. Всегда на одном
  /// месте, посередине. Спрятана, а за столом срочное — рядом точка его цвета.
  Widget _grip(Color? urgent) => Semantics(
        button: true,
        label: hidden ? 'Показать, сколько занято' : 'Скрыть',
        child: InkWell(
          key: Key(hidden ? 'hall-show' : 'hall-hide'),
          borderRadius: BorderRadius.circular(22),
          onTap: () => onHide!(!hidden),
          child: SizedBox(
            width: 128,
            height: hidden ? 40 : 44,
            child: Stack(alignment: Alignment.topCenter, children: [
              if (hidden)
                Positioned(
                  top: 6,
                  child: Container(width: 84, height: 26, decoration: RaisedPanel.decoration(13).copyWith(boxShadow: const [])),
                ),
              Positioned(
                top: hidden ? 15 : 9,
                child: TweenAnimationBuilder<double>(
                  tween: Tween(end: hidden ? -1 : 1),
                  duration: const Duration(milliseconds: 220),
                  builder: (_, v, __) => CustomPaint(size: const Size(28, 7), painter: _Chevron(v, AppColors.textMuted)),
                ),
              ),
              if (urgent != null)
                Positioned(
                  top: 14,
                  right: 30,
                  child: Container(
                      width: 9,
                      height: 9,
                      decoration: SoftBoxDecoration(shape: BoxShape.circle, color: urgent, boxShadow: [BoxShadow(color: urgent.withValues(alpha: .6), blurRadius: 7)])),
                ),
            ]),
          ),
        ),
      );

  /// «i» — что значит цвет стола.
  Widget _info(BuildContext context) => IconButton(
        key: const Key('hall-legend'),
        tooltip: 'Что значат цвета',
        onPressed: () => _showLegend(context),
        icon: Icon(Icons.info_outline_rounded, size: 23, color: AppColors.textMuted),
      );

  /// Настоящий стол в этом состоянии: цвет в подсказке — ровно тот, что на схеме.
  static Widget _sample(HallSignal s) {
    final art = HallArt.now;
    final seated = !const [HallSignal.free, HallSignal.reserved].contains(s);
    return SizedBox.square(
      dimension: 52,
      child: FittedBox(
        child: CustomPaint(
          size: const Size.square(kHallTile),
          painter: HallTablePainter(
            TableModel(id: 'legend', name: '', x: 0, y: 0, seats: 4),
            HallTableLook(
              busy: seated,
              alarm: seated ? art.tone(s) : null,
              reserved: s == HallSignal.reserved,
              left: s == HallSignal.busy ? 0.6 : (s == HallSignal.ending ? 0.15 : null),
              guests: 4,
            ),
          ),
        ),
      ),
    );
  }

  /// Каким цветом что значит.
  static String _colorName(HallSignal s) => switch (s) {
        HallSignal.free => HallArt.isLight ? 'Песочный' : 'Тёмный с золотым краем',
        HallSignal.busy => HallArt.isLight ? 'Тёмно-коричневый, по краю — сколько осталось времени' : 'Золотой, по краю — сколько осталось времени',
        HallSignal.reserved => 'Фиолетовый, на столе — время брони',
        HallSignal.ending => 'Оранжевый',
        HallSignal.ready => 'Зелёный',
        HallSignal.order => 'Голубой',
        HallSignal.call || HallSignal.overdue => 'Красный',
      };

  static Widget legend() => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final s in const [
            HallSignal.free,
            HallSignal.busy,
            HallSignal.ending,
            HallSignal.ready,
            HallSignal.order,
            HallSignal.call,
            HallSignal.reserved,
          ])
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(children: [
                _sample(s),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(s == HallSignal.call ? 'Гость зовёт или время вышло' : s.label,
                        style: TextStyle(fontSize: 16, height: 1.2, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
                    const SizedBox(height: 2),
                    Text(_colorName(s), style: TextStyle(fontSize: 13.5, height: 1.25, color: AppColors.textMuted)),
                  ]),
                ),
              ]),
            ),
        ],
      );

  static void _showLegend(BuildContext context) => showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (context) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text('Что значит цвет стола', style: _title.copyWith(fontSize: 21, color: AppColors.textPrimary)),
              const SizedBox(height: 10),
              legend(),
            ]),
          ),
        ),
      );

  Widget _hint() => Padding(
        padding: EdgeInsets.symmetric(vertical: wide ? 10 : 0),
        child: Text('Нажмите на стол, чтобы открыть счёт',
            maxLines: wide ? 3 : 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: wide ? 14.5 : 13.5, color: AppColors.textMuted)),
      );

  /// Ближайшие события зала: зовут, готово, время вышло, бронь.
  List<(HallTableInfo, IconData, String, Color)> _next() {
    final out = <(int, HallTableInfo, IconData, String, Color)>[];
    for (final i in all) {
      final name = hallTitle(i.table.name);
      if (i.call) out.add((-1000000, i, Icons.notifications_active, '$name: зовёт гость', HallArt.now.call));
      if (i.order) out.add((-700000, i, Icons.shopping_bag, '$name: новый заказ от гостя', HallArt.now.tone(HallSignal.order)!));
      if (i.toServe > 0) out.add((-500000, i, Icons.room_service, '$name: готово ${i.toServe}, заберите', AppColors.success));
      final r = i.rest(now);
      if (r != null && r.inMinutes < 60) {
        out.add((
          r.inMinutes,
          i,
          Icons.schedule,
          r.isNegative ? '$name: время вышло' : '$name освободится через ${hallTimeLabel(r)}',
          r.inMinutes < AppConstants.warningThresholdMinutes ? i.tone : AppColors.textMuted,
        ));
      }
      final b = i.reservation;
      if (b != null) {
        final m = b.startTime.difference(now).inMinutes;
        out.add((m, i, Icons.event, '$name: бронь ${m < 0 ? 'с ' : 'в '}${hhmm(b.startTime)}', AppColors.palette.tableReserved));
      }
    }
    out.sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final e in out) (e.$2, e.$3, e.$4, e.$5)];
  }

  Widget _bottom(bool low, List<Widget> children) => RaisedPanel(
        margin: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        padding: EdgeInsets.fromLTRB(18, low ? 12 : 15, 18, low ? 12 : 15),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
      );

  Widget _side({required Widget head, required Widget body, required Widget? foot}) => RaisedPanel(
        margin: const EdgeInsets.fromLTRB(0, 4, 12, 12),
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          head,
          const SizedBox(height: 10),
          Expanded(child: body),
          if (foot != null) ...[const SizedBox(height: 14), foot],
        ]),
      );
}

/// Номер стола в кружке с кольцом времени — тот же знак, что на схеме.
class HallTableBadge extends StatelessWidget {
  const HallTableBadge({super.key, required this.info, required this.now, this.size = 56});
  final HallTableInfo info;
  final DateTime now;
  final double size;

  @override
  Widget build(BuildContext context) {
    final art = HallArt.now;
    final busy = info.state.isBusy, tone = art.tone(info.signal);
    final (a, b) = art.top(tone, busy: busy);
    final name = hallShortName(info.table.name);
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _BadgePainter(
          fill: [a, b],
          ring: art.ringOn(tone),
          left: busy ? (info.left(now) ?? 1) : null,
          dashed: info.state == TableState.reserved,
        ),
        child: Padding(
          padding: EdgeInsets.all(size * 0.17),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: name.length > 7 ? 64 : 120),
              child: Text(name,
                  maxLines: 2,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: name.length <= 3 ? 20 : 15,
                      height: 1.05,
                      fontWeight: FontWeight.w700,
                      color: art.onTop(tone, busy: busy))),
            ),
          ),
        ),
      ),
    );
  }
}

class _BadgePainter extends CustomPainter {
  _BadgePainter({required this.fill, required this.ring, required this.left, required this.dashed});
  final List<Color> fill;
  final Color ring;
  final double? left;
  final bool dashed;

  @override
  void paint(Canvas canvas, Size size) {
    final r = Offset.zero & size;
    canvas.drawOval(
        r, Paint()..shader = LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: fill).createShader(r));
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.8
      ..strokeCap = StrokeCap.round;
    final arc = r.deflate(2.6);
    final v = left;
    if (v != null) {
      canvas.drawArc(arc, 0, math.pi * 2, false, p..color = ring.withValues(alpha: 0.24));
      canvas.drawArc(arc, -math.pi / 2, math.pi * 2 * (v < 0.01 ? 1 : v), false, p..color = ring);
    } else if (dashed) {
      p
        ..strokeWidth = 2
        ..color = ring;
      const n = 16;
      for (var i = 0; i < n; i++) {
        canvas.drawArc(arc, math.pi * 2 * i / n, math.pi / n, false, p);
      }
    }
  }

  @override
  bool shouldRepaint(_BadgePainter old) => old.left != left || old.ring != ring || old.dashed != dashed || old.fill.first != fill.first;
}

/// Стол, который занят или ждёт гостей: слева сам стол со стульями и
/// временем на столешнице, справа — чей он, сколько в счёте и что заказали.
class HallTableRow extends StatelessWidget {
  const HallTableRow(
      {super.key, required this.info, required this.now, required this.onTap, this.showZone = false, this.photos = const {}});
  final HallTableInfo info;
  final DateTime now;
  final VoidCallback onTap;
  final bool showZone;

  /// Фото блюд по id позиции меню.
  final Map<String, String> photos;

  /// Кто за столом — без времени: оно на столешнице.
  String get _who {
    final s = info.session, r = info.reservation;
    final parts = <String>[];
    void guests(int n) {
      if (n > 0) parts.add('$n ${pluralRu(n, 'гость', 'гостя', 'гостей')}');
    }

    if (info.state.isBusy) {
      if (s != null && s.guestTag.isNotEmpty) parts.add(s.guestTag);
      if (info.checks > 1) {
        parts.add('${info.checks} ${pluralRu(info.checks, 'чек', 'чека', 'чеков')}');
      } else if (s != null) {
        guests(s.guests);
      }
    } else if (r != null) {
      if (r.guestName.isNotEmpty) parts.add(r.guestName);
      guests(r.guestsCount);
    }
    if (showZone && info.table.zone.isNotEmpty) parts.add(info.table.zone);
    return parts.join(', ');
  }

  /// Самое важное про стол — одной плашкой.
  (String, Color)? get _status {
    final art = HallArt.now;
    if (info.call) return ('Гость зовёт', art.call);
    if (info.order) return ('Новый заказ', art.tone(HallSignal.order)!);
    if (info.toServe > 0) return ('Подать ${info.toServe}', AppColors.success);
    if (info.state == TableState.overdue) return ('Время вышло', art.call);
    if (info.state == TableState.ending) return ('Скоро уходят', art.ending);
    if (info.session?.precheckAt != null) return ('Предчек', AppColors.accent);
    if (info.state.isBusy && info.reservation != null) {
      return ('Бронь в ${hhmm(info.reservation!.startTime)}', AppColors.palette.tableReserved);
    }
    if (info.state == TableState.reserved) return ('Ждём гостей', AppColors.palette.tableReserved);
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final s = info.session;
    final sum = s?.totalWithDiscount ?? 0;
    final lines = s?.orderItems ?? const <OrderItem>[];
    final status = _status;
    final urgent = info.urgent && status != null;
    final pics = [for (final l in lines) if ((photos[l.menuItemId] ?? '').isNotEmpty) l];
    final count = lines.fold<int>(0, (a, l) => a + l.qty);
    return Semantics(
      button: true,
      label: '${info.table.name}, ${info.state.label}${info.call ? ', гость зовёт' : ''}${info.who.isEmpty ? '' : ', ${info.who}'}, ${info.caption(now)}',
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: SoftBoxDecoration(
          borderRadius: BorderRadius.circular(26),
          boxShadow: [
            BoxShadow(
                color: AppColors.isLight ? const Color(0x175E4628) : const Color(0x380A0502), blurRadius: 14, offset: const Offset(0, 5)),
          ],
        ),
        child: Material(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(26),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Container(
                width: 106,
                padding: const EdgeInsets.all(8),
                color: urgent ? Color.lerp(AppColors.secondary, status.$2, AppColors.isLight ? 0.2 : 0.24) : AppColors.secondary,
                child: FittedBox(child: _TableFace(info: info, now: now)),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(15, 11, 16, 11),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Expanded(
                        child: Text(hallTitle(info.table.name),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 19, height: 1.15, fontWeight: FontWeight.w700, letterSpacing: -0.5, color: AppColors.textPrimary)),
                      ),
                      if (sum > 0) ...[
                        const SizedBox(width: 10),
                        Text(_rub(sum),
                            maxLines: 1,
                            style: TextStyle(
                                fontSize: 19,
                                height: 1.15,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.5,
                                color: AppColors.textPrimary,
                                fontFeatures: const [FontFeature.tabularFigures()])),
                      ],
                    ]),
                    const SizedBox(height: 2),
                    Text(_who,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 14, height: 1.25, color: AppColors.textMuted)),
                    const Spacer(),
                    SizedBox(
                      height: 30,
                      child: Row(children: [
                        if (status != null)
                          Expanded(
                              child: Align(alignment: Alignment.centerLeft, child: _StatusPill(status.$1, status.$2, solid: urgent)))
                        else
                          Expanded(
                            child: Text(
                                [
                                  count > 0 ? '$count ${pluralRu(count, 'блюдо', 'блюда', 'блюд')}' : 'Заказа ещё нет',
                                  if (info.rest(now) != null) 'до ${hhmm(info.end!)}' else 'без ограничения',
                                ].join(', '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: AppColors.textMuted)),
                          ),
                        if (pics.isNotEmpty) ...[const SizedBox(width: 8), _photoStack(pics)],
                      ]),
                    ),
                  ]),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  /// Блюда стола — внахлёст, не больше трёх и «+N».
  Widget _photoStack(List<OrderItem> pics) {
    final show = pics.take(3).toList();
    final more = pics.length - show.length;
    const d = 30.0, step = 21.0;
    Widget ring(Widget child) => Container(
          width: d,
          height: d,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(shape: BoxShape.circle, color: AppColors.surface),
          child: child,
        );
    return SizedBox(
      width: d + step * (show.length - 1 + (more > 0 ? 1 : 0)),
      height: d,
      child: Stack(children: [
        for (final (n, l) in show.indexed)
          Positioned(left: step * n, child: ring(DishPhoto(url: photos[l.menuItemId]!, name: l.name, radius: 15))),
        if (more > 0)
          Positioned(
            left: step * show.length,
            child: ring(DecoratedBox(
              decoration: BoxDecoration(shape: BoxShape.circle, color: AppColors.surfaceElevated),
              child: Center(
                child: Text('+$more',
                    textScaler: TextScaler.noScaling,
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
              ),
            )),
          ),
      ]),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill(this.text, this.color, {required this.solid});
  final String text;
  final Color color;
  final bool solid;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: solid ? color : AppColors.wash(color, 0.16),
          borderRadius: BorderRadius.circular(15),
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(text,
              maxLines: 1,
              style: TextStyle(
                  fontSize: 13.5, height: 1.25, fontWeight: FontWeight.w700, color: solid ? AppColors.on(color) : AppColors.textPrimary)),
        ),
      );
}

/// Стол со стульями, как на схеме; на столешнице — сколько осталось или во
/// сколько бронь. Длинный и угловой рисуем квадратным: в карточке мельчают.
class _TableFace extends StatelessWidget {
  const _TableFace({required this.info, required this.now});
  final HallTableInfo info;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final art = HallArt.now;
    final round = info.table.shape == 'circle' || info.table.shape == 'oval';
    final t = info.table.copyWith(shape: round ? 'circle' : 'rect', rotation: 0);
    final size = hallTileSize(t);
    final top = hallTopRect(t, size);
    final busy = info.state.isBusy;
    final rest = info.rest(now);
    final s = info.session;
    final label = busy
        ? (rest != null
            ? hallTimeLabel(rest)
            : s != null
                ? hallTimeLabel(now.difference(s.startTime))
                : '')
        : info.reservation != null
            ? hhmm(info.reservation!.startTime)
            : '';
    final alarm = info.state == TableState.reserved ? null : art.tone(info.signal);
    final minutes = label.endsWith(' мин') ? label.substring(0, label.length - 4) : null;
    return SizedBox.fromSize(
      size: size,
      child: Stack(children: [
        CustomPaint(
          size: size,
          painter: HallTablePainter(
            t,
            HallTableLook(
              busy: busy,
              call: info.call,
              alarm: alarm,
              left: info.left(now),
              reserved: info.state == TableState.reserved,
              guests: s?.guests ?? 0,
            ),
          ),
        ),
        Positioned.fromRect(
          rect: top.deflate(9),
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(text: minutes ?? label, style: TextStyle(fontSize: minutes != null ? 27 : 19, fontWeight: FontWeight.w700, letterSpacing: -0.8)),
                  if (minutes != null) const TextSpan(text: '\nмин', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                ]),
                textAlign: TextAlign.center,
                textScaler: TextScaler.noScaling,
                style: TextStyle(height: 1.02, color: art.onTop(info.call ? art.call : alarm ?? (info.state == TableState.reserved ? art.reserved : null), busy: busy), fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

/// Свободный стол: сам стол, название и сколько мест.
class HallFreeTile extends StatelessWidget {
  const HallFreeTile({super.key, required this.table, required this.onTap, this.showZone = false});
  final bool showZone;
  final TableModel table;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final size = hallTileSize(table);
    return Semantics(
      button: true,
      label: '${table.name}, свободен, ${seatsLabel(table.seats)}',
      excludeSemantics: true,
      child: Material(
        color: AppColors.isLight ? AppColors.surface : AppColors.background,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: BorderSide(color: AppColors.border.withValues(alpha: AppColors.isLight ? 0 : 0.7)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 12, 8, 10),
            child: Column(children: [
              Expanded(
                child: Center(
                  child: FittedBox(
                    child: CustomPaint(
                      size: size,
                      painter: HallTablePainter(table, const HallTableLook()),
                      child: SizedBox.fromSize(size: size),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(hallTitle(table.name),
                    maxLines: 1,
                    style: TextStyle(fontSize: 16, height: 1.2, fontWeight: FontWeight.w700, letterSpacing: -0.3, color: AppColors.textPrimary)),
              ),
              Text(showZone && table.zone.isNotEmpty ? table.zone : seatsLabel(table.seats),
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, height: 1.25, color: AppColors.textMuted)),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Широкая пологая стрелка: 1 — вниз, −1 — вверх.
class _Chevron extends CustomPainter {
  const _Chevron(this.turn, this.color);
  final double turn;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final d = size.height / 2 * turn, y = size.height / 2;
    canvas.drawPath(
        Path()
          ..moveTo(0, y - d)
          ..lineTo(size.width / 2, y + d)
          ..lineTo(size.width, y - d),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round);
  }

  @override
  bool shouldRepaint(_Chevron old) => old.turn != turn || old.color != color;
}
