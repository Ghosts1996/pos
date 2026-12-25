import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../utils/hourly.dart';

import '../build_info.dart';
import '../client/i18n/guest_lang.dart';

import '../models/reservation_model.dart';
import '../models/table_model.dart';
import '../theme/app_colors.dart';
import '../utils/bill_split.dart';
import '../utils/constants.dart';
import '../utils/hall_layout.dart';
import '../utils/table_label.dart';
import 'clock_ticker.dart';
import 'hall_table_art.dart';
import 'table_shape.dart';
import 'timer_display.dart';

/// Цвета состояний стола — общие для схемы, списка и сводки зала.
class TableStateColors {
  // Тона — в палитре темы (AppPalette.tableFree и соседи).
  static Color get free => AppColors.palette.tableFree;
  static Color get reserved => AppColors.palette.tableReserved;
  static Color get occupied => AppColors.palette.tableOccupied;
  static Color get ending => AppColors.warning;
  static Color get overdue => AppColors.danger;

  static Color of(TableState s) {
    switch (s) {
      case TableState.free:
        return free;
      case TableState.reserved:
        return reserved;
      case TableState.occupied:
        return occupied;
      case TableState.ending:
        return ending;
      case TableState.overdue:
        return overdue;
    }
  }

  static TableTone? _tone(TableState s) {
    final p = AppColors.palette;
    return switch (s) {
      TableState.free => p.toneFree,
      TableState.reserved => p.toneReserved,
      TableState.occupied => p.toneOccupied,
      TableState.ending => p.toneEnding,
      TableState.overdue => p.toneOverdue,
    };
  }

  /// Заливка плитки на схеме. Светлая тема — свой чистый тон у каждого
  /// состояния (свободный — мятный), тёмная — отсвет только у занятых.
  static Color fill(TableState s) =>
      _tone(s)?.fill ?? (s.isBusy ? Color.alphaBlend(of(s).withValues(alpha: 0.16), AppColors.surface) : AppColors.surface);

  /// Рамка плитки на схеме.
  static Color edge(TableState s, {bool strong = false}) =>
      _tone(s)?.edge ?? of(s).withValues(alpha: s.isBusy || strong ? 0.95 : 0.6);
}

/// Плитка стола на схеме зала. Все плитки одного тёмного тона, состояние —
/// цветом рамки, точки и подписи: внимание забирают только «время вышло» и
/// вызов гостя.
class TableTile extends StatelessWidget {
  /// Размер плитки на логическом холсте схемы (см. hall_layout.dart).
  static const double size = kHallTile;

  final TableModel table;
  final DateTime? plannedEnd; // конец ближайшего чека
  final DateTime? startTime; // начало этого чека — для стола «без ограничений»
  final VoidCallback? onTap;
  final bool isDraggablePreview;
  final int checkCount; // сколько чеков сейчас открыто на столе

  /// Подпись чека (кто сидит за столом) — видна прямо на плитке.
  final String? guestTag;

  /// Сумма счёта ближайшего чека.
  final double? billTotal;

  /// Ближайшая бронь на этот стол (для свободного стола).
  final ReservationModel? reservation;

  /// Гость за этим столом зовёт — на плитке колокольчик.
  final bool hasCall;

  /// Стол не подходит под выбранный фильтр — приглушён, но остаётся на
  /// своём месте, чтобы не терялась картина зала.
  final bool dimmed;

  /// Режим редактора: показываем только форму, имя и места.
  final bool editorMode;

  /// Приложение гостя: свободен — сколько мест, занят — без времени и суммы.
  final bool guestView;

  /// Гостей за столом — столько мест на схеме горит.
  final int guests;

  /// Гость прислал заказ из приложения, его ещё не приняли.
  final bool newOrder;

  /// Готовых блюд ждут официанта — на столе колпак с числом.
  final int toServe;

  /// Предчек распечатан: гости скоро заплатят.
  final bool precheck;

  /// Стол выбран на схеме — его карточка открыта рядом.
  final bool selected;

  /// Редактор: кнопка «Повернуть» прямо на плитке (для форм, у которых
  /// поворот что-то меняет).
  final VoidCallback? onRotate;

  const TableTile({
    super.key,
    required this.table,
    this.plannedEnd,
    this.startTime,
    this.onTap,
    this.isDraggablePreview = false,
    this.checkCount = 1,
    this.guestTag,
    this.billTotal,
    this.reservation,
    this.hasCall = false,
    this.dimmed = false,
    this.editorMode = false,
    this.guestView = false,
    this.guests = 0,
    this.newOrder = false,
    this.toServe = 0,
    this.precheck = false,
    this.selected = false,
    this.onRotate,
  });

  /// «4 места» на языке гостя.
  String get _seatsTr => seatsLabel(table.seats).split(' ').map(GuestLang.instance.tr).join(' ');

  /// SaaS: мебель — стол со стульями, стойка, угловой диван; по краю
  /// столешницы — кольцо оставшегося времени.
  Widget _art(BuildContext context, DateTime now) {
    final art = HallArt.now;
    final state = editorMode
        ? TableState.free
        : tableStateOf(table, now: now, plannedEnd: plannedEnd, reservation: reservation);
    final busy = state.isBusy;
    final end = guestView ? null : plannedEnd ?? table.busyUntil;
    final signal = guestView ? HallSignal.free : hallSignal(state, call: hasCall, order: newOrder, toServe: toServe);
    final alarm = signal == HallSignal.reserved ? null : art.tone(signal);
    double? left;
    String? time;
    if (busy && end != null) {
      final rest = end.difference(now);
      if (!AppConstants.isUnlimitedRemaining(rest)) {
        time = hallTimeLabel(rest);
        final total = startTime == null ? 0 : end.difference(startTime!).inSeconds;
        left = total > 0 ? (rest.inSeconds / total).clamp(0.0, 1.0) : 1;
      } else if (startTime != null) {
        time = hallTimeLabel(now.difference(startTime!));
      }
    }
    final size = hallTileSize(table);
    final top = hallTopRect(table, size);
    final name = editorMode && !guestView ? table.name.trim() : hallShortName(table.name);
    final main = selected ? art.onPicked : (busy ? art.text : art.textIdle);
    final sub = selected
        ? (signal == HallSignal.ending ? art.ending : alarm ?? art.onPickedSub)
        : busy
            ? art.toneOn(signal)
            : state == TableState.reserved
                ? art.reservedOn
                : art.textIdle;
    final flat = table.shape == 'bar' && table.rotation.isEven;
    final title = Text(
      name,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      textAlign: TextAlign.center,
      style: TextStyle(
          color: main,
          fontWeight: FontWeight.w700,
          fontSize: name.length <= 3 ? 25 : (name.length <= 7 ? 18 : 14.5),
          letterSpacing: -0.4,
          height: 1.08),
    );
    Text line(String t, {Color? color, double size = 13, FontWeight weight = FontWeight.w600}) => Text(t,
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
            color: color ?? sub, fontSize: size, fontWeight: weight, height: 1.2, fontFeatures: const [FontFeature.tabularFigures()]));
    final lines = <Widget>[
      if (editorMode || guestView && !busy)
        line(guestView ? _seatsTr : seatsLabel(table.seats), size: 12)
      else if (busy) ...[
        if (time != null) line(time),
        if (billTotal != null && billTotal! > 0)
          line(formatKopecks((billTotal! * 100).round()), color: main, size: 13, weight: FontWeight.w700),
        if (time == null && (billTotal == null || billTotal! <= 0)) line(guestView ? GuestLang.instance.tr('Занят') : 'Занят'),
      ] else if (state == TableState.reserved)
        line(hhmm(reservation!.startTime), size: 15, weight: FontWeight.w700),
    ];
    final label = flat
        ? Row(mainAxisSize: MainAxisSize.min, children: [ConstrainedBox(constraints: const BoxConstraints(maxWidth: 170), child: title), for (final l in lines) Padding(padding: const EdgeInsets.only(left: 14), child: l)])
        : Column(mainAxisSize: MainAxisSize.min, children: [title, if (lines.isNotEmpty) const SizedBox(height: 1), ...lines]);
    final nextGuest = busy && reservation != null && !editorMode;
    final who = editorMode || guestView ? '' : ((busy ? guestTag : state == TableState.reserved ? reservation?.guestName : null) ?? '').trim();
    final badge = hasCall
        ? _Badge(icon: Icons.notifications_active, color: art.call)
        : newOrder
            ? _Badge(icon: Icons.shopping_bag, color: art.tone(HallSignal.order)!)
        : toServe > 0
            ? _Badge(icon: Icons.room_service, text: '$toServe', color: art.tone(HallSignal.ready)!)
            : precheck && busy
                ? _Badge(icon: Icons.receipt_long, color: AppColors.surfaceElevated)
                : null;

    return Semantics(
      button: onTap != null,
      selected: selected,
      label: [
        table.name,
        editorMode ? seatsLabel(table.seats) : state.label,
        if (who.isNotEmpty) who,
        if (hasCall) 'гость зовёт',
        if (newOrder) 'новый заказ от гостя',
        if (toServe > 0) 'готово к выдаче: $toServe',
      ].join(', '),
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 200),
          opacity: dimmed ? 0.22 : 1,
          child: Stack(clipBehavior: Clip.none, children: [
            CustomPaint(
              size: size,
              painter: HallTablePainter(
                table,
                HallTableLook(
                  busy: busy,
                  picked: selected || isDraggablePreview,
                  call: hasCall,
                  alarm: alarm,
                  left: left,
                  reserved: state == TableState.reserved,
                  guests: guestView ? table.seats : guests,
                ),
              ),
              child: SizedBox.fromSize(size: size),
            ),
            Positioned.fromRect(
              rect: hallLabelRect(table, top),
              child: Center(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: flat
                      ? label
                      : ConstrainedBox(constraints: BoxConstraints(maxWidth: math.max(72, top.width - 14)), child: label),
                ),
              ),
            ),
            if (badge != null) Positioned(left: top.right - 17, top: top.top - 10, child: badge),
            if (checkCount > 1 && busy)
              Positioned(right: size.width - top.left - 17, top: top.top - 10, child: _Badge(text: '$checkCount', color: AppColors.surfaceElevated)),
            // Внизу стола — кто за ним сидит (или кого ждём). Гости ещё сидят,
            // а на стол уже есть бронь — её время видно сразу.
            if (nextGuest || who.isNotEmpty)
              Positioned(
                left: top.center.dx - 90,
                width: 180,
                top: top.bottom - 6,
                child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  if (who.isNotEmpty) Flexible(child: _NameTag(who, max: math.max(104.0, top.width - (nextGuest ? 50 : 0)))),
                  if (who.isNotEmpty && nextGuest) const SizedBox(width: 3),
                  if (nextGuest) _Badge(icon: Icons.event, text: hhmm(reservation!.startTime), color: AppColors.palette.tableReserved),
                ]),
              ),
            if (onRotate != null && tableShapeRotates(table.shape)) _rotateButton(),
          ]),
        ),
      ),
    );
  }

  Widget _rotateButton() => Positioned.fill(
        child: Align(
          alignment: tableFreeCorner(table),
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: Tooltip(
              message: 'Повернуть',
              child: GestureDetector(
                onTap: onRotate,
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: AppColors.surfaceElevated,
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Icon(Icons.rotate_right, size: 20, color: AppColors.textPrimary),
                ),
              ),
            ),
          ),
        ),
      );

  /// Что на плитке меняется со временем: состояние и минуты таймера.
  Object _face(DateTime now) {
    final end = plannedEnd ?? table.busyUntil;
    final rest = end?.difference(now);
    final shown = rest == null
        ? null
        : AppConstants.isUnlimitedRemaining(rest)
            ? startTime == null ? null : now.difference(startTime!).inMinutes
            : hallTimeLabel(rest);
    return (tableStateOf(table, now: now, plannedEnd: plannedEnd, reservation: reservation), shown);
  }

  @override
  Widget build(BuildContext context) {
    if (kSaasMode) {
      if (editorMode || guestView || table.activeSessionIds.isEmpty || (plannedEnd ?? table.busyUntil) == null) return _art(context, DateTime.now());
      return _StateTicker(stateAt: _face, builder: _art);
    }
    // Цвет зависит от текущего времени (синий → оранжевый → красный), а не
    // только от данных из базы — плитка перестраивается по общему тикеру.
    final end = plannedEnd ?? table.busyUntil;
    if (!editorMode && table.activeSessionIds.isNotEmpty && end != null) {
      return TickerBuilder(builder: (context, now) => _build(context, now));
    }
    return _build(context, DateTime.now());
  }

  Widget _build(BuildContext context, DateTime now) {
    final state = editorMode
        ? TableState.free
        : tableStateOf(table, now: now, plannedEnd: plannedEnd, reservation: reservation);
    final color = editorMode ? AppColors.textMuted : TableStateColors.of(state);
    final circle = table.shape == 'circle';
    final busy = state.isBusy;
    final loud = state == TableState.overdue || hasCall;

    // SaaS: длинное название («Барная стойка 3», «VIP-комната») — в две
    // строки чуть мельче, а не обрезанное многоточием.
    final longName = kSaasMode && table.name.trim().length > 9;
    final lines = <Widget>[
      Text(table.name,
          maxLines: kSaasMode ? 2 : 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w700,
              fontSize: longName ? 14 : 16,
              height: kSaasMode ? 1.12 : null)),
    ];
    if (busy && guestTag != null && guestTag!.isNotEmpty) {
      lines.add(Text(guestTag!,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: AppColors.textPrimary, fontSize: 11.5, fontStyle: FontStyle.italic)));
    } else {
      lines.add(Text(seatsLabel(table.seats), style: TextStyle(color: AppColors.textMuted, fontSize: 11.5)));
    }
    if (!editorMode) {
      lines.add(const SizedBox(height: 4));
      if (busy && (plannedEnd ?? table.busyUntil) != null) {
        final timer = TimerDisplay(plannedEnd: (plannedEnd ?? table.busyUntil)!, startTime: startTime, fontSize: 13);
        lines.add(kSaasMode ? _TimerSlot(fontSize: 13, child: timer) : timer);
      } else {
        // Крупный шрифт телефона: «Бронь 21:00» и сумма уменьшаются, а не
        // вылезают за край плитки и не рвутся на две строки.
        lines.add(FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Container(width: 7, height: 7, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
            const SizedBox(width: 5),
            Text(
              state == TableState.reserved ? 'Бронь ${hhmm(reservation!.startTime)}' : state.label,
              style: TextStyle(color: color, fontSize: 11.5, fontWeight: FontWeight.w600),
            ),
          ]),
        ));
      }
      if (busy && billTotal != null && billTotal! > 0) {
        lines.add(FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(formatKopecks((billTotal! * 100).round()),
              maxLines: 1, style: TextStyle(color: AppColors.textPrimary, fontSize: 12, fontWeight: FontWeight.w700)),
        ));
      }
    }

    final tile = TableShapeBox(
      table: table,
      size: hallTileSize(table),
      // В редакторе столы — просто форма и имя: состояние там ни при чём.
      fill: editorMode ? AppColors.surface : TableStateColors.fill(state),
      borderColor: isDraggablePreview
          ? (AppColors.isLight ? AppColors.accent : Colors.white)
          : editorMode
              ? color.withValues(alpha: AppColors.isLight ? 0.75 : 0.6)
              // Гость зовёт — рамка красная, какой бы стол ни был (светлая
              // тема; в тёмной зовущий стол выделяет свечение).
              : hasCall && AppColors.isLight
                  ? TableStateColors.edge(TableState.overdue)
                  : TableStateColors.edge(state, strong: loud),
      borderWidth: loud ? 2.5 : 1.6,
      shadows: [
        BoxShadow(
          color: loud
              ? (hasCall && AppColors.isLight ? AppColors.danger : color).withValues(alpha: AppColors.isLight ? 0.28 : 0.45)
              : AppColors.isLight
                  ? const Color(0x1A282420)
                  : Colors.black.withValues(alpha: 0.35),
          blurRadius: loud ? 14 : (AppColors.isLight ? 8 : 6),
          offset: const Offset(0, 2),
        ),
      ],
      // Ширина подписей — по тексту (не больше плитки): у треугольного
      // стола так они уменьшаются меньше и остаются читаемыми.
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: size - (circle ? 28 : 16)),
          child: Column(mainAxisSize: MainAxisSize.min, children: lines),
        ),
      ),
    );

    return Semantics(
      button: onTap != null,
      label: '${table.name}, ${editorMode ? seatsLabel(table.seats) : state.label}${hasCall ? ', гость зовёт' : ''}',
      excludeSemantics: false,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 200),
          opacity: dimmed ? 0.25 : 1,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              tile,
              if (hasCall)
                Positioned(right: -6, top: -6, child: _Badge(icon: Icons.notifications_active, color: AppColors.danger)),
              if (checkCount > 1 && busy)
                Positioned(
                  left: -6,
                  top: -6,
                  // Светлая тема: цифра белая — и кружок тёмный, цвета стола.
                  child: _Badge(text: '$checkCount', color: AppColors.isLight ? color : AppColors.surfaceElevated),
                ),
              if (onRotate != null && tableShapeRotates(table.shape)) _rotateButton(),
            ],
          ),
        ),
      ),
    );
  }
}

/// Подпись стола — кто за ним сидит.
class _NameTag extends StatelessWidget {
  final String name;
  final double max;
  const _NameTag(this.name, {required this.max});

  @override
  Widget build(BuildContext context) => Container(
        constraints: BoxConstraints(minHeight: 24, maxWidth: max),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        decoration: BoxDecoration(
          color: AppColors.surfaceElevated,
          borderRadius: BorderRadius.circular(13),
          border: Border.all(color: AppColors.palette.hallFloor, width: 2),
        ),
        child: Text(name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textScaler: TextScaler.noScaling,
            style: TextStyle(color: AppColors.textPrimary, fontSize: 13.5, fontWeight: FontWeight.w700, height: 1.15, letterSpacing: -0.1)),
      );
}

class _Badge extends StatelessWidget {
  final IconData? icon;
  final String? text;
  final Color color;
  const _Badge({this.icon, this.text, required this.color});

  @override
  Widget build(BuildContext context) {
    final on = color == AppColors.surfaceElevated ? AppColors.textPrimary : AppColors.on(color);
    return Container(
      constraints: const BoxConstraints(minWidth: 27, minHeight: 27),
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.palette.hallFloor, width: 2.5),
      ),
      // Крупный шрифт — подпись ужимается, а не режется.
      child: FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (icon != null) Icon(icon, size: 14, color: on),
        if (icon != null && text != null) const SizedBox(width: 3),
        if (text != null) Text(text!, style: TextStyle(color: on, fontSize: 12, fontWeight: FontWeight.w700, height: 1.2)),
      ])),
    );
  }
}

/// Карточка стола для режима «Список» — удобнее схемы на телефоне: крупные
/// кнопки, всё видно без масштабирования, сортировка по номеру.
class TableCard extends StatelessWidget {
  final TableModel table;
  final DateTime? plannedEnd;
  final DateTime? startTime;
  final String? guestTag;
  final double? billTotal;
  final ReservationModel? reservation;
  final bool hasCall;
  final int checkCount;
  final VoidCallback? onTap;

  const TableCard({
    super.key,
    required this.table,
    this.plannedEnd,
    this.startTime,
    this.guestTag,
    this.billTotal,
    this.reservation,
    this.hasCall = false,
    this.checkCount = 1,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final end = plannedEnd ?? table.busyUntil;
    if (table.activeSessionIds.isNotEmpty && end != null) {
      return TickerBuilder(builder: (context, now) => _build(now));
    }
    return _build(DateTime.now());
  }

  Widget _build(DateTime now) {
    if (kSaasMode) return _buildSaas(now);
    final state = tableStateOf(table, now: now, plannedEnd: plannedEnd, reservation: reservation);
    final color = TableStateColors.of(state);
    final busy = state.isBusy;
    final loud = state == TableState.overdue || hasCall;
    final end = plannedEnd ?? table.busyUntil;

    Widget statusLine;
    if (busy) {
      statusLine = Row(children: [
        Expanded(
          child: Text(
            guestTag != null && guestTag!.isNotEmpty ? guestTag! : state.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: guestTag?.isNotEmpty == true ? AppColors.textPrimary : color, fontSize: 13),
          ),
        ),
        if (end != null) TimerDisplay(plannedEnd: end, startTime: startTime, fontSize: 13),
      ]);
    } else if (state == TableState.reserved) {
      final r = reservation!;
      statusLine = Text(
        'Бронь ${hhmm(r.startTime)} · ${r.guestName.isEmpty ? 'гость' : r.guestName}, ${r.guestsCount} чел.',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600),
      );
    } else {
      statusLine = Text('Свободен', style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600));
    }

    return Semantics(
      button: true,
      label: '${table.name}, ${state.label}${hasCall ? ', гость зовёт' : ''}',
      child: Material(
        color: busy ? Color.alphaBlend(color.withValues(alpha: 0.12), AppColors.surface) : AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: onTap,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: color.withValues(alpha: loud ? 1 : 0.55), width: loud ? 2 : 1.2),
            ),
            padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(children: [
                  Container(width: 9, height: 9, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(table.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
                  ),
                  if (hasCall) Icon(Icons.notifications_active, color: AppColors.danger, size: 20),
                  if (checkCount > 1 && busy)
                    Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Text('$checkCount ${pluralRu(checkCount, 'чек', 'чека', 'чеков')}',
                          style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
                    ),
                ]),
                const SizedBox(height: 4),
                Row(children: [
                  Icon(Icons.chair_outlined, size: 15, color: AppColors.textMuted),
                  const SizedBox(width: 4),
                  Text('${table.seats}', style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
                  const Spacer(),
                  if (busy && billTotal != null && billTotal! > 0)
                    Text(formatKopecks((billTotal! * 100).round()),
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                ]),
                const SizedBox(height: 8),
                statusLine,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// SaaS: карточка стола в «Списке». Спокойная для свободных столов (раньше
/// каждый свободный стол был обведён ярко-зелёным и «кричал» громче
/// занятого), заметная для занятых и брони: крупно — сумма и время, ниже —
/// кто сидит или кто придёт, внизу — полоска «сколько времени стола
/// прошло». Вызов гостя — красная рамка и колокольчик.
extension _TableCardSaas on TableCard {
  /// Главная строка карточки: слева крупно (сумма или время брони), справа
  /// мельче (таймер). При крупном шрифте телефона текст уменьшается, а не
  /// обрезается многоточием — сумму всегда видно целиком.
  Widget _pair(Widget left, Widget? right, {int leftFlex = 3, int rightFlex = 2}) => Row(children: [
        Flexible(
          flex: leftFlex,
          child: Align(
            alignment: Alignment.centerLeft,
            child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: left),
          ),
        ),
        if (right != null) ...[
          const SizedBox(width: 8),
          Flexible(
            flex: rightFlex,
            child: Align(
              alignment: Alignment.centerRight,
              child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerRight, child: right),
            ),
          ),
        ],
      ]);

  Widget _buildSaas(DateTime now) {
    final state = tableStateOf(table, now: now, plannedEnd: plannedEnd, reservation: reservation);
    final color = TableStateColors.of(state);
    final busy = state.isBusy;
    final loud = state == TableState.overdue || hasCall;
    final end = plannedEnd ?? table.busyUntil;
    final timed = busy && end != null && !AppConstants.isUnlimitedRemaining(end.difference(now));
    final num = TextStyle(fontFeatures: const [FontFeature.tabularFigures()], color: AppColors.textPrimary);

    // Доля времени стола, которая уже прошла (только у стола со временем).
    double? progress;
    if (timed && startTime != null) {
      final total = end.difference(startTime!).inSeconds;
      if (total > 0) progress = (now.difference(startTime!).inSeconds / total).clamp(0.0, 1.0);
    }

    Widget seats = Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(Icons.people_alt_outlined, size: 15, color: AppColors.textMuted),
      const SizedBox(width: 4),
      Text('${table.seats}', style: num.copyWith(color: AppColors.textMuted, fontSize: 13, fontWeight: FontWeight.w600)),
      // Кабинка: время платное — видно сразу, чем она отличается от стола.
      if (HourlySettings.enabled && table.isCabin) ...[
        const SizedBox(width: 8),
        Icon(Icons.schedule, size: 15, color: AppColors.brass),
        const SizedBox(width: 3),
        Text('${formatKopecks((table.hourlyPrice * 100).round())}/ч',
            maxLines: 1,
            style: num.copyWith(color: AppColors.brass, fontSize: 13, fontWeight: FontWeight.w700)),
      ],
    ]);

    Widget main;
    Widget? caption;
    if (busy) {
      final bill = billTotal != null && billTotal! > 0 ? formatKopecks((billTotal! * 100).round()) : null;
      main = _pair(
        Text(bill ?? 'Счёт пуст',
            maxLines: 1,
            style: bill != null
                ? num.copyWith(fontSize: 20, fontWeight: FontWeight.w800, letterSpacing: -0.3)
                : TextStyle(color: AppColors.textMuted, fontSize: 14)),
        end == null
            ? null
            : DefaultTextStyle.merge(
                style: TextStyle(color: color),
                child: TimerDisplay(plannedEnd: end, startTime: startTime, fontSize: 14),
              ),
      );
      final who = guestTag != null && guestTag!.isNotEmpty ? guestTag! : null;
      final parts = [
        if (who != null) who,
        if (checkCount > 1) '$checkCount ${pluralRu(checkCount, 'чек', 'чека', 'чеков')}',
        if (state != TableState.occupied) state.label,
        if (who == null && checkCount <= 1 && state == TableState.occupied) timed ? 'осталось времени' : 'Гости за столом',
      ];
      caption = Text(parts.join(' · '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
              color: state == TableState.occupied ? AppColors.textMuted : color,
              fontSize: 12.5,
              fontWeight: state == TableState.occupied ? FontWeight.w500 : FontWeight.w700));
    } else if (state == TableState.reserved) {
      final r = reservation!;
      final mins = r.startTime.difference(now).inMinutes;
      final late = mins <= 0;
      main = _pair(
        Text(hhmm(r.startTime),
            maxLines: 1,
            style: num.copyWith(color: color, fontSize: 20, fontWeight: FontWeight.w800, letterSpacing: -0.3)),
        Text(late ? 'опаздывает' : 'через ${mins >= 60 ? '${mins ~/ 60} ч ${mins % 60} м' : '$mins мин'}',
            maxLines: 1,
            style: num.copyWith(
                color: late ? AppColors.danger : AppColors.textMuted, fontSize: 12.5, fontWeight: FontWeight.w600)),
        leftFlex: 1,
        rightFlex: 1,
      );
      caption = Text('Бронь · ${r.guestName.isEmpty ? 'гость' : r.guestName} · ${r.guestsCount} чел.',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: AppColors.textMuted, fontSize: 12.5));
    } else {
      main = AppColors.isLight
          // Светлая тема: «Свободен» — мятной плашкой, как стол на схеме.
          ? Align(
              alignment: Alignment.centerLeft,
              child: Container(
                padding: const EdgeInsets.fromLTRB(9, 3, 11, 3),
                decoration: BoxDecoration(color: TableStateColors.fill(state), borderRadius: BorderRadius.circular(999)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
                  const SizedBox(width: 7),
                  Text('Свободен', style: TextStyle(color: color, fontSize: 14, fontWeight: FontWeight.w700)),
                ]),
              ),
            )
          : Row(children: [
              Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
              const SizedBox(width: 8),
              Text('Свободен',
                  style: TextStyle(color: AppColors.textPrimary.withValues(alpha: 0.85), fontSize: 15, fontWeight: FontWeight.w600)),
            ]);
      caption = table.zone.isEmpty
          ? null
          : Text(table.zone, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppColors.textMuted, fontSize: 12.5));
    }

    final borderColor = hasCall
        ? AppColors.danger
        : busy || state == TableState.reserved
            ? (AppColors.isLight
                ? TableStateColors.edge(state).withValues(alpha: loud ? 1 : 0.7)
                : color.withValues(alpha: loud ? 1 : 0.5))
            : AppColors.border;
    // Занятые и бронь — своим тоном (в светлой теме чуть светлее, чем на
    // схеме: на карточке больше текста), свободные — спокойные.
    final fill = AppColors.isLight
        ? (busy || state == TableState.reserved
            ? Color.lerp(AppColors.surface, TableStateColors.fill(state), 0.62)!
            : AppColors.surface)
        : busy
            ? Color.alphaBlend(color.withValues(alpha: 0.10), AppColors.surface)
            : AppColors.surface;

    return Semantics(
      button: true,
      label: '${table.name}, ${state.label}${hasCall ? ', гость зовёт' : ''}',
      child: Material(
        color: fill,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: borderColor, width: loud ? 2 : 1),
            ),
            child: Stack(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(children: [
                      Expanded(
                        child: Text(table.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            // «Барная стойка» — чуть мельче, зато целиком.
                            style: TextStyle(
                                fontSize: table.name.trim().length > 11 ? 15 : 17,
                                fontWeight: FontWeight.w700,
                                color: AppColors.textPrimary,
                                letterSpacing: -0.2)),
                      ),
                      const SizedBox(width: 8),
                      if (hasCall)
                        Container(
                          margin: const EdgeInsets.only(right: 8),
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(color: AppColors.danger, shape: BoxShape.circle),
                          child: const Icon(Icons.notifications_active, size: 14, color: Colors.white),
                        ),
                      // У кабинки рядом с местами — цена часа: при крупном
                      // шрифте ужимается, а не вылезает за карточку.
                      if (HourlySettings.enabled && table.isCabin)
                        Flexible(
                          child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerRight, child: seats),
                        )
                      else
                        seats,
                    ]),
                    main,
                    caption ?? const SizedBox(height: 16),
                  ],
                ),
              ),
              if (progress != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 3,
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: progress,
                    child: ColoredBox(color: color.withValues(alpha: 0.9)),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Перестраивает плитку только когда меняется состояние стола: общий
/// секундомер тикает, но если состояние то же — плитка не трогается.
class _StateTicker extends StatefulWidget {
  const _StateTicker({required this.stateAt, required this.builder});

  final Object Function(DateTime now) stateAt;
  final Widget Function(BuildContext context, DateTime now) builder;

  @override
  State<_StateTicker> createState() => _StateTickerState();
}

class _StateTickerState extends State<_StateTicker> {
  // Секундомер мог стоять (не было занятых столов) — берём текущее время.
  late DateTime _now = DateTime.now();
  late Object _state = widget.stateAt(_now);

  @override
  void initState() {
    super.initState();
    ClockTicker.instance.addListener(_tick);
  }

  @override
  void didUpdateWidget(_StateTicker old) {
    super.didUpdateWidget(old);
    // Новые данные стола (продлили, закрыли чек) — состояние пересчитать.
    _now = DateTime.now();
    _state = widget.stateAt(_now);
  }

  void _tick() {
    final now = ClockTicker.instance.value;
    final next = widget.stateAt(now);
    if (next == _state) return;
    setState(() {
      _now = now;
      _state = next;
    });
  }

  @override
  void dispose() {
    ClockTicker.instance.removeListener(_tick);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _now);
}

/// Место под таймер фиксированного размера в своём слое: секунды меняют
/// только эту строку — плитка с тенью и рамкой не перерисовывается и не
/// пересчитывает раскладку.
class _TimerSlot extends StatelessWidget {
  const _TimerSlot({required this.fontSize, required this.child});

  final double fontSize;
  final Widget child;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: fontSize * 5.6,
        height: fontSize * 1.4,
        child: RepaintBoundary(
          child: FittedBox(fit: BoxFit.scaleDown, child: child),
        ),
      );
}
