import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart' show PointerDeviceKind, PointerHoverEvent;
import 'package:flutter/material.dart';
import '../../build_info.dart';
import '../../utils/money.dart';
import '../../utils/hourly.dart';

import '../../models/hall_fixture.dart';
import '../../models/hall_label.dart';
import '../../models/hall_wall.dart';
import '../../models/table_model.dart';
import '../../services/firestore_service.dart';
import '../../services/venue_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/hall_layout.dart';
import '../../utils/table_label.dart';
import '../../widgets/hall_table_art.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/hall_fixture_art.dart';
import '../../widgets/hall_floor.dart';
import '../../widgets/hall_plan_view.dart';
import '../../widgets/hall_walls_painter.dart';
import '../../widgets/table_shape.dart';
import '../../widgets/table_tile.dart';
import '../../utils/human_error.dart';
import '../../utils/parse.dart';
import '../../widgets/data_wait.dart';

/// Редактор карты зала: зоны, расстановка столов перетаскиванием,
/// добавление, переименование и удаление, стены помещения.
///
/// Схема — та же, что видят сотрудники (логический холст, см.
/// hall_layout.dart): как расставили здесь, так и будет в зале на любом
/// телефоне или планшете.
class FloorPlanEditorScreen extends StatefulWidget {
  const FloorPlanEditorScreen({super.key});

  @override
  State<FloorPlanEditorScreen> createState() => _FloorPlanEditorScreenState();
}

class _FloorPlanEditorScreenState extends State<FloorPlanEditorScreen> {
  final _fs = FirestoreService();
  late final Stream<List<TableModel>> _stream = _fs.tablesStream();
  final _canvasKey = GlobalKey();
  final _viewportKey = GlobalKey();
  final _transform = TransformationController();

  /// Выбранный стол: под схемой — стрелки для точного сдвига, поворот и
  /// настройки. Перетаскивать пальцем на телефоне неточно.
  String? _selectedId;

  /// Стол, который сейчас тащат, где палец и куда стол встанет.
  TableModel? _dragging;
  Offset? _pointer;
  ({Rect rect, double x, double y, bool blocked})? _drop;

  /// Где коснулись схемы (экранные координаты) и в какой точке стола его
  /// взяли (координаты холста): стол едет за пальцем, оставаясь под ним
  /// той же точкой, а не прыгает.
  Offset? _downAt;
  Offset _grab = Offset.zero;

  /// Прокрутка схемы, пока стол держат у края экрана.
  Timer? _panTimer;
  Offset _panSpeed = Offset.zero;

  /// Стены всех зон (см. HallWall).
  List<HallWall> _walls = [];
  StreamSubscription<List<HallWall>>? _wallsSub;

  /// Подписи всех зон (см. HallLabel).
  List<HallLabel> _labels = [];
  StreamSubscription<List<HallLabel>>? _labelsSub;

  /// Что делает палец в режиме рисования: стены или подписи.
  _DrawTool _tool = _DrawTool.wall;

  /// Выбранная дверь или лестница: внизу — её вид, размер и поворот.
  String? _selectedFixtureId;

  /// Вид, который встанет по касанию схемы.
  final Map<HallFixtureKind, HallFixture> _fresh = {
    for (final k in HallFixtureKind.values) k: HallFixture.fresh(k, k.shapes.first.$1),
  };

  /// Только что убрали: «Вернуть» — в самой панели, а не всплывающим
  /// сообщением: оно закрывало «Готово» (скриншот владельца 26.12.2026).
  ({String text, VoidCallback back})? _removed;
  Timer? _removedTimer;

  /// Высота нижней панели: сообщения показываются над ней.
  final _barKey = GlobalKey();
  double _barHeight = 0;

  /// Подпись, которую тащат, и где она сейчас (на холсте).
  String? _dragLabelId;
  Offset? _dragLabelAt;
  HallFixture? _dragFixture;

  /// Лестница, которую рисуют пальцем: след на холсте, снизу вверх.
  List<Offset> _stairs = [];

  /// Точка выбранной лестницы, которую тянут: её поворот или конец.
  int? _dragVertex;

  // ---- Рисование стен ----
  /// Режим «Стены»: палец рисует стены, столы не трогаются.
  bool _wallMode = false;

  /// Углы стены, которую сейчас рисуют (ещё не сохранена).
  List<Offset> _draft = [];

  /// Куда встанет следующий угол: палец ведут по схеме или мышь над ней.
  Offset? _preview;

  /// Стены ровно по горизонтали, вертикали или под 45°.
  bool _straight = true;

  /// Выбранная стена — её можно удалить.
  String? _selectedWallId;

  /// Стены, нарисованные за этот заход, — для «Отменить».
  final List<String> _drawnIds = [];

  /// Пальцы на схеме: двумя схему двигают и приближают, а не рисуют.
  final Set<int> _pointers = {};
  bool _multiTouch = false;
  Offset? _wallDownGlobal;
  Offset? _wallDownLocal;
  bool _stroking = false;

  @override
  void initState() {
    super.initState();
    _wallsSub = _fs.hallWallsStream().listen((w) {
      if (mounted) setState(() => _walls = w);
    });
    _labelsSub = _fs.hallLabelsStream().listen((l) {
      if (mounted) setState(() => _labels = l);
    });
  }

  @override
  void dispose() {
    _panTimer?.cancel();
    _wallsSub?.cancel();
    _labelsSub?.cancel();
    _removedTimer?.cancel();
    _transform.dispose();
    super.dispose();
  }

  List<TableModel> _tables = [];

  /// Зона, которую сейчас расставляем ('' — столы без зоны).
  String _zone = '';

  /// Зоны, заведённые кнопкой «+ Зона», в которых ещё нет столов: зона
  /// хранится в самих столах, поэтому до первого стола она живёт здесь.
  final List<String> _newZones = [];

  /// Вкладки зон — чтобы прокрутить к выбранной (новая зона оказывается в
  /// конце списка и на телефоне уходила за край экрана).
  final Map<String, GlobalKey> _zoneKeys = {};

  void _showZone(String zone) {
    // Недорисованная стена остаётся в своей зоне.
    if (zone != _zone) unawaited(_finishDraft());
    setState(() {
      _zone = zone;
      _selectedId = null;
      _selectedWallId = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _zoneKeys[zone]?.currentContext;
      if (ctx != null) Scrollable.ensureVisible(ctx, alignment: 0.5, duration: const Duration(milliseconds: 250));
    });
  }

  /// Все зоны: из столов, из стен (зона, где пока только стены) и только
  /// что заведённые.
  List<String> get _allZones {
    final zones = hallZones(_tables);
    for (final z in [..._walls.map((w) => w.zone), ..._labels.map((l) => l.zone)]) {
      if (z.isNotEmpty && !zones.contains(z)) zones.add(z);
    }
    _newZones.removeWhere(zones.contains);
    return [...zones, ..._newZones];
  }

  List<HallWall> get _zoneWalls => _walls.where((w) => w.zone == _zone).toList();

  /// Подписи зоны; перетаскиваемая — там, где сейчас палец. Лестница, которую
  /// рисуют, видна сразу — уже со ступенями.
  List<HallLabel> get _zoneLabels => [
        if (_drawing case final l?) l,
        for (final l in _labels)
          if (l.zone == _zone) l.id == _dragLabelId && _dragLabelAt != null ? l.copyWith(at: _dragLabelAt, fixture: _dragFixture) : l,
      ];

  /// Только что перетащенный стол — показываем на новом месте сразу, не
  /// дожидаясь ответа базы (иначе плитка на миг прыгала обратно).
  final Map<String, ({double x, double y, int rotation})> _moved = {};

  List<TableModel> get _inZone => _tables.where((t) => t.zone == _zone).toList();

  /// Стол с учётом сдвигов, которые база ещё не подтвердила: две стрелки
  /// подряд должны сдвинуть стол на два шага, а не дважды на один.
  /// Панель под схемой могла получить стол до ответа базы — берём свежий
  /// из списка по id.
  TableModel _live(TableModel table) {
    final t = _tables.where((x) => x.id == table.id).firstOrNull ?? table;
    final m = _moved[t.id];
    return m == null ? t : t.copyWith(x: m.x, y: m.y, rotation: m.rotation);
  }

  /// Новый стол — в первую свободную ячейку сетки своей зоны, а не всегда
  /// в одну точку: иначе столы ложились друг на друга, и казалось, что
  /// «больше одного стола не добавить».
  ({double x, double y}) _nextFreePosition(String zone, Size size) {
    final taken = [
      for (final t in _tables.where((t) => t.zone == zone))
        Rect.fromLTWH(hallTileOffset(t).left, hallTileOffset(t).top, hallTileSize(t).width, hallTileSize(t).height)
            .inflate(12),
    ];
    const step = kHallTile / 2;
    for (var top = 16.0; top + size.height <= kHallCanvas.height; top += step) {
      for (var left = 16.0; left + size.width <= kHallCanvas.width; left += step) {
        final r = Rect.fromLTWH(left, top, size.width, size.height);
        if (!taken.any((o) => o.overlaps(r))) return hallFractionForTopLeft(left, top, size);
      }
    }
    return (x: 0.5, y: 0.5);
  }

  /// Кнопка «Повернуть» на плитке: четверть оборота по часовой, на месте.
  Future<void> _rotate(TableModel table) async {
    final t = _live(table);
    final r = hallRotated(t);
    // Стол, который уже наехал на соседа (старая расстановка), крутить можно.
    if (_collides(r) && !_collides(t)) {
      _snack('Повернуть не получится — мешает соседний стол');
      return;
    }
    setState(() => _moved[t.id] = (x: r.x, y: r.y, rotation: r.rotation));
    try {
      await _fs.updateTableLayout(t.id, rotation: r.rotation, x: r.x, y: r.y);
    } catch (e) {
      _snack('Не удалось повернуть стол: ${humanError(e, lower: true)}');
    }
  }

  String _suggestName() {
    final numbers = _tables
        .map((t) => RegExp(r'(\d+)\s*$').firstMatch(t.name)?.group(1))
        .whereType<String>()
        .map(int.parse)
        .toList();
    final next = numbers.isEmpty ? _tables.length + 1 : numbers.reduce((a, b) => a > b ? a : b) + 1;
    return 'Стол $next';
  }

  Future<void> _addTable() async {
    final result = await _showTableDialog();
    if (result == null) return;
    final pos = _nextFreePosition(
      result.zone,
      hallTileSize(TableModel(id: '', name: '', x: 0, y: 0, shape: result.shape, rotation: result.rotation)),
    );
    final newId = _fs.newTableId();
    try {
      await _fs.addTable(TableModel(
        id: newId,
        name: result.name,
        x: pos.x,
        y: pos.y,
        seats: result.seats,
        shape: result.shape,
        rotation: result.rotation,
        maxOpenSessions: result.maxOpenSessions,
        zone: result.zone,
      ));
      if (kSaasMode && result.hourlyPrice > 0) await _saveCabin(newId, result.name, result.hourlyPrice);
      if (mounted && result.zone != _zone) setState(() => _zone = result.zone);
    } catch (e) {
      _snack('Не удалось добавить стол: ${humanError(e, lower: true)}');
    }
  }

  /// Такой же стол рядом: справа, снизу, слева, сверху — где свободно.
  Future<void> _copyTable(TableModel table) async {
    final t = _live(table);
    final o = hallTileOffset(t);
    final size = hallTileSize(t);
    final id = _fs.newTableId();
    var copy = TableModel(
      id: id,
      name: _suggestName(),
      x: t.x,
      y: t.y,
      seats: t.seats,
      shape: t.shape,
      rotation: t.rotation,
      maxOpenSessions: t.maxOpenSessions,
      zone: t.zone,
    );
    final dx = size.width + kHallGridStep, dy = size.height + kHallGridStep;
    var placed = false;
    for (final d in [Offset(dx, 0), Offset(0, dy), Offset(-dx, 0), Offset(0, -dy)]) {
      final left = o.left + d.dx, top = o.top + d.dy;
      if (left < 0 || top < 0 || left + size.width > kHallCanvas.width || top + size.height > kHallCanvas.height) continue;
      final f = hallFractionForTopLeft(left, top, size);
      final next = copy.copyWith(x: f.x, y: f.y);
      if (_collides(next)) continue;
      copy = next;
      placed = true;
      break;
    }
    if (!placed) {
      final f = _nextFreePosition(t.zone, size);
      copy = copy.copyWith(x: f.x, y: f.y);
    }
    try {
      await _fs.addTable(copy);
      if (kSaasMode && t.isCabin) await _fs.setTableHourlyPrice(id, t.hourlyPrice);
      if (mounted) setState(() => _selectedId = id);
    } catch (e) {
      _snack('Не удалось добавить стол: ${humanError(e, lower: true)}');
    }
  }

  /// Удалить стол: одно подтверждение. Стол с открытым чеком не удаляется.
  Future<void> _deleteTable(TableModel table) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Удалить стол?'),
        content: Text('«${table.name}» исчезнет со схемы. Вернуть его будет нельзя.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    try {
      await _fs.deleteTableSafe(table.id);
      if (mounted && _selectedId == table.id) setState(() => _selectedId = null);
    } on TableOccupiedDeleteException catch (e) {
      _snack(e.toString());
    } catch (e) {
      _snack('Не удалось удалить стол: ${humanError(e, lower: true)}');
    }
  }

  Future<void> _editTable(TableModel table) async {
    final result = await _showTableDialog(existing: table);
    if (result == null || !mounted) return;
    if (result.delete) {
      await _deleteTable(table);
      return;
    }
    try {
      await _fs.updateTableSettings(
        table.id,
        name: result.name,
        seats: result.seats,
        shape: result.shape,
        rotation: result.rotation,
        maxOpenSessions: result.maxOpenSessions,
        zone: result.zone,
      );
      if (kSaasMode && result.hourlyPrice != table.hourlyPrice) {
        await _saveCabin(table.id, result.name, result.hourlyPrice);
      }
      // Поменялась форма или поворот — у плитки другой размер. Центр
      // оставляем на месте, чтобы стол не «уехал» от соседних.
      final updated = table.copyWith(shape: result.shape, rotation: result.rotation);
      if (hallTileSize(table) != hallTileSize(updated) && mounted) {
        final f = hallRefit(table, updated);
        setState(() => _moved[table.id] = (x: f.x, y: f.y, rotation: f.rotation));
        await _fs.updateTablePosition(table.id, f.x, f.y);
      }
      if (result.zone != _zone) {
        _snack('«${result.name}» перенесён в зону «${result.zone.isEmpty ? kNoZoneLabel : result.zone}»');
      }
    } catch (e) {
      _snack('Не удалось сохранить стол: ${humanError(e, lower: true)}');
    }
  }

  /// Ответ диалога зоны «удалить» — не может совпасть с названием.
  static const _deleteZone = '\u0000delete';

  /// «+ Зона» ([zone] == null) или переименование зоны [zone] ('' — столы
  /// без зоны: так им дают имя, например «Основной зал»). Имя уже
  /// существующей зоны — столы переезжают в неё.
  Future<void> _editZone(String? zone) async {
    final isNew = zone == null;
    final ctrl = TextEditingController(text: zone ?? '');
    final existing = _allZones;
    final inZone = isNew ? <TableModel>[] : _tables.where((t) => t.zone == zone).toList();
    final wallCount = isNew
        ? 0
        : _walls.where((w) => w.zone == zone).length + _labels.where((l) => l.zone == zone).length;
    String? error;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSt) {
        final suggestions =
            ['Основной зал', 'Терраса', '2 этаж', 'VIP', 'Веранда', 'Бар'].where((s) => !existing.contains(s)).toList();
        void save() {
          final name = ctrl.text.trim();
          if (name.isEmpty) return setSt(() => error = 'Введите название зоны');
          if (name.length > 30) return setSt(() => error = 'Не длиннее 30 символов');
          if (name == kNoZoneLabel) return setSt(() => error = 'Выберите другое название');
          if (isNew && existing.contains(name)) return setSt(() => error = 'Такая зона уже есть');
          Navigator.pop(ctx, name);
        }

        return AlertDialog(
          scrollable: true,
          title: Text(isNew ? 'Новая зона' : 'Зона «${zone.isEmpty ? kNoZoneLabel : zone}»'),
          content: SizedBox(
            width: 380,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                textCapitalization: TextCapitalization.sentences,
                decoration: InputDecoration(labelText: 'Название', hintText: 'Например, Терраса', errorText: error),
                onSubmitted: (_) => save(),
              ),
              if (suggestions.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(spacing: 6, runSpacing: 6, children: [
                  for (final s in suggestions) ActionChip(label: Text(s), onPressed: () => setSt(() => ctrl.text = s)),
                ]),
              ],
              const SizedBox(height: 10),
              Text(
                isNew
                    ? 'У каждой зоны своя схема. Новые столы кнопкой «Стол» добавятся в неё.'
                    : inZone.isEmpty && wallCount > 0
                        ? 'Столов в зоне нет. «Удалить» уберёт зону вместе с её стенами и подписями.'
                        : 'Новое имя получат все столы этой зоны (${inZone.length}). Если такая зона уже есть — столы переедут в неё.',
                style: TextStyle(fontSize: 12, color: AppColors.textMuted),
              ),
            ]),
          ),
          actions: [
            if (!isNew && inZone.isEmpty)
              TextButton(
                onPressed: () => Navigator.pop(ctx, _deleteZone),
                child: Text('Удалить', style: TextStyle(color: AppColors.danger)),
              ),
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(onPressed: save, child: Text(isNew ? 'Добавить' : 'Сохранить')),
          ],
        );
      }),
    );
    if (result == null || !mounted) return;
    if (result == _deleteZone) {
      if (wallCount > 0) {
        try {
          await _fs.moveHallDrawing(zone!, null);
        } catch (e) {
          _snack('Не удалось удалить стены зоны: ${humanError(e, lower: true)}');
          return;
        }
      }
      if (!mounted) return;
      unawaited(_finishDraft(save: false));
      setState(() {
        _newZones.remove(zone);
        _zone = '';
        _selectedWallId = null;
      });
      return;
    }
    if (isNew) {
      _newZones.add(result);
      _showZone(result);
      return;
    }
    if (result == zone) return;
    // Стены зоны переезжают вместе с ней — и недорисованная тоже.
    await _finishDraft().timeout(const Duration(seconds: 5), onTimeout: () {});
    if (inZone.isEmpty) {
      if (wallCount > 0) {
        try {
          await _fs.moveHallDrawing(zone, result);
        } catch (e) {
          _snack('Не удалось переименовать зону: ${humanError(e, lower: true)}');
          return;
        }
      }
      final i = _newZones.indexOf(zone);
      if (i >= 0) _newZones[i] = result;
      if (mounted) _showZone(result);
      return;
    }
    try {
      await _fs.setTablesZone([for (final t in inZone) t.id], result);
      if (wallCount > 0) await _fs.moveHallDrawing(zone, result);
      if (mounted) _showZone(result);
    } catch (e) {
      _snack('Не удалось переименовать зону: ${humanError(e, lower: true)}');
    }
  }

  /// Кабинка: цена часа стола (0 — обычный стол). Отметили кабинку, а
  /// «Почасовая оплата» выключена — включаем её сами, иначе время не пойдёт.
  Future<void> _saveCabin(String tableId, String name, double price) async {
    await _fs.setTableHourlyPrice(tableId, price);
    if (price > 0 && !HourlySettings.enabled) {
      await HourlySettings.save(enabled: true);
      _snack('«$name» — кабинка, ${rub(price)} в час. «Почасовая оплата» включена');
    } else {
      _snack(price > 0 ? '«$name» — кабинка, ${rub(price)} в час' : '«$name» — обычный стол, плата за время не берётся');
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<_TableForm?> _showTableDialog({TableModel? existing}) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? _suggestName());
    var seats = existing?.seats ?? 4;
    var shape = kTableShapes.contains(existing?.shape) ? existing!.shape : 'rect';
    var rotation = existing?.rotation ?? 0;
    var maxOpenSessions = existing?.maxOpenSessions ?? 2;
    final zoneCtrl = TextEditingController(text: existing?.zone ?? _zone);
    final zones = _allZones;
    String? error;
    // Кабинка (SaaS): время за столом платное, своя цена часа.
    var cabin = existing?.isCabin ?? false;
    final hourCtrl = TextEditingController(
        text: existing != null && existing.isCabin
            ? existing.hourlyPrice.toStringAsFixed(existing.hourlyPrice % 1 == 0 ? 0 : 2)
            : '');
    String? hourError;

    final result = await showDialog<_TableForm>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSt) {
        Widget stepper(String label, int value, int min, int max, ValueChanged<int> onChanged) => Row(
              children: [
                Expanded(child: Text(label, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w500))),
                IconButton.filledTonal(
                  tooltip: 'Меньше',
                  icon: const Icon(Icons.remove),
                  onPressed: value > min ? () => setSt(() => onChanged(value - 1)) : null,
                ),
                SizedBox(
                  width: 40,
                  child: Text('$value',
                      textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 18)),
                ),
                IconButton.filledTonal(
                  tooltip: 'Больше',
                  icon: const Icon(Icons.add),
                  onPressed: value < max ? () => setSt(() => onChanged(value + 1)) : null,
                ),
              ],
            );
        return AlertDialog(
          title: Text(existing == null ? 'Новый стол' : 'Стол «${existing.name}»'),
          insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _TableStage(
                    table: TableModel(
                        id: '', name: nameCtrl.text.trim(), x: 0, y: 0, seats: seats, shape: shape, rotation: rotation),
                    onRotate: tableShapeRotates(shape) ? () => setSt(() => rotation = (rotation + 1) % 4) : null,
                  ),
                  const SizedBox(height: 12),
                  LayoutBuilder(builder: (_, box) {
                    final cols = box.maxWidth >= 400 ? 6 : 3;
                    final w = (box.maxWidth - 8 * (cols - 1)) / cols;
                    return Wrap(spacing: 8, runSpacing: 8, children: [
                      for (final s in kTableShapes)
                        SizedBox(
                          width: w,
                          child: _ShapeTile(shape: s, selected: shape == s, onTap: () => setSt(() => shape = s)),
                        ),
                    ]);
                  }),
                  const SizedBox(height: 16),
                  TextField(
                    controller: nameCtrl,
                    decoration: InputDecoration(labelText: 'Название', errorText: error),
                    onChanged: (_) => setSt(() => error = null),
                  ),
                  const SizedBox(height: 10),
                  stepper('Мест за столом', seats, 1, 99, (v) => seats = v),
                  const SizedBox(height: 10),
                  TextField(
                    controller: zoneCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Зона (необязательно)',
                      hintText: 'Например, Терраса или VIP',
                    ),
                    onChanged: (_) => setSt(() {}),
                  ),
                  if (zones.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(spacing: 6, runSpacing: 6, children: [
                      for (final z in zones)
                        ChoiceChip(
                          label: Text(z),
                          selected: zoneCtrl.text.trim() == z,
                          onSelected: (_) => setSt(() => zoneCtrl.text = z),
                        ),
                      ChoiceChip(
                        label: const Text(kNoZoneLabel),
                        selected: zoneCtrl.text.trim().isEmpty,
                        onSelected: (_) => setSt(() => zoneCtrl.clear()),
                      ),
                    ]),
                  ],
                  const SizedBox(height: 14),
                  stepper('Счетов на столе сразу', maxOpenSessions, 1, 6, (v) => maxOpenSessions = v),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text('Два и больше, если компании платят раздельно.',
                        style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
                  ),
                  if (kSaasMode) ...[
                    Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
                      decoration: BoxDecoration(
                        color: cabin ? AppColors.selection : Colors.transparent,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: cabin ? AppColors.brass : AppColors.border),
                      ),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        SwitchListTile(
                          key: const Key('table-cabin'),
                          contentPadding: EdgeInsets.zero,
                          value: cabin,
                          onChanged: (v) => setSt(() {
                            cabin = v;
                            hourError = null;
                          }),
                          secondary: Icon(Icons.schedule, color: cabin ? AppColors.brass : AppColors.textMuted),
                          title: const Text('Кабинка: оплата по часам', style: TextStyle(fontWeight: FontWeight.w600)),
                          subtitle: Text(
                              cabin
                                  ? 'Счёт на этом столе сразу считает время, каждый следующий час касса добавит сама.'
                                  : 'Для кабинок, бильярда и приставок. У обычного стола выключено.',
                              style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
                        ),
                        if (cabin)
                          TextField(
                            key: const Key('table-hour-price'),
                            controller: hourCtrl,
                            autofocus: existing?.isCabin != true,
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            decoration: InputDecoration(
                              labelText: 'Цена за 1 час, ₽',
                              suffixText: '₽/час',
                              errorText: hourError,
                            ),
                          ),
                      ]),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            if (existing != null)
              TextButton(
                onPressed: () => Navigator.pop(ctx, const _TableForm.delete()),
                child: Text('Удалить', style: TextStyle(color: AppColors.danger)),
              ),
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(
              onPressed: () {
                final name = nameCtrl.text.trim();
                if (name.isEmpty) {
                  setSt(() => error = 'Введите название');
                  return;
                }
                final clash =
                    _tables.any((t) => t.id != existing?.id && t.name.trim().toLowerCase() == name.toLowerCase());
                if (clash) {
                  setSt(() => error = 'Стол с таким названием уже есть');
                  return;
                }
                var hourly = 0.0;
                if (kSaasMode && cabin) {
                  hourly = parseNumber(hourCtrl.text.trim().replaceAll(',', '.').replaceAll(' ', '')) ?? 0;
                  if (hourly <= 0 || hourly > 1000000) {
                    setSt(() => hourError = 'Впишите цену часа');
                    return;
                  }
                  hourly = double.parse(hourly.toStringAsFixed(2));
                }
                Navigator.pop(
                  ctx,
                  _TableForm(
                    name: name,
                    seats: seats,
                    shape: shape,
                    rotation: tableShapeRotates(shape) ? rotation : 0,
                    maxOpenSessions: maxOpenSessions,
                    zone: zoneCtrl.text.trim(),
                    hourlyPrice: hourly,
                  ),
                );
              },
              child: const Text('Сохранить'),
            ),
          ],
        );
      }),
    );
    return result;
  }

  RenderBox? get _canvasBox => _canvasKey.currentContext?.findRenderObject() as RenderBox?;

  /// Сколько экранных точек в точке холста сейчас (схему приближают).
  double _canvasScale() {
    final box = _canvasBox;
    if (box == null || !box.hasSize) return 1;
    return (box.localToGlobal(Offset(kHallCanvas.width, 0)) - box.localToGlobal(Offset.zero)).dx / kHallCanvas.width;
  }

  /// Стол наезжает на другой стол своей зоны.
  bool _collides(TableModel moved) =>
      _tables.any((o) => o.id != moved.id && o.zone == moved.zone && hallTablesOverlap(moved, o));

  void _dragStarted(TableModel t) {
    final box = _canvasBox;
    final o = hallTileOffset(t);
    final size = hallTileSize(t);
    final down = _downAt;
    _grab = box != null && down != null
        ? box.globalToLocal(down) - Offset(o.left, o.top)
        : Offset(size.width / 2, size.height / 2);
    setState(() {
      _dragging = t;
      _selectedId = null;
      _drop = null;
    });
    _panTimer ??= Timer.periodic(const Duration(milliseconds: 16), (_) => _autoPan());
  }

  void _dragUpdated(Offset globalPointer) {
    _pointer = globalPointer;
    _updateDrop();
    _updatePanSpeed();
  }

  /// Куда встанет стол, если отпустить сейчас: с привязкой к сетке, как
  /// при сохранении. Сам стол рисуется прямо там, на схеме, в зелёной рамке
  /// (красная — место занято): отдельная плитка «в руке» закрывала бы это
  /// место.
  void _updateDrop() {
    final t = _dragging, p = _pointer, box = _canvasBox;
    if (t == null || p == null || box == null) return;
    final size = hallTileSize(t);
    final topLeft = box.globalToLocal(p) - _grab;
    final f = hallFractionForTopLeft(topLeft.dx, topLeft.dy, size);
    final moved = t.copyWith(x: f.x, y: f.y);
    final o = hallTileOffset(moved);
    final rect = Rect.fromLTWH(o.left, o.top, size.width, size.height);
    final blocked = _collides(moved);
    if (_drop?.rect != rect || _drop?.blocked != blocked) {
      setState(() => _drop = (rect: rect, x: f.x, y: f.y, blocked: blocked));
    }
  }

  /// Палец у края видимой части схемы — прокручиваем туда. Только когда
  /// схема не помещается целиком (телефон); чем ближе к краю, тем быстрее.
  void _updatePanSpeed() {
    final view = _viewportKey.currentContext?.findRenderObject() as RenderBox?;
    final p = _pointer;
    if (view == null || p == null || !view.hasSize) return;
    final local = view.globalToLocal(p);
    const edge = 56.0, maxStep = 14.0;
    double axis(double pos, double len) {
      if (pos < edge) return -maxStep * (1 - pos.clamp(0.0, edge) / edge);
      if (pos > len - edge) return maxStep * (1 - (len - pos).clamp(0.0, edge) / edge);
      return 0;
    }

    _panSpeed = Offset(axis(local.dx, view.size.width), axis(local.dy, view.size.height));
  }

  void _autoPan() {
    if (_dragging == null || _panSpeed == Offset.zero) return;
    final view = _viewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (view == null || !view.hasSize) return;
    // Масштаб — фактический: на планшете схема вписана целиком без
    // прокрутки, и тогда крутить нечего.
    final scale = _canvasScale();
    final t = _transform.value.getTranslation();
    const pad = 12.0;
    double shift(double current, double speed, double canvas, double viewLen) {
      final w = canvas * scale;
      if (w <= viewLen - pad * 2) return current; // помещается — крутить некуда
      return (current - speed).clamp(viewLen - pad - w, pad).toDouble();
    }

    final nx = shift(t.x, _panSpeed.dx, kHallCanvas.width, view.size.width);
    final ny = shift(t.y, _panSpeed.dy, kHallCanvas.height, view.size.height);
    if (nx == t.x && ny == t.y) return;
    _transform.value = Matrix4.identity()
      ..translateByDouble(nx, ny, 0, 1)
      ..scaleByDouble(scale, scale, 1, 1);
    _updateDrop();
  }

  void _dragEnded() {
    final t = _dragging, drop = _drop;
    _panTimer?.cancel();
    _panTimer = null;
    _panSpeed = Offset.zero;
    setState(() {
      _dragging = null;
      _drop = null;
      _pointer = null;
    });
    if (t == null || drop == null) return;
    if (drop.blocked) {
      _snack('Здесь уже стоит другой стол — поставьте на свободное место');
      return;
    }
    _place(t, drop.x, drop.y);
  }

  void _place(TableModel t, double x, double y) {
    setState(() => _moved[t.id] = (x: x, y: y, rotation: t.rotation));
    _fs
        .updateTablePosition(t.id, x, y)
        .catchError((e) => _snack('Не удалось переставить стол: ${humanError(e, lower: true)}'));
  }

  /// Стрелки под схемой: сдвиг выбранного стола на шаг сетки.
  void _nudge(TableModel table, double dx, double dy) {
    final t = _live(table);
    final o = hallTileOffset(t);
    final size = hallTileSize(t);
    final f = hallFractionForTopLeft(o.left + dx * kHallGridStep, o.top + dy * kHallGridStep, size);
    if ((f.x - t.x).abs() < 1e-6 && (f.y - t.y).abs() < 1e-6) {
      _snack('Дальше край схемы');
      return;
    }
    final moved = t.copyWith(x: f.x, y: f.y);
    if (_collides(moved) && !_collides(t)) {
      _snack('Там другой стол');
      return;
    }
    _place(t, f.x, f.y);
  }

  /// Рамки поверх схемы: выбранный стол и место, куда встанет перетаскиваемый.
  Widget _overlay() {
    Widget frame(TableModel t, Rect r, Color color) => Positioned(
          left: r.left,
          top: r.top,
          child: TableShapeBox(
            table: t,
            size: r.size,
            fill: color.withValues(alpha: 0.22),
            borderColor: color,
            borderWidth: 3,
            child: const SizedBox.shrink(),
          ),
        );
    final dragging = _dragging, drop = _drop;
    return Stack(clipBehavior: Clip.none, children: [
      // Коснулись двери или лестницы — её настройки.
      for (final l in _zoneLabels)
        if (l.fixture case final f?)
          Positioned.fromRect(
            rect: f.bounds.shift(l.at).inflate(8),
            child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => _pickFixtureAt(l.at + (f.isPath ? f.path.first : Offset.zero))),
          ),
      IgnorePointer(
        child: Stack(clipBehavior: Clip.none, children: [
        if (dragging != null && drop != null) ...[
          frame(dragging, drop.rect.inflate(5), drop.blocked ? AppColors.danger : AppColors.success),
          Positioned(
            left: drop.rect.left,
            top: drop.rect.top,
            child: Opacity(
              opacity: 0.92,
              child: TableTile(table: dragging.copyWith(x: drop.x, y: drop.y), editorMode: true),
            ),
          ),
        ],
      ]),
      ),
    ]);
  }

  // ---------- Пол ----------

  /// Панель выбора пола открыта.
  bool _floorMode = false;
  String? _floorPick;
  String get _floor => _floorPick ?? hallFloorId(VenueService.instance.cached.hallFloor);

  /// Пол меняется сразу и на всех кассах: выбирают, глядя на свой зал.
  Future<void> _pickFloor(String id) async {
    if (id == _floor) return;
    setState(() => _floorPick = id);
    try {
      await VenueService.instance.saveHallFloor(id);
    } catch (_) {
      if (mounted) _snack('Пол не сохранился. Проверьте связь и выберите ещё раз');
    }
    // Дальше — как в базе: пол могли сменить и с другой кассы.
    if (mounted) setState(() => _floorPick = null);
  }

  Widget _floorBar() {
    Widget tile((String, String) f) => _choice(
          f.$2,
          f.$1 == _floor,
          SizedBox(height: 46, width: double.infinity, child: HallFloorThumb(f.$1)),
          () => _pickFloor(f.$1),
        );
    return _bar(LayoutBuilder(builder: (context, c) {
      final cols = c.maxWidth < 480 ? 3 : kHallFloors.length;
      return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Пол зала', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, letterSpacing: -0.3)),
              // Схеме нужно место: выбирают, глядя на неё.
              Text('Такой же увидят гости',
                  textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.15),
                  style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
            ]),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48), padding: const EdgeInsets.symmetric(horizontal: 18)),
            onPressed: () => setState(() => _floorMode = false),
            icon: const Icon(Icons.check, size: 18),
            label: const Text('Готово'),
          ),
        ]),
        for (var i = 0; i < kHallFloors.length; i += cols) ...[
          const SizedBox(height: 10),
          _row([for (final f in kHallFloors.skip(i).take(cols)) tile(f)]),
        ],
      ]);
    }));
  }

  // ---------- Стены ----------

  void _enterWallMode([_DrawTool tool = _DrawTool.wall]) {
    setState(() {
      _wallMode = true;
      _tool = tool;
      _selectedId = null;
      _selectedWallId = null;
      _selectedFixtureId = null;
      _drawnIds.clear();
    });
  }

  void _exitWallMode() {
    unawaited(_finishDraft());
    setState(() {
      _wallMode = false;
      _selectedWallId = null;
      _selectedFixtureId = null;
      _removed = null;
      _drawnIds.clear();
    });
  }

  /// Радиус «примагничивания» к углам — ~24 экранных точки при любом
  /// масштабе схемы.
  double get _magnet => math.max(14.0, 24 / _canvasScale());

  /// Углы стен зоны и нарисованной стены — к ним примагничивается палец,
  /// чтобы стены сходились точно.
  List<Offset> get _corners => [for (final w in _zoneWalls) ...w.points, ..._draft];

  /// Начало стены: угол рядом или узел сетки.
  Offset _snapStart(Offset raw) => hallNearestCorner(raw, _corners, _magnet) ?? hallSnapToGrid(raw);

  /// Следующий угол от [from]: первый угол контура (замкнуть), угол другой
  /// стены рядом или ровное продолжение по сетке.
  Offset _snapNext(Offset from, Offset raw) {
    final near = hallNearestCorner(raw, [if (_draft.length >= 3) _draft.first, ..._corners], _magnet);
    if (near != null && near != from) return near;
    return hallWallEnd(from, raw, straight: _straight);
  }

  /// Сохранить нарисованную стену ([closed] — контур замкнут) и начать
  /// следующую с чистого листа.
  Future<void> _finishDraft({bool closed = false, bool save = true}) async {
    final points = _draft;
    if (points.isEmpty && _preview == null) return;
    setState(() {
      _draft = [];
      _preview = null;
      _stroking = false;
    });
    if (!save || points.length < 2 || _full(_walls.length, HallWall.maxCount)) return;
    final id = _fs.newHallWallId();
    final wall = HallWall(id: id, zone: _zone, points: points, closed: closed && points.length >= 3);
    _drawnIds.add(id);
    try {
      await _fs.saveHallWall(id, wall);
    } catch (e) {
      _drawnIds.remove(id);
      _snack('Не удалось сохранить стену: ${humanError(e, lower: true)}');
    }
  }

  void _addCorner(Offset p) {
    if (_draft.isEmpty) {
      setState(() => _draft = [p]);
      return;
    }
    if ((p - _draft.last).distance < 1) return;
    if (_draft.length >= 3 && (p - _draft.first).distance < 1) {
      unawaited(_finishDraft(closed: true));
      return;
    }
    setState(() => _draft = [..._draft, p]);
    // Очень длинный контур — сохраняем кусок и продолжаем из его конца.
    if (_draft.length >= HallWall.maxPoints) {
      final last = _draft.last;
      unawaited(_finishDraft());
      setState(() => _draft = [last]);
    }
  }

  /// Коснулись двери или лестницы, когда рисуют стены или двигают столы, —
  /// сразу её настройки.
  bool _pickFixtureAt(Offset local) {
    final l = _labelAt(local);
    if (l?.fixture == null) return false;
    if (!_wallMode) _enterWallMode();
    setState(() => _selectFixture(l!));
    return true;
  }

  /// Касание без движения: угол стены, а если стена ещё не начата — выбор
  /// существующей стены (чтобы удалить) или начало новой.
  void _wallTap(Offset local) {
    if (_draft.isEmpty && _pickFixtureAt(local)) return;
    if (_draft.isNotEmpty) {
      _addCorner(_snapNext(_draft.last, local));
      return;
    }
    HallWall? hit;
    var best = math.max(kHallWallWidth, _magnet * 0.8);
    for (final w in _zoneWalls) {
      final d = w.distanceTo(local);
      if (d <= best) {
        hit = w;
        best = d;
      }
    }
    if (hit != null) {
      setState(() => _selectedWallId = _selectedWallId == hit!.id ? null : hit.id);
      return;
    }
    if (_selectedWallId != null) {
      setState(() => _selectedWallId = null);
      return;
    }
    _addCorner(_snapStart(local));
  }

  /// Подпись под пальцем (с запасом — подписи мелкие).
  HallLabel? _labelAt(Offset local) {
    final pad = math.max(8.0, 14 / _canvasScale());
    for (final l in _zoneLabels.reversed) {
      if (l.fixture case final f? when f.isPath) {
        if (f.hit(local - l.at, 6)) return l;
        continue;
      }
      if (HallWallsPainter.labelRect(l).inflate(pad).contains(local)) return l;
    }
    return null;
  }

  void _wallPointerDown(PointerDownEvent e) {
    _pointers.add(e.pointer);
    if (_pointers.length > 1) {
      // Второй палец — схему двигают и приближают, начатый штрих отменяем.
      _multiTouch = true;
      _stroking = false;
      _wallDownLocal = null;
      if (_dragLabelId != null) {
        setState(() {
          _dragLabelId = null;
          _dragLabelAt = null;
          _dragFixture = null;
          _dragVertex = null;
        });
      }
      if (_preview != null || _stairs.isNotEmpty) {
        setState(() {
          _preview = null;
          _stairs = [];
        });
      }
      return;
    }
    _multiTouch = false;
    _wallDownGlobal = e.position;
    _wallDownLocal = e.localPosition;
    if (_tool != _DrawTool.wall) {
      _dragVertex = _vertexAt(e.localPosition);
      _dragLabelId = _dragVertex != null ? _selectedFixtureId : _labelAt(e.localPosition)?.id;
    }
  }

  void _wallPointerMove(PointerMoveEvent e) {
    final downLocal = _wallDownLocal, downGlobal = _wallDownGlobal;
    if (_multiTouch || downLocal == null || downGlobal == null) return;
    if (_tool != _DrawTool.wall) {
      // Подпись, дверь, лестница едут за пальцем; схема под ними не двигается.
      final label = _labels.where((l) => l.id == _dragLabelId).firstOrNull;
      if (label == null && _tool == _DrawTool.stairs && _fresh[HallFixtureKind.stairs]!.isPath) {
        // Рисуют лестницу: след пальца, повороты — где повернул палец.
        if (_stairs.isEmpty && (e.position - downGlobal).distance < 8) return;
        setState(() {
          _selectedFixtureId = null;
          if (_stairs.isEmpty) _stairs = [downLocal];
          if (_stairs.length < 1200 && (e.localPosition - _stairs.last).distance >= 4) _stairs = [..._stairs, e.localPosition];
        });
        return;
      }
      if (label == null || ((e.position - downGlobal).distance < 8 && _dragLabelAt == null)) return;
      final f = label.fixture;
      // Берут не обязательно за середину — рисунок не должен прыгать под палец.
      final to = f == null ? e.localPosition : label.at + (e.localPosition - downLocal);
      final v = _dragVertex;
      final place = f == null
          ? (at: _labelSnap(to), fixture: null)
          : v != null
              ? (at: label.at, fixture: _moveVertex(label, v, e.localPosition))
              : f.kind == HallFixtureKind.stairs
                  // Шагами сетки от прежнего места: углы остаются на сетке.
                  ? (at: _shiftSnap(label.at, e.localPosition - downLocal), fixture: f)
                  : _placeFixture(f, to);
      setState(() {
        _dragLabelAt = place.at;
        _dragFixture = place.fixture;
        if (f != null) _selectFixture(label);
      });
      return;
    }
    if (!_stroking) {
      if ((e.position - downGlobal).distance < 8) return;
      // Повели пальцем — рисуем стену. Из конца нарисованной — продолжаем
      // её, из другого места — начинаем новую.
      final start = _snapStart(downLocal);
      if (_draft.isNotEmpty && (start - _draft.last).distance > 0.5) unawaited(_finishDraft());
      if (_draft.isEmpty) _draft = [start];
      _stroking = true;
      _selectedWallId = null;
    }
    setState(() => _preview = _snapNext(_draft.last, e.localPosition));
  }

  void _wallPointerUp(PointerUpEvent e) {
    _pointers.remove(e.pointer);
    if (_multiTouch) {
      if (_pointers.isEmpty) _multiTouch = false;
      return;
    }
    final local = _wallDownLocal;
    final tapped = _wallDownGlobal != null && (e.position - _wallDownGlobal!).distance < 8;
    _wallDownLocal = null;
    _wallDownGlobal = null;
    if (_tool != _DrawTool.wall) {
      final id = _dragLabelId, to = _dragLabelAt;
      final label = _labels.where((l) => l.id == id).firstOrNull;
      if (_stairs.isNotEmpty) {
        final l = _stairsLabel(_fs.newHallLabelId());
        setState(() => _stairs = []);
        if (_full(_labels.length, HallLabel.maxCount)) {
          // Сказали почему.
        } else if (l == null) {
          _snack('Проведите пальцем подлиннее — от нижней ступени к верхней');
        } else {
          _putLabel(l);
          setState(() {
            _removed = null;
            _selectedFixtureId = l.id;
          });
        }
      } else if (label != null && to != null) {
        // Перетащили — сохраняем новое место; до ответа базы подпись
        // остаётся там, где её отпустили.
        final moved = label.copyWith(at: to, fixture: _dragFixture);
        // Потянули точку — середина лестницы теперь в другом месте.
        _putLabel(_dragVertex == null ? moved : _onPath(moved, [for (final p in moved.fixture!.path) to + p]));
      } else if (local != null && tapped) {
        final kind = _tool.fixture;
        if (label?.fixture != null) {
          setState(() => _selectFixture(label!));
        } else if (label != null) {
          unawaited(_editLabel(existing: label));
        } else if (kind == null) {
          unawaited(_editLabel(at: _labelSnap(local)));
        } else if (_selectedFixtureId != null) {
          setState(() => _selectedFixtureId = null);
        } else {
          _addFixture(kind, local);
        }
      }
      setState(() {
        _dragLabelId = null;
        _dragLabelAt = null;
        _dragFixture = null;
        _dragVertex = null;
      });
      return;
    }
    if (_stroking) {
      final end = _preview;
      _stroking = false;
      setState(() => _preview = null);
      if (end != null) _addCorner(end);
    } else if (local != null) {
      _wallTap(local);
    }
  }

  void _wallPointerCancel(PointerCancelEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.isEmpty) _multiTouch = false;
    _wallDownLocal = null;
    _stroking = false;
    _dragLabelId = null;
    _dragLabelAt = null;
    _dragFixture = null;
    _dragVertex = null;
    if (_stairs.isNotEmpty) setState(() => _stairs = []);
    if (_preview != null) setState(() => _preview = null);
  }

  /// Мышь: следующая стена тянется за курсором. От пальца «наведение»
  /// тоже приходит — сразу после того, как его убрали, — и подсказка
  /// повисала бы там, где палец оторвался.
  void _wallHover(PointerHoverEvent e) {
    if (_tool != _DrawTool.wall || _draft.isEmpty || e.kind == PointerDeviceKind.touch) return;
    setState(() => _preview = _snapNext(_draft.last, e.localPosition));
  }

  /// «Отменить»: последний угол; если стена уже сохранена — она снова
  /// становится черновиком без последнего отрезка.
  Future<void> _undoWall() async {
    if (_draft.isNotEmpty) {
      setState(() {
        _draft = _draft.sublist(0, _draft.length - 1);
        _preview = null;
      });
      return;
    }
    if (_drawnIds.isEmpty) return;
    final id = _drawnIds.removeLast();
    final wall = _walls.where((w) => w.id == id).firstOrNull;
    setState(() {
      _selectedWallId = null;
      if (wall != null && wall.zone == _zone) {
        _draft = wall.closed ? [...wall.points] : wall.points.sublist(0, wall.points.length - 1);
        if (_draft.length < 2) _draft = [];
      }
    });
    try {
      await _fs.deleteHallWall(id);
    } catch (e) {
      _snack('Не удалось отменить: ${humanError(e, lower: true)}');
    }
  }

  Future<void> _deleteSelectedWall() async {
    final wall = _walls.where((w) => w.id == _selectedWallId).firstOrNull;
    if (wall == null) return;
    setState(() => _selectedWallId = null);
    try {
      await _fs.deleteHallWall(wall.id);
      if (!mounted) return;
      _showRemoved('Стена удалена', () => _fs.saveHallWall(wall.id, wall));
    } catch (e) {
      _snack('Не удалось удалить стену: ${humanError(e, lower: true)}');
    }
  }

  /// Подписи встают на полшага сетки — ровно с углами стен и столами.
  Offset _labelSnap(Offset p) {
    const step = kHallGridStep / 2;
    double snap(double v, double max) => ((v / step).round() * step).clamp(0.0, max).toDouble();
    return Offset(snap(p.dx, kHallCanvas.width), snap(p.dy, kHallCanvas.height));
  }

  // ---------- Двери и лестницы ----------

  void _showRemoved(String text, Future<void> Function() back) {
    if (!mounted) return;
    _removedTimer?.cancel();
    setState(() => _removed = (
          text: text,
          back: () {
            _removedTimer?.cancel();
            setState(() => _removed = null);
            back().catchError((e) => _snack('Не удалось вернуть: ${humanError(e, lower: true)}'));
          }
        ));
    _removedTimer = Timer(const Duration(seconds: 8), () {
      if (mounted) setState(() => _removed = null);
    });
  }

  /// Записать подпись, дверь или лестницу: на схеме — сразу.
  void _putLabel(HallLabel l) {
    setState(() => _labels = [
          for (final x in _labels)
            if (x.id != l.id) x,
          l,
        ]);
    _fs.saveHallLabel(l).catchError((e) => _snack('Не удалось сохранить: ${humanError(e, lower: true)}'));
  }

  /// Выбрать; инструмент — под то, что выбрали.
  void _selectFixture(HallLabel l) {
    _selectedFixtureId = l.id;
    _tool = l.fixture!.kind == HallFixtureKind.door ? _DrawTool.door : _DrawTool.stairs;
  }

  void _addFixture(HallFixtureKind kind, Offset at) {
    if (_full(_labels.length, HallLabel.maxCount)) return;
    var place = _placeFixture(_fresh[kind]!, at);
    if (kind == HallFixtureKind.door && _zoneWalls.isNotEmpty) {
      // Открывается туда, где коснулись; прямо по стене — внутрь помещения.
      var to = at - place.at;
      if (to.distance < 8) {
        to = _zoneWalls.map((w) => w.bounds).reduce((a, b) => a.expandToInclude(b)).center - place.at;
      }
      final a = place.fixture!.angle * math.pi / 180;
      if (to.dx * math.sin(a) - to.dy * math.cos(a) < 0) {
        place = (at: place.at, fixture: place.fixture!.copyWith(angle: place.fixture!.angle + 180));
      }
    }
    final l = HallLabel(id: _fs.newHallLabelId(), zone: _zone, text: kind.title, at: place.at, fixture: place.fixture);
    _putLabel(l);
    setState(() {
      _removed = null;
      _selectedFixtureId = l.id;
    });
  }

  // Рисуемая лестница: за кадр её спрашивают не раз, а след пальца длинный.
  List<Offset> _drawingFor = const [];
  HallLabel? _drawingNow;
  HallLabel? get _drawing {
    if (!identical(_drawingFor, _stairs)) {
      _drawingFor = _stairs;
      _drawingNow = _stairsLabel('draft');
    }
    return _drawingNow;
  }

  /// Место на схеме кончилось — сказать, а не копить без предела.
  bool _full(int count, int max) {
    if (count < max) return false;
    _snack('На схеме уже слишком много. Уберите лишнее и попробуйте ещё раз');
    return true;
  }

  /// След пальца → лестница: лишние точки убраны, повороты остались. «Ровно»
  /// — по сетке и под 45°, без него — как провели, плавно.
  HallLabel? _stairsLabel(String id) {
    if (_stairs.length < 2) return null;
    final f = _fresh[HallFixtureKind.stairs]!;
    final trace = simplifyTrace(_stairs, _straight ? math.max(20.0, f.w * 0.36) : 7);
    final out = <Offset>[_straight ? _labelSnap(trace.first) : trace.first];
    for (final p in trace.skip(1)) {
      final q = _straight ? _snap45(out.last, p) : p;
      if ((q - out.last).distance < (_straight ? 26 : 8)) continue;
      // Тот же ход дальше — не поворот.
      if (_straight && out.length > 1) {
        final a = (out.last - out[out.length - 2]).direction, b = (q - out.last).direction;
        if ((a - b).abs() < 0.01) out.removeLast();
      }
      out.add(q);
    }
    final path = HallFixture.untangled(out.take(HallFixture.maxPathPoints).toList(), f.w);
    var length = 0.0;
    for (var i = 0; i + 1 < path.length; i++) {
      length += (path[i + 1] - path[i]).distance;
    }
    if (length < 50) return null;
    return _onPath(HallLabel(id: id, zone: _zone, text: HallFixtureKind.stairs.title, at: Offset.zero, fixture: f), path);
  }

  /// Лестница по точкам холста: место — середина, точки — от неё.
  HallLabel _onPath(HallLabel l, List<Offset> canvas) {
    var box = Rect.fromPoints(canvas.first, canvas.first);
    for (final p in canvas) {
      box = box.expandToInclude(Rect.fromPoints(p, p));
    }
    final at = Offset(box.center.dx.roundToDouble(), box.center.dy.roundToDouble());
    return l.copyWith(at: at, fixture: l.fixture!.copyWith(angle: 0, mirror: false, path: [for (final p in canvas) p - at]));
  }

  /// Точка от [from] к пальцу: под прямым углом или 45°, длина — по сетке.
  Offset _snap45(Offset from, Offset p) {
    const step = kHallGridStep / 2, k = math.pi / 4;
    final v = p - from, a = (v.direction / k).round() * k;
    final along = v.dx * math.cos(a) + v.dy * math.sin(a);
    // По диагонали шаг сетки длиннее: оба её края попадают в узлы.
    final unit = (a / k).round().isOdd ? step * math.sqrt2 : step;
    final len = math.max(0, (along / unit).round()) * unit;
    double round(double x) => (x * 100).roundToDouble() / 100;
    return Offset(round(from.dx + math.cos(a) * len), round(from.dy + math.sin(a) * len));
  }

  Offset _shiftSnap(Offset from, Offset by) {
    const step = kHallGridStep / 2;
    return Offset((from.dx + (by.dx / step).round() * step).clamp(0.0, kHallCanvas.width).toDouble(),
        (from.dy + (by.dy / step).round() * step).clamp(0.0, kHallCanvas.height).toDouble());
  }

  /// Точка выбранной лестницы под пальцем.
  int? _vertexAt(Offset p) {
    final l = _labels.where((l) => l.id == _selectedFixtureId).firstOrNull, f = l?.fixture;
    if (f == null || !f.isPath) return null;
    int? hit;
    var best = math.max(14.0, 22 / _canvasScale());
    for (final (i, o) in f.path.indexed) {
      final d = (l!.at + o - p).distance;
      if (d < best) {
        best = d;
        hit = i;
      }
    }
    return hit;
  }

  HallFixture _moveVertex(HallLabel l, int i, Offset to) {
    final path = [...l.fixture!.path];
    path[i] = (_straight ? _labelSnap(to) : to) - l.at;
    // Дальше не тянется: длиннее лестница не бывает.
    if (!identical(HallFixture.limited(path), path)) return _dragFixture ?? l.fixture!;
    return l.fixture!.copyWith(path: path);
  }

  /// Куда встанет: лестница — по сетке, дверь — в ближайшую стену, вдоль неё.
  ({Offset at, HallFixture? fixture}) _placeFixture(HallFixture f, Offset p) {
    final grid = (at: _labelSnap(p), fixture: f);
    if (f.kind != HallFixtureKind.door) return grid;
    Offset? best;
    var dir = Offset.zero, dist = math.max(40.0, _magnet * 1.4);
    for (final w in _zoneWalls) {
      final n = w.points.length;
      for (var i = 0; i < (w.closed ? n : n - 1); i++) {
        final a = w.points[i], b = w.points[(i + 1) % n], v = b - a, len = v.distance;
        if (len < 1) continue;
        // Вдоль стены — по полшага сетки от угла, проём не вылезает за край.
        const step = kHallGridStep / 2;
        final edge = math.min(f.len / 2, len / 2);
        final along = ((p - a).dx * v.dx + (p - a).dy * v.dy) / len;
        final t = ((along / step).round() * step).clamp(edge, len - edge).toDouble();
        final at = a + v * (t / len);
        if ((p - at).distance < dist) {
          best = at;
          dir = v;
          dist = (p - at).distance;
        }
      }
    }
    if (best == null) return grid;
    var angle = dir.direction * 180 / math.pi;
    // Дверь осталась открываться в ту же сторону, куда и открывалась.
    if (math.cos((angle - f.angle) * math.pi / 180) < 0) angle += 180;
    return (at: best, fixture: f.copyWith(angle: angle));
  }

  /// [turn] — поменяли сторону: дверь остаётся там же, где стоит.
  void _changeFixture(HallLabel l, HallFixture f, {bool turn = false}) {
    // Следующая — такой же ширины и вида, но нарисуют её заново.
    _fresh[f.kind] = f.isPath ? HallFixture.fresh(f.kind, f.shape).copyWith(w: f.w) : f.copyWith(angle: 0, mirror: false);
    // Проём стал шире — в стене он снова встаёт целиком.
    final place = f.kind == HallFixtureKind.door && !turn ? _placeFixture(f, l.at) : (at: l.at, fixture: f);
    final near = (place.at - l.at).distance <= f.len;
    _putLabel(near ? l.copyWith(at: place.at, fixture: place.fixture) : l.copyWith(fixture: f));
  }

  Future<void> _deleteFixture(HallLabel l) async {
    setState(() {
      _selectedFixtureId = null;
      _labels = [
        for (final x in _labels)
          if (x.id != l.id) x,
      ];
    });
    try {
      await _fs.deleteHallLabel(l.id);
      _showRemoved(l.fixture!.kind == HallFixtureKind.door ? 'Дверь удалена' : 'Лестница удалена', () => _fs.saveHallLabel(l));
    } catch (e) {
      _snack('Не удалось удалить: ${humanError(e, lower: true)}');
    }
  }

  /// Новая подпись в точке [at] или правка [existing] (там же — удалить).
  Future<void> _editLabel({HallLabel? existing, Offset? at}) async {
    if (existing == null && _full(_labels.length, HallLabel.maxCount)) return;
    final kind = existing?.fixture?.kind;
    final ctrl = TextEditingController(text: existing?.caption ?? '');
    String? error;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSt) {
        void save() {
          final text = ctrl.text.trim().replaceAll(RegExp(r'\s+'), ' ');
          if (text.isEmpty && kind == null) return setSt(() => error = 'Введите подпись');
          if (text.length > HallLabel.maxLength) return setSt(() => error = 'Не длиннее ${HallLabel.maxLength} символов');
          Navigator.pop(ctx, text);
        }

        return AlertDialog(
          scrollable: true,
          title: Text(kind == HallFixtureKind.stairs
              ? 'Куда ведёт лестница'
              : kind != null
                  ? 'Подпись у двери'
                  : existing == null
                      ? 'Надпись на схеме'
                      : 'Надпись «${existing.text}»'),
          content: SizedBox(
            width: 380,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                maxLength: HallLabel.maxLength,
                textCapitalization: TextCapitalization.sentences,
                decoration: InputDecoration(
                  labelText: 'Текст',
                  hintText: kind == HallFixtureKind.stairs ? 'Например, 2 этаж' : 'Например, Вход или Курящая зона',
                  errorText: error,
                ),
                onSubmitted: (_) => save(),
              ),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final t in switch (kind) {
                  HallFixtureKind.stairs => const ['2 этаж', 'Терраса', 'Подвал', 'VIP-зал', 'Крыша'],
                  HallFixtureKind.door => const ['Вход', 'Выход', 'Кухня', 'WC', 'Терраса', 'Склад'],
                  null => kHallLabelSuggestions,
                })
                  ActionChip(label: Text(t), onPressed: () => setSt(() => ctrl.text = t)),
              ]),
              const SizedBox(height: 10),
              Text(
                kind == null
                    ? 'Надпись видна на схеме в зале, у гостя в приложении и на сайте. Её можно перетащить пальцем.'
                    : 'Подпись встанет под рисунком. Оставьте пустой — будет без подписи.',
                style: TextStyle(fontSize: 12, color: AppColors.textMuted),
              ),
            ]),
          ),
          actions: [
            if (existing != null && kind == null)
              TextButton(
                onPressed: () => Navigator.pop(ctx, _deleteLabel),
                child: Text('Удалить', style: TextStyle(color: AppColors.danger)),
              ),
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(onPressed: save, child: Text(existing == null ? 'Добавить' : 'Сохранить')),
          ],
        );
      }),
    );
    // ctrl не закрываем: окно ещё исчезает и перерисовывается вместе со схемой.
    if (result == null || !mounted) return;
    try {
      if (result == _deleteLabel && existing != null) {
        await _fs.deleteHallLabel(existing.id);
        _showRemoved('Надпись удалена', () => _fs.saveHallLabel(existing));
      } else if (existing != null) {
        _putLabel(existing.copyWith(text: result.isEmpty && kind != null ? kind.title : result));
      } else {
        await _fs.saveHallLabel(HallLabel(id: _fs.newHallLabelId(), zone: _zone, text: result, at: at ?? Offset.zero));
      }
    } catch (e) {
      _snack('Не удалось сохранить подпись: ${humanError(e, lower: true)}');
    }
  }

  /// Ответ диалога подписи «удалить» — не может совпасть с текстом.
  static const _deleteLabel = '\u0000delete';

  Future<void> _clearZoneWalls() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Убрать всё, что нарисовано в зоне?'),
        content: const Text('Стены, двери, лестницы и надписи исчезнут, столы останутся на местах.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Убрать'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    unawaited(_finishDraft(save: false));
    setState(() {
      _selectedWallId = null;
      _drawnIds.clear();
    });
    try {
      await _fs.moveHallDrawing(_zone, null);
    } catch (e) {
      _snack('Не удалось убрать стены и подписи: ${humanError(e, lower: true)}');
    }
  }

  /// Слой рисования стен поверх схемы: ловит пальцы и мышь, рисует
  /// черновик стены, углы и направляющие.
  Widget _wallOverlay() => MouseRegion(
        cursor: _tool == _DrawTool.label ? SystemMouseCursors.text : SystemMouseCursors.precise,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _wallPointerDown,
          onPointerMove: _wallPointerMove,
          onPointerUp: _wallPointerUp,
          onPointerCancel: _wallPointerCancel,
          onPointerHover: _wallHover,
          child: CustomPaint(
            size: Size.infinite,
            painter: _WallDraftPainter(
              draft: _draft,
              preview: _preview,
              guides: [for (final w in _zoneWalls) ...w.points, ..._draft],
              color: AppColors.accent,
              floor: AppColors.surface,
              handles: [
                for (final l in _zoneLabels)
                  if (l.id == _selectedFixtureId && l.fixture?.isPath == true)
                    for (final p in l.fixture!.path) l.at + p,
              ],
            ),
          ),
        ),
      );

  /// Панель рисования: что рисуем, а ниже — кнопки для выбранного.
  Widget _wallBar() {
    final picked = _zoneLabels.where((l) => l.id == _selectedFixtureId && l.fixture != null).firstOrNull;
    final wall = _selectedWallId != null && _tool == _DrawTool.wall;
    final hint = picked != null
        ? (picked.fixture!.isPath ? 'Тяните точки или всю лестницу' : 'Тащите пальцем, чтобы подвинуть')
        : switch (_tool) {
            _DrawTool.label => 'Коснитесь схемы там, где нужна надпись',
            _DrawTool.door => 'Коснитесь стены там, где дверь',
            _DrawTool.stairs when _fresh[HallFixtureKind.stairs]!.isPath => 'Ведите пальцем снизу вверх, с поворотами',
            _DrawTool.stairs => 'Коснитесь схемы там, где лестница',
            _DrawTool.wall when wall => 'Стена выбрана',
            _DrawTool.wall when _draft.isEmpty => 'Ведите пальцем — будет стена. Двигать схему — двумя',
            _DrawTool.wall when _draft.length >= 3 => 'Коснитесь первой точки, и контур замкнётся',
            _DrawTool.wall => 'Ведите дальше из последней точки',
          };
    final removed = _removed;
    final actions = <Widget>[
      if (_tool == _DrawTool.stairs && _fresh[HallFixtureKind.stairs]!.isPath)
        _act('Ровно', Icons.straighten, () => setState(() => _straight = !_straight),
            on: _straight, tip: 'Повороты под 45° и 90°; выключите — лестница ляжет плавно, как провели'),
      if (_tool == _DrawTool.wall && !wall) ...[
        _act('Ровно', Icons.straighten, () => setState(() => _straight = !_straight),
            on: _straight, tip: 'Стены строго по горизонтали, вертикали или под 45°'),
        _act('Отменить', Icons.undo, _draft.isNotEmpty || _drawnIds.isNotEmpty ? _undoWall : null),
      ],
      if (_draft.length >= 3) _act('Замкнуть', Icons.crop_square, () => _finishDraft(closed: true)),
      if (wall) _act('Удалить стену', Icons.delete_outline, _deleteSelectedWall, danger: true),
      if (!wall && picked == null && _draft.isEmpty && (_zoneWalls.isNotEmpty || _zoneLabels.isNotEmpty))
        _act('Убрать всё', Icons.layers_clear_outlined, _clearZoneWalls),
    ];
    const gap = SizedBox(height: 10);
    return _bar(Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(
          // «Вернуть» — рядом с сообщением: «Готово» не пропадает никогда.
          child: Wrap(spacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Text(removed?.text ?? hint,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 14, height: 1.25, color: removed == null ? AppColors.textMuted : AppColors.textPrimary)),
            if (removed != null)
              TextButton(
                style: TextButton.styleFrom(minimumSize: const Size(48, 48), padding: const EdgeInsets.symmetric(horizontal: 8)),
                onPressed: removed.back,
                child: const Text('Вернуть'),
              ),
          ]),
        ),
        const SizedBox(width: 8),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size(0, 46), padding: const EdgeInsets.symmetric(horizontal: 18)),
          onPressed: picked != null ? () => setState(() => _selectedFixtureId = null) : _exitWallMode,
          icon: const Icon(Icons.check, size: 18),
          label: const Text('Готово'),
        ),
      ]),
      gap,
      if (picked == null)
        _row([
          for (final t in _DrawTool.values)
            _choice(t.title, _tool == t, Icon(t.icon, size: 22), () {
              unawaited(_finishDraft());
              setState(() {
                _tool = t;
                _selectedWallId = null;
              });
            }),
        ]),
      if (picked != null || _tool.fixture != null) ...[
        if (picked == null) gap,
        _shapes(picked),
      ],
      if (picked != null) ...[
        gap,
        _row([
          if (picked.fixture!.isPath)
            _act('Ровно', Icons.straighten, () => setState(() => _straight = !_straight), on: _straight, tip: 'Точки встают по сетке'),
          picked.fixture!.hasWidth ? _size(picked, 'Ширина', wide: true) : _size(picked, 'Размер', wide: false),
        ]),
        if (picked.fixture!.canFlip) ...[
          gap,
          _row([
            _act('В другую сторону', Icons.swap_vert, () => _changeFixture(picked, picked.fixture!.flipped, turn: true), tip: 'Куда распахивается дверь'),
            if (picked.fixture!.canRehang)
              _act('Петли', Icons.swap_horiz, () => _changeFixture(picked, picked.fixture!.rehung), tip: 'Петли у другого косяка'),
          ]),
        ],
        gap,
        _row([
          if (picked.fixture!.kind == HallFixtureKind.stairs)
            _act('Повернуть', Icons.rotate_90_degrees_cw_outlined, () => _changeFixture(picked, picked.fixture!.turned())),
          _act('Подпись', Icons.title, () => _editLabel(existing: picked)),
          _act('Удалить', Icons.delete_outline, () => _deleteFixture(picked), danger: true),
        ]),
      ] else if (actions.isNotEmpty) ...[
        gap,
        _row(actions),
      ],
    ]));
  }

  Widget _row(List<Widget> items) => IntrinsicHeight(
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final (i, w) in items.indexed) ...[
            if (i > 0) const SizedBox(width: 8),
            Expanded(child: w),
          ],
        ]),
      );

  /// Виды двери или лестницы картинками.
  Widget _shapes(HallLabel? picked) {
    final kind = picked?.fixture?.kind ?? _tool.fixture!;
    final now = picked?.fixture ?? _fresh[kind]!;
    return _row([
      for (final (id, title) in kind.shapes)
        _choice(
          title,
          now.shape == id,
          SizedBox(
            height: 34,
            child: HallFixtureThumb(_sample(kind, id), floor: AppColors.surface, wall: AppColors.textMuted),
          ),
          () {
            if (now.shape == id) return;
            var next = HallFixture.fresh(kind, id);
            if (kind == HallFixtureKind.door) next = next.copyWith(angle: now.angle, mirror: now.mirror);
            if (picked != null) return _changeFixture(picked, next);
            setState(() => _fresh[kind] = next);
          },
        ),
    ]);
  }

  /// Образец на кнопке: у лестницы по линии — с поворотом.
  static HallFixture _sample(HallFixtureKind kind, String shape) {
    final f = HallFixture.fresh(kind, shape);
    return f.isPath ? f.copyWith(w: 60, path: const [Offset(-90, 40), Offset(20, 40), Offset(20, -50)]) : f;
  }

  /// Плитка выбора: картинка и название под ней.
  Widget _choice(String title, bool on, Widget picture, VoidCallback onTap) => Semantics(
        button: true,
        selected: on,
        child: Material(
          color: on ? AppColors.wash(AppColors.accent, 0.2) : AppColors.secondary,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: on ? BorderSide(color: AppColors.accent, width: 1.6) : BorderSide.none,
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
              child: Column(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.center, children: [
                IconTheme.merge(data: IconThemeData(color: on ? AppColors.accent : AppColors.textPrimary), child: picture),
                const SizedBox(height: 5),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(title,
                      maxLines: 1,
                      textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.15),
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                ),
              ]),
            ),
          ),
        ),
      );

  /// Кнопка действия: значок и слово в одну строку.
  Widget _act(String title, IconData icon, VoidCallback? onTap, {bool on = false, bool danger = false, String? tip}) => Tooltip(
        message: tip ?? title,
        child: OutlinedButton(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 48),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            foregroundColor: danger ? AppColors.danger : (on ? AppColors.accent : null),
            side: on ? BorderSide(color: AppColors.accent, width: 1.6) : null,
          ),
          onPressed: onTap,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 18),
              const SizedBox(width: 6),
              Text(title),
            ]),
          ),
        ),
      );

  /// «− Длина +»: шаг — четверть плитки стола.
  Widget _size(HallLabel l, String title, {required bool wide}) {
    final f = l.fixture!;
    final value = wide ? f.w : f.len;
    final min = wide ? HallFixture.minW : f.minLen, max = wide ? HallFixture.maxW : f.maxLen;
    Widget step(IconData icon, String tip, double by) {
      final next = (value + by).clamp(min, max).toDouble();
      return IconButton(
        tooltip: tip,
        icon: Icon(icon, size: 20),
        onPressed: next == value ? null : () => _changeFixture(l, (wide ? f.copyWith(w: next) : f.copyWith(len: next)).fitted()),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(color: AppColors.secondary, borderRadius: BorderRadius.circular(24)),
      child: Row(children: [
        step(Icons.remove, '$title: меньше', -HallFixture.lenStep),
        Expanded(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(title, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          ),
        ),
        step(Icons.add, '$title: больше', HallFixture.lenStep),
      ]),
    );
  }

  /// Нижняя панель редактора: инструменты, выбранный стол, рисование стен.
  Widget _bar(Widget child) => SafeArea(
        key: _barKey,
        top: false,
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: RaisedPanel(
              margin: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              padding: const EdgeInsets.all(16),
              radius: 28,
              child: child,
            ),
          ),
        ),
      );

  /// Ничего не выбрано: что можно добавить и коротко — что делать.
  Widget _toolBar() {
    final n = _inZone.length;
    final seats = _inZone.fold<int>(0, (a, t) => a + t.seats);
    // Четыре кнопки в ряд: на узком экране значок встаёт над словом.
    final tall = MediaQuery.sizeOf(context).width < 480;
    Widget face(String label, IconData icon) => FittedBox(
          fit: BoxFit.scaleDown,
          child: tall
              ? Column(mainAxisSize: MainAxisSize.min, children: [Icon(icon, size: 20), const SizedBox(height: 3), Text(label)])
              : Row(mainAxisSize: MainAxisSize.min, children: [Icon(icon, size: 19), const SizedBox(width: 7), Text(label)]),
        );
    final size = Size(0, tall ? 62 : 54);
    Widget tool(String label, IconData icon, String tip, VoidCallback onTap) => Expanded(
          child: Tooltip(
            message: tip,
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                minimumSize: size,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              ),
              onPressed: onTap,
              child: face(label, icon),
            ),
          ),
        );
    return _bar(Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(
          n == 0
              ? 'Здесь пока пусто'
              : '$n ${pluralRu(n, 'стол', 'стола', 'столов')}, ${seatsLabel(seats)}',
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, letterSpacing: -0.3)),
      const SizedBox(height: 2),
      Text(n == 0 ? 'Поставьте первый стол, потом обведите стены' : 'Нажмите на стол, чтобы подвинуть или изменить',
          style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
      const SizedBox(height: 14),
      Row(children: [
        Expanded(
          child: FilledButton(
            style: FilledButton.styleFrom(minimumSize: size, padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6)),
            onPressed: _addTable,
            child: face('Стол', Icons.add),
          ),
        ),
        const SizedBox(width: 8),
        tool('Стены', Icons.architecture, 'Нарисовать стены помещения', _enterWallMode),
        const SizedBox(width: 8),
        tool('Двери', Icons.door_front_door_outlined, 'Дверь, лестница, надпись', () => _enterWallMode(_DrawTool.door)),
        const SizedBox(width: 8),
        tool('Пол', Icons.grid_view_rounded, 'Мрамор или плитка: пять рисунков', () => setState(() => _floorMode = true)),
      ]),
    ]));
  }

  /// Панель выбранного стола: стрелки, поворот, настройки.
  Widget _selectionBar(TableModel t) {
    Widget round(IconData icon, String tip, VoidCallback onTap) => Padding(
          padding: const EdgeInsets.only(right: 6),
          child: IconButton(
            tooltip: tip,
            icon: Icon(icon, size: 21),
            style: IconButton.styleFrom(
              backgroundColor: AppColors.secondary,
              foregroundColor: AppColors.textPrimary,
              minimumSize: const Size(46, 46),
            ),
            onPressed: onTap,
          ),
        );
    Widget move(IconData icon, String tip, VoidCallback onTap, {bool danger = false}) => IconButton(
          tooltip: tip,
          icon: Icon(icon, size: 21),
          padding: EdgeInsets.zero,
          style: IconButton.styleFrom(
            backgroundColor: danger ? AppColors.wash(AppColors.danger, 0.16) : AppColors.secondary,
            foregroundColor: danger ? AppColors.danger : AppColors.textPrimary,
            minimumSize: const Size(0, 48),
            shape: const StadiumBorder(),
          ),
          onPressed: onTap,
        );
    return _bar(Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        SizedBox(width: 62, height: 54, child: _TableThumb(table: t)),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(t.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700, letterSpacing: -0.3)),
            Text(
                [
                  seatsLabel(t.seats),
                  tableShapeLabel(t.shape).toLowerCase(),
                  if (t.isCabin) '${rub(t.hourlyPrice)} в час',
                ].join(', '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
          ]),
        ),
        round(Icons.close, 'Готово', () => setState(() => _selectedId = null)),
      ]),
      const SizedBox(height: 12),
      Row(children: [
        for (final (n, b) in [
          (Icons.arrow_back, 'Влево', () => _nudge(t, -1, 0)),
          (Icons.arrow_forward, 'Вправо', () => _nudge(t, 1, 0)),
          (Icons.arrow_upward, 'Вверх', () => _nudge(t, 0, -1)),
          (Icons.arrow_downward, 'Вниз', () => _nudge(t, 0, 1)),
          if (tableShapeRotates(t.shape)) (Icons.rotate_right, 'Повернуть', () => _rotate(t)),
        ].indexed) ...[
          if (n > 0) const SizedBox(width: 6),
          Expanded(child: move(b.$1, b.$2, b.$3)),
        ],
        const SizedBox(width: 6),
        Expanded(child: move(Icons.delete_outline, 'Удалить стол', () => _deleteTable(t), danger: true)),
      ]),
      const SizedBox(height: 10),
      Row(children: [
        Expanded(
          child: FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 50)),
            onPressed: () => _editTable(t),
            child: const Text('Изменить'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: OutlinedButton(
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 50), padding: const EdgeInsets.symmetric(horizontal: 8)),
            onPressed: () => _copyTable(t),
            child: const FittedBox(fit: BoxFit.scaleDown, child: Text('Такой же рядом')),
          ),
        ),
      ]),
    ]));
  }

  @override
  Widget build(BuildContext context) {
    // «Назад» в режиме стен — выход из рисования (стена сохраняется), у
    // выбранного стола — закрыть его панель, а не весь редактор.
    return PopScope(
      canPop: !_wallMode && !_floorMode && _selectedId == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_wallMode && _selectedFixtureId != null) {
          setState(() => _selectedFixtureId = null);
        } else if (_wallMode) {
          _exitWallMode();
        } else if (_selectedId != null) {
          setState(() => _selectedId = null);
        } else {
          setState(() => _floorMode = false);
        }
      },
      child: _scaffold(context),
    );
  }

  void _measureBar() {
    final box = _barKey.currentContext?.findRenderObject();
    if (!mounted || box is! RenderBox || !box.hasSize) return;
    if ((box.size.height - _barHeight).abs() > 0.5) setState(() => _barHeight = box.size.height);
  }

  Widget _scaffold(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureBar());
    final theme = Theme.of(context);
    // Сообщения — над панелью, а не поверх её кнопок.
    return Theme(
      data: theme.copyWith(
          snackBarTheme: theme.snackBarTheme.copyWith(insetPadding: EdgeInsets.fromLTRB(15, 5, 15, 8 + _barHeight))),
      child: AppBackdrop(
        child: Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
          backgroundColor: Colors.transparent, title: Text(_wallMode ? 'Стены, двери, лестницы' : 'Редактор зала')),
      body: StreamBuilder<List<TableModel>>(
        stream: _stream,
        builder: (context, snap) {
          if (!snap.hasData) return DataWait(snap.error);
          _tables = snap.data!.map((t) {
            final m = _moved[t.id];
            if (m == null) return t;
            // База догнала — локальная поправка больше не нужна.
            if ((t.x - m.x).abs() < 0.001 && (t.y - m.y).abs() < 0.001 && t.rotation == m.rotation) {
              _moved.remove(t.id);
              return t;
            }
            return t.copyWith(x: m.x, y: m.y, rotation: m.rotation);
          }).toList();
          final zones = _allZones;
          final hasNoZone = _tables.any((t) => t.zone.isEmpty) ||
              _walls.any((w) => w.zone.isEmpty) ||
              _labels.any((l) => l.zone.isEmpty);
          final zoneKeys = [...zones, if (hasNoZone || zones.isEmpty) ''];
          // Пока зон нет, все столы — один зал.
          String zoneLabel(String z) => z.isNotEmpty ? z : (zones.isEmpty ? 'Весь зал' : kNoZoneLabel);
          if (!zoneKeys.contains(_zone)) _zone = zoneKeys.first;
          final narrow = MediaQuery.sizeOf(context).width < 600;
          final selected = _selectedId == null ? null : _tables.where((t) => t.id == _selectedId).firstOrNull;

          return Column(
            children: [
              // Зоны — вкладки: «+ Зона» заводит новую (терраса, 2 этаж…),
              // нажатие на выбранную — переименовать.
              SizedBox(
                height: 50,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  children: [
                    for (final z in zoneKeys)
                      Padding(
                        key: _zoneKeys.putIfAbsent(z, GlobalKey.new),
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          showCheckmark: false,
                          avatar: _zone == z ? Icon(Icons.edit_outlined, size: 16, color: _onChip(true)) : null,
                          tooltip: _zone == z ? 'Переименовать зону' : null,
                          label: Text('${zoneLabel(z)}  ${_tables.where((t) => t.zone == z).length}'),
                          selected: _zone == z,
                          onSelected: (_) {
                            if (_zone == z) {
                              _editZone(z);
                              return;
                            }
                            _showZone(z);
                          },
                        ),
                      ),
                    ActionChip(
                      avatar: const Icon(Icons.add, size: 18),
                      label: const Text('Зона'),
                      tooltip: 'Новая зона: терраса, 2 этаж, VIP…',
                      onPressed: () => _editZone(null),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Listener(
                  onPointerDown: (e) => _downAt = e.position,
                  child: KeyedSubtree(
                    key: _viewportKey,
                    child: HallPlanView(
                      canvasKey: _canvasKey,
                      tables: _inZone,
                      walls: _zoneWalls,
                      labels: _zoneLabels,
                      highlightedWallId: _dragLabelId ?? _selectedFixtureId ?? _selectedWallId,
                      panEnabled: !_wallMode,
                      showHint: !_wallMode,
                      transformationController: _transform,
                      frameKey: _zone,
                      fitWidth: true,
                      overlay: _wallMode ? _wallOverlay() : _overlay(),
                      tileBuilder: (t) {
                        // Рисуют стены — столы приглушены и не мешают пальцу.
                        if (_wallMode) {
                          return Opacity(opacity: 0.62, child: TableTile(table: t, editorMode: true));
                        }
                        final tile = TableTile(
                          table: t,
                          editorMode: true,
                          selected: t.id == _selectedId,
                          onTap: () => setState(() => _selectedId = _selectedId == t.id ? null : t.id),
                          onRotate: () => _rotate(t),
                        );
                        final ghost = Opacity(opacity: 0.3, child: TableTile(table: t, editorMode: true));
                        // На узком экране схему двигают пальцем, поэтому стол
                        // берётся долгим нажатием; на планшете — сразу.
                        return narrow
                            ? LongPressDraggable<String>(
                                data: t.id,
                                dragAnchorStrategy: pointerDragAnchorStrategy,
                                feedback: const SizedBox.shrink(),
                                childWhenDragging: ghost,
                                onDragStarted: () => _dragStarted(t),
                                onDragUpdate: (d) => _dragUpdated(d.globalPosition),
                                onDragEnd: (_) => _dragEnded(),
                                child: tile,
                              )
                            : Draggable<String>(
                                data: t.id,
                                dragAnchorStrategy: pointerDragAnchorStrategy,
                                feedback: const SizedBox.shrink(),
                                childWhenDragging: ghost,
                                onDragStarted: () => _dragStarted(t),
                                onDragUpdate: (d) => _dragUpdated(d.globalPosition),
                                onDragEnd: (_) => _dragEnded(),
                                child: tile,
                              );
                      },
                    ),
                  ),
                ),
              ),
              if (_wallMode)
                _wallBar()
              else if (selected != null && selected.zone == _zone)
                _selectionBar(selected)
              else if (_floorMode)
                _floorBar()
              else
                _toolBar(),
            ],
          );
        },
      ),
    )));
  }
}

/// Значок на чипе: выбранный чип в светлой теме графитовый — значок светлый.
Color? _onChip(bool selected) => selected ? AppColors.palette.onChipSelected : null;

/// Стол целиком, уменьшенный под место: так же, как он встанет на схеме.
class _TableThumb extends StatelessWidget {
  final TableModel table;
  const _TableThumb({required this.table});

  @override
  Widget build(BuildContext context) {
    final size = hallTileSize(table);
    return FittedBox(
      child: CustomPaint(
        size: size,
        painter: HallTablePainter(table, const HallTableLook(busy: true)),
        child: SizedBox.fromSize(size: size),
      ),
    );
  }
}

/// Сцена в окне стола: каким он встанет в зал — форма, места, поворот.
class _TableStage extends StatelessWidget {
  final TableModel table;
  final VoidCallback? onRotate;
  const _TableStage({required this.table, this.onRotate});

  @override
  Widget build(BuildContext context) => Container(
        height: 168,
        width: double.infinity,
        decoration: BoxDecoration(color: AppColors.background, borderRadius: BorderRadius.circular(24)),
        child: Stack(children: [
          Positioned.fill(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: FittedBox(fit: BoxFit.scaleDown, child: TableTile(table: table, editorMode: true)),
            ),
          ),
          if (onRotate != null)
            Positioned(
              right: 8,
              bottom: 8,
              child: IconButton(
                tooltip: 'Повернуть',
                icon: const Icon(Icons.rotate_right),
                style: IconButton.styleFrom(
                  backgroundColor: AppColors.secondary,
                  foregroundColor: AppColors.textPrimary,
                  minimumSize: const Size(46, 46),
                ),
                onPressed: onRotate,
              ),
            ),
        ]),
      );
}

/// Форма стола на выбор — картинкой, а не значком.
class _ShapeTile extends StatelessWidget {
  final String shape;
  final bool selected;
  final VoidCallback onTap;
  const _ShapeTile({required this.shape, required this.selected, required this.onTap});

  static const _seats = {'long': 6, 'oval': 6, 'bar': 6, 'circle': 4, 'corner': 6};

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        child: Material(
          color: selected ? AppColors.palette.chipSelected : AppColors.secondary,
          borderRadius: BorderRadius.circular(18),
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 10, 6, 8),
              child: Column(children: [
                SizedBox(
                  height: 38,
                  child: _TableThumb(table: TableModel(id: '', name: '', x: 0, y: 0, shape: shape, seats: _seats[shape] ?? 4)),
                ),
                const SizedBox(height: 6),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(shape == 'bar' ? 'Стойка' : tableShapeLabel(shape),
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: selected ? AppColors.palette.onChipSelected : AppColors.textPrimary)),
                ),
              ]),
            ),
          ),
        ),
      );
}

class _TableForm {
  final String name;
  final int seats;
  final String shape;
  final int rotation;
  final int maxOpenSessions;
  final String zone;
  final bool delete;

  /// Цена часа кабинки (SaaS); 0 — обычный стол.
  final double hourlyPrice;

  const _TableForm({
    required this.name,
    required this.seats,
    required this.shape,
    required this.rotation,
    required this.maxOpenSessions,
    required this.zone,
    this.hourlyPrice = 0,
  }) : delete = false;

  const _TableForm.delete()
      : name = '',
        seats = 0,
        shape = '',
        rotation = 0,
        maxOpenSessions = 0,
        zone = '',
        hourlyPrice = 0,
        delete = true;
}

/// Черновик стены в редакторе: нарисованные отрезки, следующий отрезок за
/// пальцем, точки углов (первая — крупнее, в неё замыкают контур) и
/// пунктирные направляющие, когда угол встаёт вровень с другим углом.
class _WallDraftPainter extends CustomPainter {
  final List<Offset> draft;
  final Offset? preview;
  final List<Offset> guides;
  final Color color;
  final Color floor;

  /// Точки выбранной лестницы — за них тянут.
  final List<Offset> handles;

  _WallDraftPainter({
    required this.draft,
    required this.preview,
    required this.guides,
    required this.color,
    required this.floor,
    this.handles = const [],
  });

  void _dashed(Canvas canvas, Offset a, Offset b, Paint paint) {
    const dash = 9.0, gap = 7.0;
    final total = (b - a).distance;
    if (total < 1) return;
    final dir = (b - a) / total;
    for (var d = 0.0; d < total; d += dash + gap) {
      canvas.drawLine(a + dir * d, a + dir * math.min(d + dash, total), paint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    for (final c in handles) {
      canvas.drawCircle(c + const Offset(0, 2), 10, Paint()..color = Colors.black.withValues(alpha: 0.35));
      canvas.drawCircle(c, 9, Paint()..color = Colors.white);
      canvas.drawCircle(c, 6, Paint()..color = color);
    }
    final p = preview;
    if (p != null) {
      // Направляющие: угол вровень с другим углом по вертикали или
      // горизонтали — видно, что стены встанут ровно.
      final guide = Paint()
        ..color = color.withValues(alpha: 0.55)
        ..strokeWidth = 1.6;
      var vertical = false, horizontal = false;
      for (final c in guides) {
        if (c == p || (draft.isNotEmpty && c == draft.last)) continue;
        if (!vertical && (c.dx - p.dx).abs() < 0.5) {
          _dashed(canvas, c, p, guide);
          vertical = true;
        }
        if (!horizontal && (c.dy - p.dy).abs() < 0.5) {
          _dashed(canvas, c, p, guide);
          horizontal = true;
        }
      }
    }
    if (draft.length >= 2) {
      HallWallsPainter(
        walls: [HallWall(id: 'draft', zone: '', points: draft)],
        line: color,
        floor: floor,
        shadow: false,
      ).paint(canvas, size);
    }
    if (p != null && draft.isNotEmpty && p != draft.last) {
      canvas.drawLine(
        draft.last,
        p,
        Paint()
          ..color = color.withValues(alpha: 0.5)
          ..strokeWidth = kHallWallWidth
          ..strokeCap = StrokeCap.square,
      );
    }
    if (draft.length >= 3) {
      // Первая точка: сюда — и контур замкнётся.
      canvas.drawCircle(draft.first, 18, Paint()..color = color.withValues(alpha: 0.2));
      canvas.drawCircle(
        draft.first,
        18,
        Paint()
          ..color = color.withValues(alpha: 0.7)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
    final ring = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;
    for (final c in draft) {
      canvas.drawCircle(c, 7, Paint()..color = Colors.white);
      canvas.drawCircle(c, 7, ring);
    }
    if (draft.isNotEmpty) canvas.drawCircle(draft.last, 4, Paint()..color = color);
    if (p != null) {
      canvas.drawCircle(p, 9, Paint()..color = color.withValues(alpha: 0.35));
      canvas.drawCircle(p, 5, Paint()..color = Colors.white);
    }
  }

  @override
  bool shouldRepaint(covariant _WallDraftPainter old) =>
      old.preview != preview || !listEquals(old.handles, handles) || !listEquals(old.draft, draft) || old.color != color || old.guides.length != guides.length;
}

/// Инструмент режима рисования.
enum _DrawTool {
  wall('Стена', Icons.architecture),
  door('Дверь', Icons.door_front_door_outlined, HallFixtureKind.door),
  stairs('Лестница', Icons.stairs_outlined, HallFixtureKind.stairs),
  label('Надпись', Icons.title);

  const _DrawTool(this.title, this.icon, [this.fixture]);
  final String title;
  final IconData icon;
  final HallFixtureKind? fixture;
}
