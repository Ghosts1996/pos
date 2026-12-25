import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../build_info.dart';
import '../client/i18n/guest_lang.dart';
import '../models/hall_label.dart';
import '../models/hall_wall.dart';
import '../models/table_model.dart';
import '../services/hall_lock.dart';
import '../theme/app_colors.dart';
import '../utils/hall_layout.dart';
import '../utils/hall_room.dart';
import 'hall_floor.dart';
import 'hall_table_art.dart';
import 'hall_walls_painter.dart';

/// Схема зала на логическом холсте [kHallCanvas] (см. hall_layout.dart),
/// вписанная в доступное место.
///
/// На планшете и компьютере схема просто вписывается в экран. На телефоне
/// вписанная целиком она мелкая, поэтому там её можно двигать и
/// приближать пальцами (начальный масштаб — чтобы плитки было удобно
/// нажимать).
class HallPlanView extends StatefulWidget {
  final List<TableModel> tables;

  /// Плитка стола (размер — [kHallTile] на холсте).
  final Widget Function(TableModel table) tileBuilder;

  /// Ключ самого холста (без масштаба) — редактору, чтобы переводить
  /// координаты пальца в координаты холста.
  final GlobalKey? canvasKey;

  /// Необязательный слой поверх холста (например, цели перетаскивания).
  final Widget? overlay;

  /// Цвета «пола» — у приложения гостя своя палитра.
  final Color floorColor;
  final Color lineColor;

  /// Стены зоны (см. HallWall) — рисуются под столами.
  final List<HallWall> walls;

  /// Подписи зоны («Вход», «Кухня», заметки) — см. HallLabel.
  final List<HallLabel> labels;

  /// Цвет контура стен.
  final Color wallColor;

  /// Выбранная в редакторе стена или подпись — цветом [AppColors.accent].
  final String? highlightedWallId;

  /// Схему двигают одним пальцем. В редакторе при рисовании стен палец
  /// рисует, а схему двигают и приближают двумя.
  final bool panEnabled;

  /// Показывать область, где стоят столы (см. hallContentRect), а не весь
  /// холст: столы крупнее, без пустых полей. Схему по-прежнему можно
  /// двигать и приближать. Редактору нужен весь холст — там выключено.
  final bool fitToTables;

  /// Плашка «Схему можно двигать и приближать» поверх схемы.
  final bool showHint;

  /// Масштаб и сдвиг схемы — редактору, чтобы прокручивать её, пока стол
  /// тащат к краю экрана. Без него у схемы свой.
  final TransformationController? transformationController;

  /// Сменился — схема заново показывает, где стоят столы (например, при
  /// переключении зоны), а не остаётся там, куда её сдвинули.
  final Object? frameKey;

  /// Телефон: сразу видны все столы по ширине (если плитки при этом не
  /// мельче схемы целиком), а не удобный для пальца масштаб с обрезанным
  /// краем. Редактору важнее видеть, куда ставить.
  final bool fitWidth;

  /// Кнопки «＋ / − / все столы» поверх схемы. Сенсорный экран моноблока
  /// с Windows часто отдаёт касания как мышь — щипок не работает, а
  /// кнопками масштаб меняется на любом экране (видео 19.12.2026).
  final bool zoomButtons;

  /// Кнопки масштаба — вверху справа (в редакторе внизу свои кнопки).
  final bool zoomOnTop;

  /// Кнопка-замок «Закрепить схему» (см. [HallLock]) — имя закреплённого
  /// вида этой зоны; null — без замка (редактор, выбор стола, гость).
  final String? lockId;

  HallPlanView({
    super.key,
    required this.tables,
    required this.tileBuilder,
    this.canvasKey,
    this.overlay,
    Color? floorColor,
    Color? lineColor,
    this.walls = const [],
    this.labels = const [],
    Color? wallColor,
    this.highlightedWallId,
    this.panEnabled = true,
    this.fitToTables = false,
    this.showHint = true,
    this.transformationController,
    this.frameKey,
    this.fitWidth = false,
    this.zoomButtons = true,
    this.zoomOnTop = false,
    this.lockId,
  })  : wallColor = wallColor ?? HallPlanView.kHallWallColor,
        floorColor = floorColor ?? HallArt.brand?.floor ?? AppColors.palette.hallFloor,
        lineColor = lineColor ?? AppColors.border;

  /// Самый мелкий масштаб схемы «по столам»: плитка ~52 px — название и
  /// таймер ещё читаются, нажать пальцем удобно. Столы, которым и так не
  /// хватило места, видно прокруткой схемы.
  static const double minFitScale = 0.5;

  /// От этой ширины (планшет, моноблок) схема показывает весь зал целиком.
  static const double wholeFromWidth = 600;

  /// Крупнее не растягиваем: два стола на большом мониторе — не плакат.
  static const double maxWholeScale = 2.0;

  /// Масштаб, в котором область столов [content] помещается в [viewport]
  /// (с полями [pad]): не мельче [minFitScale] и не крупнее 1.25.
  static double fitScale(Rect content, Size viewport, {double pad = 12}) {
    final w = math.max(1.0, viewport.width - pad * 2);
    final h = math.max(1.0, viewport.height - pad * 2);
    final fit = math.min(w / content.width, h / content.height);
    return fit.clamp(minFitScale, 1.25).toDouble();
  }

  /// Масштаб, при котором схему удобно нажимать пальцем: плитка ≥ ~64 px.
  static const double comfortableScale = 0.62;

  /// Цвет стен на кассе: тёплый светлый камень на тёмном полу, тёплый
  /// графит — на светлом.
  static Color get kHallWallColor => HallArt.brand?.wall ??
      (kSaasMode
      ? (AppColors.isLight ? const Color(0xFFFFFDF9) : const Color(0xFF5F4C3B))
      : (AppColors.isLight ? const Color(0xFF7C7266) : const Color(0xFFD8CFC2)));

  @override
  State<HallPlanView> createState() => _HallPlanViewState();
}

class _HallPlanViewState extends State<HallPlanView> {
  final _own = TransformationController();
  TransformationController get _transform => widget.transformationController ?? _own;
  String? _appliedFor;
  String? _fittedFor;

  /// Что мы сами поставили схеме при подгонке и при каком поле — чтобы
  /// отличить «сотрудник подвинул схему» и при смене размера экрана не
  /// возвращать её в начало (SaaS).
  Matrix4? _placed;
  Size? _placedViewport;

  /// Поле под схемой при последней подгонке (ширина, высота, сдвиг холста):
  /// пока расстановка та же, при смене размера экрана поле не меняется —
  /// иначе столы внутри него переезжали бы.
  Rect? _field;

  /// Поле «заморожено» после смены размера экрана — до новой подгонки
  /// (другая расстановка столов или сотрудник ещё не трогал схему).
  bool _keptField = false;

  bool get _locked => widget.lockId != null && HallLock.locked;

  /// Пальцев на экране. Windows превращает щипок по сенсорному экрану ещё
  /// и в «колесо с Ctrl» — схема масштабировалась дважды и скакала между
  /// масштабами. Пока пальцы на экране, колесо схему не масштабирует.
  int _touches = 0;

  void _touch(PointerEvent e, int d) {
    if (e.kind != PointerDeviceKind.touch) return;
    final next = math.max(0, _touches + d);
    if ((next > 0) != (_touches > 0)) {
      setState(() => _touches = next);
    } else {
      _touches = next;
    }
  }

  Widget _touchAware(Widget viewer) => Listener(
        onPointerDown: (e) => _touch(e, 1),
        onPointerUp: (e) => _touch(e, -1),
        onPointerCancel: (e) => _touch(e, -1),
        child: viewer,
      );

  // Колёсико мыши: в SaaS шаг вдвое крупнее (на моноблоке колесо почти не
  // приближало); при касании пальцами колесо не масштабирует.
  double get _wheelScale =>
      _touches > 0 ? double.infinity : (kSaasMode ? kDefaultMouseScrollToScaleFactor / 2 : kDefaultMouseScrollToScaleFactor);

  @override
  void dispose() {
    _roomsLater?.cancel();
    _own.dispose();
    super.dispose();
  }

  // Редактор: стол тащат — пол ждёт, пока палец остановится, а не
  // пересчитывается на каждый шаг.
  List<List<Offset>> _rooms = const [];
  List<Rect> _roomsFor = const [];
  List<HallWall> _roomsWalls = const [];
  Timer? _roomsLater;
  bool _roomsDue = false;

  List<List<Offset>> _roomsOf(List<Rect> spots) {
    if (listEquals(spots, _roomsFor) && listEquals(widget.walls, _roomsWalls)) return _rooms;
    if (!_roomsDue && !widget.fitToTables && _roomsFor.length == spots.length && widget.walls.length == _roomsWalls.length) {
      _roomsLater?.cancel();
      _roomsLater = Timer(const Duration(milliseconds: 250), () {
        if (mounted) setState(() => _roomsDue = true);
      });
      return _rooms;
    }
    _roomsDue = false;
    _roomsFor = spots;
    _roomsWalls = widget.walls;
    return _rooms = hallRoomContours(widget.walls, spots);
  }

  Widget _canvas() {
    // Где пол: внутри стен, а столам на веранде — своя площадка. В редакторе
    // площадок нет: стол тащат — пол не должен бегать следом.
    final spots = [
      for (final t in widget.tables)
        if (hallTileOffset(t) case final o) Offset(o.left, o.top) & hallTileSize(t),
    ];
    final rooms = kSaasMode ? _roomsOf(spots) : const <List<Offset>>[];
    final patches = widget.fitToTables && rooms.isNotEmpty ? hallPatches(rooms, spots) : const <Rect>[];
    final sorted = [...widget.tables]..sort(compareTables);
    return SizedBox(
      key: widget.canvasKey,
      width: kHallCanvas.width,
      height: kHallCanvas.height,
      child: CustomPaint(
        painter: _FloorPainter(
          widget.floorColor,
          widget.lineColor,
          framed: widget.fitToTables,
          // Стен нет — пол вокруг столов: они стоят в комнате, а не висят.
          room: kSaasMode && widget.fitToTables && rooms.isEmpty && widget.tables.isNotEmpty
              ? _content().inflate(22)
              : null,
        ),
        // Стены — под столами, на одном слое с полом.
        child: CustomPaint(
          painter: HallWallsPainter(
            walls: widget.walls,
            labels: widget.labels,
            line: widget.wallColor,
            floor: widget.floorColor,
            rooms: rooms,
            patches: patches,
            highlighted: {if (widget.highlightedWallId != null) widget.highlightedWallId!},
            highlightColor: AppColors.accent,
          ),
          // Таймеры на плитках тикают каждую секунду — без границы
          // перерисовки вместе с ними перерисовывались бы и «пол» с сеткой,
          // и стены.
          child: RepaintBoundary(
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                for (final t in sorted)
                  Positioned(
                    key: ValueKey(t.id),
                    left: hallTileOffset(t).left,
                    top: hallTileOffset(t).top,
                    // SaaS: у каждой плитки свой слой — изменение одного
                    // стола не перерисовывает остальные (и их тени).
                    child: kSaasMode ? RepaintBoundary(child: widget.tileBuilder(t)) : widget.tileBuilder(t),
                  ),
                if (widget.overlay != null) Positioned.fill(child: widget.overlay!),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Часть холста со столами, стенами и подписями.
  Rect _content() => hallContentRect(widget.tables, extra: [
        ...hallWallBounds(widget.walls),
        for (final l in widget.labels)
          if (l.isValid) HallWallsPainter.labelRect(l),
      ]);

  /// Схема «по столам»: область столов по центру в удобном масштабе.
  Widget _fitted(BoxConstraints box) {
    const pad = 8.0;
    final viewport = Size(box.maxWidth, box.maxHeight);
    var content = _content();
    // Отдалить можно до всех столов на экране, если в удобном масштабе
    // они не поместились.
    var whole = math.min((viewport.width - pad * 2) / content.width, (viewport.height - pad * 2) / content.height);
    var start = HallPlanView.fitScale(content, viewport, pad: pad);
    // SaaS, планшет и моноблок: сразу виден весь зал, во весь экран — листать
    // не нужно (видео 23.12.2026: верх и низ большого зала были за краем).
    // Справа — место под кнопки масштаба, чтобы не закрывали столы.
    if (kSaasMode && viewport.width >= HallPlanView.wholeFromWidth && viewport.height > 0) {
      final reserve = widget.zoomButtons ? 62.0 : 0.0;
      final byWidth = (viewport.width - pad * 2 - reserve) / content.width;
      start = whole = math.max(0.05, math.min(HallPlanView.maxWholeScale, math.min(byWidth, (viewport.height - pad * 2) / content.height)));
      final slack = (viewport.width - content.width * start) / 2;
      if (slack < reserve) {
        content = Rect.fromLTRB(content.left, content.top, content.right + 2 * (reserve - slack) / start, content.bottom);
      }
    }
    return _zoomable(
      viewport: viewport,
      area: content,
      focus: content,
      minScale: math.min(start, whole),
      start: start,
      pad: pad,
      // Начальное положение ставим, только когда поменялся экран или
      // расстановка столов, — иначе каждое обновление стола сбрасывало бы
      // то, как сотрудник подвинул и приблизил схему.
      fitKey: '${viewport.width.round()}x${viewport.height.round()}|${content.left.round()},${content.top.round()},'
          '${content.width.round()},${content.height.round()}|${widget.frameKey}',
    );
  }

  /// Схема, которую двигают и приближают пальцами, без «прыжков».
  ///
  /// InteractiveViewer не даёт уйти за край своего содержимого, а если
  /// содержимое меньше экрана — прижимает его к левому верхнему углу: при
  /// отдалении схема скакала в угол и обратно. Поэтому под схемой лежит
  /// поле ровно в экран при самом мелком масштабе [minScale], а [area]
  /// (столы или весь холст) — по его центру: отдалили до конца — схема
  /// по центру экрана, приблизили — двигается в пределах поля.
  Widget _zoomable({
    required Size viewport,
    required Rect area,
    required Rect focus,
    required double minScale,
    required double start,
    required double pad,
    required String fitKey,
  }) {
    if (!(viewport.width > 0 && viewport.height > 0) || !viewport.isFinite) return const SizedBox.shrink();
    final low = math.max(0.05, math.min(minScale, start));
    var w = math.max(viewport.width / low, area.width);
    var h = math.max(viewport.height / low, area.height);
    var ox = (w - area.width) / 2 - area.left;
    var oy = (h - area.height) / 2 - area.top;
    if (_keptField &&
        _fittedFor != null &&
        _fittedFor!.contains('|') &&
        fitKey.contains('|') &&
        _fittedFor!.substring(_fittedFor!.indexOf('|')) != fitKey.substring(fitKey.indexOf('|'))) {
      _keptField = false;
    }
    // SaaS: сотрудник уже подвинул схему, а поменялась только область
    // столов (обновился стол, пришли стены) — не подгоняем заново: поле
    // пересчитываем, а холст оставляем на месте экрана (видео 05.12:
    // тянут к «Столу 6» — схема отпрыгивала в начало).
    if (kSaasMode && !_locked && _sameSceneMoved(fitKey, viewport)) {
      final s0 = _transform.value.storage[0];
      final t0 = _transform.value.getTranslation();
      final f0 = _field!;
      _transform.value = _transform.value.clone()
        ..setTranslationRaw(t0.x + (f0.left - ox) * s0, t0.y + (f0.top - oy) * s0, t0.z);
      _field = Rect.fromLTWH(ox, oy, w, h);
      _fittedFor = fitKey;
      _keptField = false;
      _clampInto(viewport, w, h);
    }
    final keepView = kSaasMode && !_locked && (_keptField || _keepOnResize(fitKey, viewport)) && _field != null;
    if (keepView) {
      _keptField = true;
      _fittedFor = fitKey;
      if (_placedViewport != null) _recenter(_placedViewport!, viewport);
      ox = _field!.left;
      oy = _field!.top;
      w = _field!.width;
      h = _field!.height;
      _clampInto(viewport, w, h);
    }
    if (_fittedFor != fitKey && !keepView) {
      _fittedFor = fitKey;
      // Поле крупнее экрана — показываем [focus]: целиком по центру, а не
      // помещается — от его левого верхнего угла.
      double place(double field, double view, double focusStart, double focusSize) {
        final size = field * start;
        if (size <= view + 0.5) return (view - size) / 2;
        final f = focusSize * start;
        final want = f <= view - pad * 2 ? (view - f) / 2 - focusStart * start : pad - focusStart * start;
        return want.clamp(view - size, 0.0).toDouble();
      }

      _transform.value = Matrix4.identity()
        ..translateByDouble(place(w, viewport.width, focus.left + ox, focus.width),
            place(h, viewport.height, focus.top + oy, focus.height), 0, 1)
        ..scaleByDouble(start, start, 1, 1);
      _placed = _transform.value.clone();
    }
    if (!keepView) _field = Rect.fromLTWH(ox, oy, w, h);
    _placedViewport = viewport;
    // SaaS: приблизить можно сильно — до 4× от начального вида (не меньше 6×
    // от натурального): на моноблоке 2,5× почти не увеличивали столы.
    final high = kSaasMode ? math.max(6.0, start * 4) : math.max(2.5, start * 2);
    final fw = w, fh = h;
    if (_locked) _applyLocked(viewport, Rect.fromLTWH(ox, oy, w, h), low, high);
    return _withZoomButtons(
        viewport: viewport,
        minScale: low,
        maxScale: high,
        clamp: () => _clampInto(viewport, fw, fh),
        fieldOrigin: Offset(ox, oy),
        viewer: _touchAware(InteractiveViewer(
          transformationController: _transform,
          constrained: false,
          minScale: low,
          maxScale: high,
          scaleFactor: _wheelScale,
          panEnabled: widget.panEnabled && !_locked,
          scaleEnabled: !_locked,
          boundaryMargin: EdgeInsets.zero,
          child: SizedBox(
            width: w,
            height: h,
            child: Stack(clipBehavior: Clip.hardEdge, children: [
              Positioned(left: ox, top: oy, child: _canvas()),
            ]),
          ),
        )));
  }

  /// Закреплённая схема: сохранённый вид зоны, а если его нет (закрепили в
  /// другой зоне) — весь зал. Точка хранится в координатах холста, поэтому
  /// новый стол или другой размер окна вид не сдвигают.
  void _applyLocked(Size viewport, Rect field, double low, double high) {
    final v = HallLock.views[widget.lockId];
    final double s, x, y;
    if (v == null) {
      s = low;
      x = (viewport.width - field.width * s) / 2;
      y = (viewport.height - field.height * s) / 2;
    } else {
      s = (v.scale * math.min(viewport.width / v.width, viewport.height / v.height)).clamp(0.05, high).toDouble();
      x = viewport.width / 2 - (v.cx + field.left) * s;
      y = viewport.height / 2 - (v.cy + field.top) * s;
    }
    final m = _transform.value, t = m.getTranslation();
    if ((m.storage[0] - s).abs() < 1e-6 && (t.x - x).abs() < 0.01 && (t.y - y).abs() < 0.01) return;
    _transform.value = Matrix4.identity()
      ..translateByDouble(x, y, 0, 1)
      ..scaleByDouble(s, s, 1, 1);
  }

  void _toggleLock(Size viewport, Offset origin, double minScale, VoidCallback clamp) {
    if (_locked) {
      HallLock.unlock().ignore();
      // Окно за это время могло стать другим — вернуть вид в рамки поля.
      if (_transform.value.storage[0] < minScale - 1e-6) _transform.value = _placed!.clone();
      clamp();
    } else {
      final m = _transform.value, t = m.getTranslation(), s = m.storage[0];
      if (!(s > 0)) return;
      HallLock.lock(
          widget.lockId!,
          HallLockedView((viewport.width / 2 - t.x) / s - origin.dx, (viewport.height / 2 - t.y) / s - origin.dy, s,
              viewport.width, viewport.height)).ignore();
    }
    setState(() {});
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        duration: const Duration(seconds: 3),
        content: Text(GuestLang.instance.tr(_locked
            ? (HallArt.brand != null ? 'Схема закреплена: не двигается, столы нажимаются как обычно' : 'Схема закреплена: не двигается, столы открываются как обычно')
            : 'Схема откреплена: её снова можно двигать и приближать')),
      ));
  }

  /// Приблизить/отдалить в [factor] раз вокруг середины экрана.
  void _zoomBy(double factor, Size viewport, double minScale, double maxScale, VoidCallback clamp) {
    final m = _transform.value;
    final s = m.storage[0];
    if (!(s > 0)) return;
    final next = (s * factor).clamp(minScale, maxScale).toDouble();
    if ((next - s).abs() < 1e-6) return;
    final t = m.getTranslation();
    final cx = viewport.width / 2, cy = viewport.height / 2;
    final px = (cx - t.x) / s, py = (cy - t.y) / s;
    _transform.value = Matrix4.identity()
      ..translateByDouble(cx - px * next, cy - py * next, 0, 1)
      ..scaleByDouble(next, next, 1, 1);
    clamp();
  }

  Widget _withZoomButtons({
    required Widget viewer,
    required Size viewport,
    required double minScale,
    required double maxScale,
    required VoidCallback clamp,
    Offset? fieldOrigin,
  }) {
    if (!widget.zoomButtons) return viewer;
    final skin = HallArt.brand;
    Widget btn(String key, IconData icon, String tip, VoidCallback onTap, {bool on = false}) => Tooltip(
          message: GuestLang.instance.tr(tip),
          child: Material(
            // Закреплённая схема — кнопка цвета основного действия: в
            // светлой теме графит (медно-красная читалась как тревога).
            color: on
                ? skin?.text ?? AppColors.palette.chipSelected
                : skin != null
                ? HallArt.isLight
                    ? skin.wood
                    : skin.button
                : AppColors.isLight
                    ? AppColors.surface
                    : AppColors.secondary.withValues(alpha: 0.94),
            elevation: HallArt.isLight ? 2 : 0,
            shadowColor: const Color(0x66282420),
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: ValueKey(key),
              onTap: onTap,
              child: SizedBox(width: 44, height: 44, child: Icon(icon, size: 22, color: skin != null ? (on ? skin.ground : skin.text) : on ? AppColors.palette.onChipSelected : AppColors.textPrimary)),
            ),
          ),
        );
    return Stack(children: [
      Positioned.fill(child: viewer),
      // Замок — вверху: всегда на одном месте, подсказка снизу его не закрывает.
      if (widget.lockId != null && fieldOrigin != null)
        Positioned(
          right: 10,
          top: 10,
          child: btn('hall-lock', _locked ? Icons.lock_outline : Icons.lock_open_outlined,
              _locked ? 'Открепить схему' : 'Закрепить схему', () => _toggleLock(viewport, fieldOrigin, minScale, clamp),
              on: _locked),
        ),
      Positioned(
        right: 10,
        top: widget.zoomOnTop ? 10 : null,
        bottom: widget.zoomOnTop ? null : 10,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          // Закреплена — масштаб не меняется, на экране остаётся только замок.
          if (!_locked) ...[
            btn('hall-zoom-in', Icons.add, 'Приблизить', () => _zoomBy(kSaasMode ? 1.5 : 1.25, viewport, minScale, maxScale, clamp)),
          const SizedBox(height: 8),
          btn('hall-zoom-out', Icons.remove, 'Отдалить', () => _zoomBy(kSaasMode ? 1 / 1.5 : 0.8, viewport, minScale, maxScale, clamp)),
            const SizedBox(height: 8),
          ],
          if (!_locked && _placed != null) ...[
            btn('hall-zoom-fit', Icons.fit_screen_outlined, kSaasMode ? 'Весь зал' : 'Как было', () {
              _transform.value = _placed!.clone();
              clamp();
            }),
          ],
        ]),
      ),
    ]);
  }

  /// Сменился только размер экрана (касание в режиме «Весь экран» на миг
  /// показывает системные панели, поворот, клавиатура), а сотрудник уже
  /// подвинул или приблизил схему: не подгоняем заново — схема оставалась
  /// бы прыгать в начало при каждом касании. Сохраняем масштаб и середину
  /// экрана, только не даём уйти за край нового поля.
  bool _keepOnResize(String fitKey, Size viewport) {
    final was = _fittedFor;
    final placed = _placed;
    if (was == null || placed == null || _field == null || was == fitKey) return false;
    String tail(String k) => k.contains('|') ? k.substring(k.indexOf('|')) : k;
    if (tail(was) != tail(fitKey)) return false;
    final now = _transform.value;
    return !List.generate(16, (i) => (now.storage[i] - placed.storage[i]).abs() < 0.5).every((ok) => ok);
  }

  /// Тот же экран и та же зона (frameKey), поменялась только область
  /// столов, а сотрудник уже двигал или приближал схему.
  bool _sameSceneMoved(String fitKey, Size viewport) {
    final was = _fittedFor;
    final placed = _placed;
    if (was == null || placed == null || _field == null || was == fitKey) return false;
    final a = was.split('|'), b = fitKey.split('|');
    if (a.length != 3 || b.length != 3) return false;
    if (a[0] != b[0] || a[2] != b[2] || a[1] == b[1]) return false;
    final now = _transform.value;
    return !List.generate(16, (i) => (now.storage[i] - placed.storage[i]).abs() < 0.5).every((ok) => ok);
  }

  /// Середина экрана остаётся на той же точке схемы.
  void _recenter(Size from, Size to) {
    if (from == to) return;
    final t = _transform.value.getTranslation();
    // Меняем только сдвиг: масштаб в матрице InteractiveViewer по оси z
    // другой, пересобирать матрицу нельзя.
    _transform.value = _transform.value.clone()
      ..setTranslationRaw(t.x + (to.width - from.width) / 2, t.y + (to.height - from.height) / 2, t.z);
  }

  /// Схема не уходит за край поля после смены размера экрана.
  void _clampInto(Size viewport, double w, double h) {
    final m = _transform.value;
    final s = m.storage[0];
    final t = m.getTranslation();
    double c(double v, double field, double view) =>
        field * s <= view ? (view - field * s) / 2 : v.clamp(view - field * s, 0.0).toDouble();
    final nx = c(t.x, w, viewport.width);
    final ny = c(t.y, h, viewport.height);
    if ((nx - t.x).abs() < 0.01 && (ny - t.y).abs() < 0.01) return;
    _transform.value = m.clone()..setTranslationRaw(nx, ny, t.z);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      if (widget.fitToTables) return _fitted(box);
      const pad = 12.0;
      final w = math.max(0.0, box.maxWidth - pad * 2);
      final h = math.max(0.0, box.maxHeight - pad * 2);
      final fit = math.min(w / kHallCanvas.width, h / kHallCanvas.height);
      if (fit >= HallPlanView.comfortableScale || fit <= 0) {
        return Center(
          child: SizedBox(
            width: kHallCanvas.width * fit,
            height: kHallCanvas.height * fit,
            child: FittedBox(child: _canvas()),
          ),
        );
      }
      // Узкий экран: схему можно двигать и приближать. Начальный масштаб —
      // удобный для пальца; видно угол, где начинаются столы, а не пустой
      // левый верхний угол холста.
      final content = _content();
      final start = widget.fitWidth
          ? math.max(fit, math.min(HallPlanView.comfortableScale, math.min(w / content.width, h / content.height)))
          : math.min(HallPlanView.comfortableScale, math.max(fit, h / kHallCanvasClassic.height));
      final Widget viewer;
      if (widget.transformationController == null) {
        viewer = _zoomable(
          viewport: Size(box.maxWidth, box.maxHeight),
          area: Offset.zero & kHallCanvas,
          focus: content,
          minScale: fit,
          start: start,
          pad: pad,
          fitKey: '${box.maxWidth.round()}x${box.maxHeight.round()}|${widget.frameKey}',
        );
      } else {
        viewer = _editorViewer(box, content, fit, start, pad);
      }
      return Stack(
        children: [
          Positioned.fill(child: viewer),
          if (widget.showHint)
            Positioned(
              left: widget.zoomOnTop ? 12 : 0,
              right: widget.zoomOnTop ? 132 : 0,
              bottom: 12,
              child: IgnorePointer(
                child: Align(
                  alignment: widget.zoomOnTop ? Alignment.centerLeft : Alignment.center,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: AppColors.surfaceElevated.withValues(alpha: 0.85),
                      borderRadius: const BorderRadius.all(Radius.circular(999)),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.pinch_outlined, size: 16, color: AppColors.textMuted),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(widget.zoomOnTop ? 'Можно двигать и приближать' : 'Схему можно двигать и приближать',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: AppColors.textMuted)),
                        ),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    });
  }

  /// Редактор зала: холст в начале координат — его автопрокрутка у края
  /// экрана (floor_plan_editor_screen.dart) считает сдвиг от холста.
  Widget _editorViewer(BoxConstraints box, Rect content, double fit, double start, double pad) {
    final applyKey = '${box.maxWidth}|${widget.frameKey}';
    if (_appliedFor != applyKey) {
      _appliedFor = applyKey;
      double place(double from, double canvas, double view) =>
          (pad - from * start).clamp(math.min(pad, view - pad - canvas * start), pad).toDouble();
      _transform.value = Matrix4.identity()
        ..translateByDouble(place(content.left, kHallCanvas.width, box.maxWidth),
            place(content.top, kHallCanvas.height, box.maxHeight), 0, 1)
        ..scaleByDouble(start, start, 1, 1);
    }
    return _withZoomButtons(
        viewport: Size(box.maxWidth, box.maxHeight),
        minScale: fit,
        maxScale: kSaasMode ? 6.0 : 2.5,
        clamp: () => _clampEditor(Size(box.maxWidth, box.maxHeight), pad),
        viewer: _touchAware(InteractiveViewer(
          transformationController: _transform,
          constrained: false,
          minScale: fit,
          maxScale: kSaasMode ? 6.0 : 2.5,
          scaleFactor: _wheelScale,
          panEnabled: widget.panEnabled,
          boundaryMargin: EdgeInsets.all(pad),
          child: _canvas(),
        )));
  }

  /// Редактор: холст с полями [pad] не уходит за край экрана.
  void _clampEditor(Size viewport, double pad) {
    final m = _transform.value;
    final s = m.storage[0];
    final t = m.getTranslation();
    double c(double v, double canvas, double view) {
      final size = canvas * s + pad * 2;
      if (size <= view) return (view - canvas * s) / 2;
      return v.clamp(view - pad - canvas * s, pad).toDouble();
    }

    _transform.value = m.clone()
      ..setTranslationRaw(c(t.x, kHallCanvas.width, viewport.width), c(t.y, kHallCanvas.height, viewport.height), t.z);
  }
}

/// «Пол» зала: скруглённая площадка с редкой сеткой точек — чтобы схема
/// читалась как помещение, а не как столы, висящие в пустоте.
class _FloorPainter extends CustomPainter {
  final Color floor;
  final Color line;

  /// Схема «по столам» уже в рамке экрана — своя граница холста внутри
  /// неё выглядела бы второй рамкой, рисуем только сетку.
  final bool framed;

  /// Пол под столами, когда стены не нарисованы.
  final Rect? room;
  _FloorPainter(this.floor, this.line, {this.framed = false, this.room}) : super(repaint: HallStone.instance);

  @override
  void paint(Canvas canvas, Size size) {
    if (kSaasMode && framed) {
      final r = room;
      if (r != null) paintHallFloor(canvas, Path()..addRRect(RRect.fromRectAndRadius(r, const Radius.circular(34))), floor, key: r);
      return;
    }
    if (!framed) {
      final rect = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(28));
      canvas.drawRRect(rect, Paint()..color = floor.withValues(alpha: 0.35));
      canvas.drawRRect(
        rect,
        Paint()
          ..color = line
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
    final dot = Paint()..color = line.withValues(alpha: 0.9);
    const step = 40.0;
    if (framed) {
      // Схема в рамке: сетка и за краями холста — при прокрутке и на
      // широком экране «пол» не обрывается. Одной командой, а не тысячами
      // кругов по одному.
      const extra = 1600.0;
      final points = <Offset>[
        for (var x = step - extra; x < size.width + extra; x += step)
          for (var y = step - extra; y < size.height + extra; y += step) Offset(x, y),
      ];
      canvas.drawPoints(
        PointMode.points,
        points,
        dot
          ..strokeWidth = 2.8
          ..strokeCap = StrokeCap.round,
      );
      return;
    }
    if (kSaasMode) {
      // Площадка в SaaS вчетверо больше — точки одной командой, а не
      // тысячами кругов (слабые моноблоки на Windows).
      canvas.drawPoints(
        PointMode.points,
        [
          for (var x = step; x < size.width; x += step)
            for (var y = step; y < size.height; y += step) Offset(x, y),
        ],
        dot
          ..strokeWidth = 2.8
          ..strokeCap = StrokeCap.round,
      );
      return;
    }
    for (var x = step; x < size.width; x += step) {
      for (var y = step; y < size.height; y += step) {
        canvas.drawCircle(Offset(x, y), 1.4, dot);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _FloorPainter old) => old.floor != floor || old.line != line || old.framed != framed || old.room != room;
}
