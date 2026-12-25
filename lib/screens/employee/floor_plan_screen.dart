import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/client_models.dart';
import '../../models/employee.dart';
import '../../models/reservation_model.dart';
import '../../models/session_model.dart';
import '../../models/table_model.dart';
import '../../services/ai/ai_agents.dart';
import '../../services/firestore_service.dart';
import '../../services/guest_link_service.dart';
import '../../services/reservation_service.dart';
import '../../services/venue_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/hall_layout.dart';
import '../../widgets/incoming_call_banner.dart';
import '../../widgets/ai_assistant_sheet.dart';
import '../../widgets/plan_upsell.dart';
import '../../widgets/employee_drawer.dart';
import '../../build_info.dart';
import '../../services/app_scope.dart';
import '../../widgets/guest_requests_banner.dart';
import '../../widgets/lease_warning_banner.dart';
import '../../widgets/shift_age_banner.dart';
import '../../widgets/hall_drawing_builder.dart';
import '../../widgets/hall_plan_view.dart';
import '../../widgets/offline_banner.dart';
import '../../widgets/table_checks_sheet.dart';
import '../../widgets/table_tile.dart';
import '../../widgets/takeaway_sheet.dart';
import 'table_detail_screen.dart';
import '../../widgets/data_wait.dart';

/// Какие столы показывать.
enum _HallFilter { all, free, busy, ending, reserved }

/// Зал для сотрудника: сводка по столам, фильтры, зоны и два вида —
/// «Схема» (как расставил администратор, открывается по умолчанию) и
/// «Список». На схеме список столов спрятан: на телефоне он выезжает
/// шторкой снизу, на широком экране — панелью справа.
///
/// Сверху — полоса обращений гостей (вызовы и заказы из приложения гостя).
class FloorPlanScreen extends StatefulWidget {
  final Employee employee;
  const FloorPlanScreen({super.key, required this.employee});

  @override
  State<FloorPlanScreen> createState() => _FloorPlanScreenState();
}

class _FloorPlanScreenState extends State<FloorPlanScreen> {
  static const _viewKey = 'hall_view_mode_v1';
  bool _listOpen = false;
  double _sheetDrag = 0; // насколько шторку утянули вниз пальцем
  final _fs = FirestoreService();

  // Стримы создаются один раз: StreamBuilder сравнивает стримы по ссылке, и
  // стрим, созданный прямо в build, переподписывался бы на каждый кадр.
  late final Stream<List<TableModel>> _tables = _fs.tablesStream();
  late final Stream<List<WaiterCall>> _calls = GuestLinkService().openCallsStream();
  // Окно броней считается от момента подписки, а зал открыт всю смену —
  // подписку сдвигаем раз в полчаса (см. таймер в initState), иначе к
  // вечеру новые брони на плитках не появлялись бы.
  Stream<List<ReservationModel>> _reservations = ReservationService().upcomingStream(hours: 3);
  DateTime _reservationsFrom = DateTime.now();

  bool? _planMode; // null — ещё не прочитали настройку
  _HallFilter _filter = _HallFilter.all;
  String? _zone; // null — все зоны
  DateTime _now = DateTime.now();
  Timer? _minute;

  @override
  void initState() {
    super.initState();
    _loadViewMode();
    // Сводка («скоро освободятся», брони) зависит от времени — пересчёт раз
    // в полминуты; секундные таймеры на плитках идут сами.
    _minute = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!mounted) return;
      setState(() {
        _now = DateTime.now();
        if (_now.difference(_reservationsFrom) >= const Duration(minutes: 30)) {
          _reservationsFrom = _now;
          _reservations = ReservationService().upcomingStream(hours: 3);
        }
      });
    });
  }

  @override
  void dispose() {
    _minute?.cancel();
    super.dispose();
  }

  Future<void> _loadViewMode() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getString(_viewKey);
      if (mounted && v != null) setState(() => _planMode = v == 'plan');
    } catch (_) {}
  }

  void _setListOpen(bool open) => setState(() {
        _listOpen = open;
        _sheetDrag = 0;
      });

  Future<void> _setPlanMode(bool plan) async {
    setState(() => _planMode = plan);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_viewKey, plan ? 'plan' : 'grid');
    } catch (_) {}
  }

  /// Один чек — сразу открываем его. Несколько — спрашиваем, какой: раньше
  /// всегда открывался первый, и до нужного гостя приходилось листать.
  Future<void> _openTable(TableModel t) async {
    String? sessionId = t.activeSessionIds.length == 1 ? t.activeSessionIds.first : null;
    if (t.activeSessionIds.length > 1) {
      final choice = await TableChecksSheet.show(context, table: t);
      if (choice == null || !mounted) return;
      sessionId = choice == TableChecksSheet.newCheck ? null : choice;
    }
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => TableDetailScreen(table: t, employee: widget.employee, sessionId: sessionId),
    ));
  }

  bool _matches(TableState s) {
    switch (_filter) {
      case _HallFilter.all:
        return true;
      case _HallFilter.free:
        return s == TableState.free || s == TableState.reserved;
      case _HallFilter.busy:
        return s.isBusy;
      case _HallFilter.ending:
        return s == TableState.ending || s == TableState.overdue;
      case _HallFilter.reserved:
        return s == TableState.reserved;
    }
  }

  // Зал — корневой экран кассы: под ним только заставка запуска, и
  // системная «Назад» уводила на пустой экран с логотипом.
  @override
  Widget build(BuildContext context) => PopScope(canPop: false, child: _page(context));

  Widget _page(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Зал'),
            Text(widget.employee.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12.5, color: AppColors.textMuted, fontWeight: FontWeight.w400)),
          ],
        ),
        actions: [
          // Модуль включают в профиле заведения — кнопка появляется и
          // пропадает сразу, без перезапуска кассы.
          ValueListenableBuilder(
            valueListenable: VenueService.instance.notifier,
            builder: (context, venue, _) =>
                venue.deliveryEnabled ? TakeawayButton(employee: widget.employee) : const SizedBox.shrink(),
          ),
          LayoutBuilder(builder: (context, _) {
            final plan = _planMode ?? true;
            return IconButton(
              tooltip: plan ? 'Показать списком' : 'Показать схемой',
              icon: Icon(plan ? Icons.grid_view_rounded : Icons.map_outlined),
              onPressed: () => _setPlanMode(!plan),
            );
          }),
          IconButton(
            tooltip: 'Ассистент зала',
            icon: const Icon(Icons.auto_awesome),
            onPressed: () => openAiOrUpsell(context, () => AiAssistantSheet.show(
              context,
              agent: AiAgents.hall,
              // Данные зала кладём в промпт заранее: иначе ассистент
              // отвечает «данных нет», если шлюз не умеет инструменты.
              asyncContextBuilder: AiService.instance.hallContext,
              quickPrompts: [
                'Какие столы освободятся через час?',
                'Куда посадить компанию из шести человек?',
                'Что заканчивается на складе?',
                // Кальянная: микс из того, что на полке, — без ИИ.
                if (kSaasMode && VenueService.instance.cached.terms.isHookah) 'Подбери микс: кислое и свежее',
              ],
            )),
          ),
        ],
      ),
      drawer: EmployeeDrawer(employee: widget.employee),
      body: Column(
        children: [
          if (kSaasMode) const ShiftAgeBanner(),
          if (kSaasMode) const LeaseWarningBanner(),
          if (kSaasMode) IncomingCallBanner(employee: widget.employee),
          GuestRequestsBanner(
            employee: widget.employee,
            onOpenTable: (tableId, sessionId) async {
              final table = await _fs.tableStream(tableId).first;
              if (table == null || !context.mounted) return;
              Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => TableDetailScreen(
                  table: table,
                  employee: widget.employee,
                  sessionId: sessionId.isEmpty ? null : sessionId,
                ),
              ));
            },
          ),
          Expanded(
            child: StreamBuilder<List<TableModel>>(
              stream: _tables,
              builder: (context, snap) {
                if (snap.hasError) {
                  return _message(Icons.cloud_off_outlined, 'Не удалось загрузить зал',
                      'Проверьте интернет — столы появятся, как только связь вернётся.');
                }
                if (!snap.hasData) return DataWait(snap.error);
                final tables = snap.data!;
                if (tables.isEmpty) {
                  return _message(Icons.table_restaurant_outlined, 'Столов пока нет',
                      'Администратор добавляет их в «Карта зала» — там же расставляет по схеме.');
                }
                return StreamBuilder<List<WaiterCall>>(
                  stream: _calls,
                  builder: (context, callsSnap) => StreamBuilder<List<ReservationModel>>(
                    stream: _reservations,
                    builder: (context, resSnap) => _hall(
                      tables,
                      callTables: {for (final c in callsSnap.data ?? const <WaiterCall>[]) c.tableId},
                      reservations: nextReservationsByTable(resSnap.data ?? const [], now: _now),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _hall(List<TableModel> all, {required Set<String> callTables, required Map<String, ReservationModel> reservations}) {
    final plan = _planMode ?? true;
    final zones = hallZones(all);
    final hasNoZone = zones.isNotEmpty && all.any((t) => t.zone.isEmpty);
    final zoneKeys = [...zones, if (hasNoZone) ''];
    // Выбранная зона пропала (переименовали) — показываем все.
    var zone = _zone != null && zoneKeys.contains(_zone) ? _zone : null;
    // На схеме у каждой зоны своя раскладка — «все сразу» наложились бы.
    if (plan && zone == null && zoneKeys.isNotEmpty) zone = zoneKeys.first;
    final inZone = zone == null ? all : all.where((t) => t.zone == zone).toList();

    TableState stateOf(TableModel t) => tableStateOf(t, now: _now, reservation: reservations[t.id]);
    final states = {for (final t in inZone) t.id: stateOf(t)};
    int count(bool Function(TableState) f) => states.values.where(f).length;

    final chips = <Widget>[
      _filterChip(_HallFilter.all, 'Все', inZone.length, AppColors.textMuted),
      _filterChip(_HallFilter.free, 'Свободны', count((s) => s == TableState.free || s == TableState.reserved),
          TableStateColors.free),
      _filterChip(_HallFilter.busy, 'Заняты', count((s) => s.isBusy), TableStateColors.occupied),
      if (count((s) => s == TableState.ending || s == TableState.overdue) > 0 || _filter == _HallFilter.ending)
        _filterChip(_HallFilter.ending, 'Скоро освободятся',
            count((s) => s == TableState.ending || s == TableState.overdue), TableStateColors.ending),
      if (count((s) => s == TableState.reserved) > 0 || _filter == _HallFilter.reserved)
        _filterChip(_HallFilter.reserved, 'Бронь', count((s) => s == TableState.reserved), TableStateColors.reserved),
    ];

    final free = count((s) => s == TableState.free || s == TableState.reserved);

    return Column(
      children: [
        const OfflineBanner(),
        if (zoneKeys.isNotEmpty)
          SizedBox(
            height: 48,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              children: [
                if (!plan) _zoneChip(null, 'Все зоны', zone),
                for (final z in zoneKeys) _zoneChip(z, z.isEmpty ? kNoZoneLabel : z, zone),
              ],
            ),
          ),
        // Моноблок, большой планшет (SaaS): фильтры, «Свободно …» и список
        // столов — одной строкой, вся остальная высота — схеме зала.
        if (plan && _listButtonInRow(context))
          SizedBox(
            height: 56,
            child: Row(children: [
              Expanded(
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                  children: chips,
                ),
              ),
              Text(
                free == 0 ? 'Свободных столов нет' : 'Свободно $free из ${inZone.length}',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
              ),
              const SizedBox(width: 12),
              _listButton(inZone.length, open: _listOpen),
              const SizedBox(width: 12),
            ]),
          )
        else ...[
        SizedBox(
          height: 52,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            children: chips,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              free == 0 ? 'Свободных столов нет' : 'Свободно $free из ${inZone.length}',
              style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
            ),
          ),
        ),
        ],
        // «Схема»: карта на весь экран, список тех же столов — по кнопке
        // (шторка снизу на телефоне, панель справа на широком экране):
        // видно расстановку, и до стола дотянуться одним касанием.
        if (plan)
          Expanded(child: _planWithList(inZone, zone ?? '', states, callTables, reservations))
        else
          Expanded(child: _grid(inZone, states, callTables, reservations, showZone: zone == null && zones.isNotEmpty)),
      ],
    );
  }

  /// Плитка стола на схеме.
  Widget _tile(TableModel t, Map<String, TableState> states, Set<String> calls,
          Map<String, ReservationModel> reservations) =>
      _SessionBuilder(
        table: t,
        builder: (s) => TableTile(
          table: t,
          plannedEnd: s?.plannedEnd,
          startTime: s?.startTime,
          guestTag: s?.guestTag,
          billTotal: s?.totalWithDiscount,
          checkCount: t.activeSessionIds.length,
          reservation: reservations[t.id],
          hasCall: calls.contains(t.id),
          dimmed: !_matches(states[t.id]!),
          onTap: () => _openTable(t),
        ),
      );

  /// Карточка стола в списке (как в виде «Список»).
  Widget _card(TableModel t, Set<String> calls, Map<String, ReservationModel> reservations) => _SessionBuilder(
        key: ValueKey(t.id),
        table: t,
        builder: (s) => TableCard(
          table: t,
          plannedEnd: s?.plannedEnd,
          startTime: s?.startTime,
          guestTag: s?.guestTag,
          billTotal: s?.totalWithDiscount,
          checkCount: t.activeSessionIds.length,
          reservation: reservations[t.id],
          hasCall: calls.contains(t.id),
          onTap: () => _openTable(t),
        ),
      );

  /// Сетка карточек столов: высота карточки растёт вместе с системным
  /// шрифтом (три строки текста), иначе при «крупном шрифте» низ обрезался.
  SliverGridDelegate _cardGridOf(BuildContext context) => SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 240,
        mainAxisExtent: context.scaledExtent(116, textPart: 56),
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
      );

  /// Кнопка списка — в строке фильтров (SaaS, планшет и моноблок), а не
  /// поверх схемы.
  static bool _listButtonInRow(BuildContext context) => kSaasMode && MediaQuery.sizeOf(context).width >= 720;

  /// Карта и список столов к ней. Ширина от 1000 — панель справа, иначе —
  /// шторка снизу поверх карты. Обе живые: столы обновляются, пока открыты.
  Widget _planWithList(List<TableModel> tables, String zone, Map<String, TableState> states, Set<String> calls,
      Map<String, ReservationModel> reservations) {
    final map = _plan(tables, zone, states, calls, reservations);
    Widget list() => _grid(tables, states, calls, reservations, showZone: false);
    return LayoutBuilder(builder: (context, box) {
      final bottomInset = MediaQuery.paddingOf(context).bottom;
      if (box.maxWidth >= 1000) {
        const panel = 380.0;
        return Row(
          children: [
            Expanded(
              child: Stack(children: [
                Positioned.fill(child: map),
                // SaaS: кнопка — в строке фильтров, поверх схемы она закрывала столы.
                if (!_listButtonInRow(context)) Positioned(
                  left: 0,
                  right: 0,
                  bottom: 18 + bottomInset,
                  child: Center(child: _listButton(tables.length, open: _listOpen)),
                ),
              ]),
            ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 280),
              curve: Curves.easeOutCubic,
              width: _listOpen ? panel : 0,
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.centerLeft,
                  minWidth: panel,
                  maxWidth: panel,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(0, 4, 8, 8),
                    child: _listPanel(tables.length, list(), radius: BorderRadius.circular(22)),
                  ),
                ),
              ),
            ),
          ],
        );
      }
      final sheet = (box.maxHeight * 0.62).clamp(260.0, box.maxHeight - 40).toDouble();
      final shown = _listOpen ? (sheet - _sheetDrag).clamp(0.0, sheet).toDouble() : 0.0;
      return Stack(
        children: [
          Positioned.fill(child: map),
          // Затемнение под шторкой: касание по карте закрывает список.
          IgnorePointer(
            ignoring: !_listOpen,
            child: GestureDetector(
              onTap: () => _setListOpen(false),
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 240),
                opacity: _listOpen ? (shown / sheet) : 0,
                child: Container(color: Colors.black.withValues(alpha: 0.28)),
              ),
            ),
          ),
          AnimatedPositioned(
            duration: _sheetDrag == 0 ? const Duration(milliseconds: 300) : Duration.zero,
            curve: Curves.easeOutCubic,
            left: 0,
            right: 0,
            height: sheet,
            bottom: shown - sheet,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onVerticalDragUpdate: (d) => setState(() => _sheetDrag = (_sheetDrag + d.delta.dy).clamp(0.0, sheet)),
              onVerticalDragEnd: (d) {
                final close = _sheetDrag > sheet * 0.25 || (d.primaryVelocity ?? 0) > 700;
                _setListOpen(!close);
              },
              child: _listPanel(tables.length, list(),
                  radius: const BorderRadius.vertical(top: Radius.circular(24)), handle: true, bottomInset: bottomInset),
            ),
          ),
          if (!_listButtonInRow(context)) Positioned(
            left: 0,
            right: 0,
            bottom: 16 + bottomInset,
            child: IgnorePointer(
              ignoring: _listOpen,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 200),
                opacity: _listOpen ? 0 : 1,
                child: Center(child: _listButton(tables.length, open: false)),
              ),
            ),
          ),
        ],
      );
    });
  }

  /// Кнопка поверх карты: открыть или спрятать список столов.
  ///
  /// В светлой теме — графитовая «пилюля» с белым текстом: белая кнопка на
  /// белой схеме терялась.
  Widget _listButton(int count, {required bool open}) {
    final light = AppColors.isLight;
    return Material(
        color: light ? AppColors.primary : AppColors.surfaceElevated,
        elevation: 6,
        shadowColor: light ? const Color(0x80282420) : Colors.black.withValues(alpha: 0.35),
        shape: StadiumBorder(side: BorderSide(color: light ? AppColors.primary : AppColors.border)),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: () => _setListOpen(!open),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 11, 20, 11),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(open ? Icons.close_rounded : Icons.view_list_rounded,
                    size: 20, color: light ? AppColors.onAccent : AppColors.primary),
                const SizedBox(width: 8),
                Text(
                  open ? 'Скрыть список' : 'Показать список · $count',
                  style: TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w600, color: light ? AppColors.onAccent : AppColors.textPrimary),
                ),
              ],
            ),
          ),
        ),
      );
  }

  /// Шторка или панель со списком столов: заголовок и сетка карточек.
  Widget _listPanel(int count, Widget list, {required BorderRadius radius, bool handle = false, double bottomInset = 0}) =>
      Material(
        color: AppColors.surfaceElevated,
        elevation: handle ? 12 : 0,
        shadowColor: Colors.black.withValues(alpha: 0.4),
        shape: RoundedRectangleBorder(borderRadius: radius, side: BorderSide(color: AppColors.border)),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            if (handle)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2)),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 6, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Text('Столы · $count',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
                  ),
                  IconButton(
                    tooltip: 'Скрыть список',
                    icon: Icon(Icons.close_rounded, color: AppColors.textMuted),
                    onPressed: () => _setListOpen(false),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Padding(padding: EdgeInsets.only(bottom: bottomInset), child: list),
            ),
          ],
        ),
      );

  /// Схема в рамке: скруглённая «площадка» зала.
  Widget _mapFrame(Widget map) => DecoratedBox(
        decoration: BoxDecoration(
          color: AppColors.isLight ? AppColors.palette.hallFloor : AppColors.surface.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: AppColors.border),
        ),
        child: ClipRRect(borderRadius: BorderRadius.circular(21), child: map),
      );

  /// Вид «Схема»: часть зала со столами, её можно двигать и приближать;
  /// под ней — список тех же столов.
  Widget _plan(List<TableModel> tables, String zone, Map<String, TableState> states, Set<String> calls,
      Map<String, ReservationModel> reservations) {
    // Стены и подписи зоны — как нарисовал администратор в редакторе зала.
    final map = HallDrawingBuilder(
      zone: zone,
      builder: (context, walls, labels) => HallPlanView(
        tables: tables,
        walls: walls,
        labels: labels,
        fitToTables: true,
        showHint: false,
        // Зона — «сцена» схемы: другая зона подгоняется заново, а обновление
        // столов той же зоны не сбрасывает то, как схему подвинули (SaaS).
        frameKey: kSaasMode ? 'zone:$zone' : null,
        lockId: kSaasMode ? '${AppScope.tenantId ?? ''}/$zone' : null,
        tileBuilder: (t) => _tile(t, states, calls, reservations),
      ),
    );
    return Padding(padding: const EdgeInsets.fromLTRB(8, 4, 8, 8), child: _mapFrame(map));
  }

  Widget _grid(List<TableModel> tables, Map<String, TableState> states, Set<String> calls,
      Map<String, ReservationModel> reservations,
      {required bool showZone}) {
    final shown = tables.where((t) => _matches(states[t.id]!)).toList()
      ..sort((a, b) {
        // Сначала столы, где гость зовёт, дальше — по номеру.
        final c = (calls.contains(b.id) ? 1 : 0) - (calls.contains(a.id) ? 1 : 0);
        return c != 0 ? c : compareTables(a, b);
      });
    if (shown.isEmpty) {
      return _message(Icons.filter_alt_off_outlined, 'Таких столов сейчас нет', 'Выберите другой фильтр сверху.');
    }
    Widget card(TableModel t) => _card(t, calls, reservations);
    final grid = _cardGridOf(context);
    // «Все зоны» — столы по зонам с заголовками, а не подписью на каждой
    // карточке (на телефоне она всё равно обрезалась).
    final sections = <String, List<TableModel>>{};
    if (showZone) {
      final order = hallZones(tables);
      for (final z in [...order, '']) {
        final list = shown.where((t) => t.zone == z).toList();
        if (list.isNotEmpty) sections[z] = list;
      }
    } else {
      sections[''] = shown;
    }
    return CustomScrollView(
      slivers: [
        for (final e in sections.entries) ...[
          if (showZone)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              sliver: SliverToBoxAdapter(
                child: Text(
                  '${e.key.isEmpty ? kNoZoneLabel : e.key} · ${e.value.length}',
                  style: TextStyle(fontWeight: FontWeight.w700, color: AppColors.textMuted, letterSpacing: 0.2),
                ),
              ),
            ),
          SliverPadding(
            padding: EdgeInsets.fromLTRB(12, showZone ? 0 : 6, 12, 8),
            sliver: SliverGrid(
              gridDelegate: grid,
              delegate: SliverChildBuilderDelegate((context, i) => card(e.value[i]), childCount: e.value.length),
            ),
          ),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: 16)),
      ],
    );
  }

  Widget _filterChip(_HallFilter f, String label, int n, Color color) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: ChoiceChip(
          showCheckmark: false,
          avatar: f == _HallFilter.all
              ? null
              // На графитовом выбранном чипе точка светлее — иначе не видна.
              : Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                      color: AppColors.isLight && _filter == f ? Color.lerp(color, Colors.white, 0.5) : color,
                      shape: BoxShape.circle)),
          label: Text('$label  $n'),
          selected: _filter == f,
          onSelected: (_) => setState(() => _filter = _filter == f ? _HallFilter.all : f),
        ),
      );

  Widget _zoneChip(String? z, String label, String? selected) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: ChoiceChip(
          label: Text(label),
          selected: selected == z,
          onSelected: (_) => setState(() => _zone = z),
        ),
      );

  Widget _message(IconData icon, String title, String text) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 44, color: AppColors.textMuted),
            const SizedBox(height: 12),
            Text(title, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text(text, textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
          ]),
        ),
      );
}

/// Подписывается на первый открытый чек стола — для таймера, подписи и
/// суммы на плитке.
///
/// Стрим чека кэшируется и пересоздаётся ТОЛЬКО при смене id чека:
/// StreamBuilder сравнивает стримы по ссылке, и стрим, созданный прямо в
/// build, на каждое изменение любого стола отписывался и подписывался
/// заново — лишний трафик к Firestore и мигание таймеров.
class _SessionBuilder extends StatefulWidget {
  final TableModel table;
  final Widget Function(SessionModel? session) builder;
  const _SessionBuilder({super.key, required this.table, required this.builder});

  @override
  State<_SessionBuilder> createState() => _SessionBuilderState();
}

class _SessionBuilderState extends State<_SessionBuilder> {
  static final _fs = FirestoreService();
  String? _sessionId;
  Stream<SessionModel?>? _stream;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant _SessionBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final id = widget.table.activeSessionIds.isEmpty ? null : widget.table.activeSessionIds.first;
    if (id == _sessionId) return;
    _sessionId = id;
    _stream = id == null ? null : _fs.sessionStream(id);
  }

  @override
  Widget build(BuildContext context) {
    final stream = _stream;
    if (stream == null) return widget.builder(null);
    return StreamBuilder<SessionModel?>(
      stream: stream,
      builder: (context, snap) => widget.builder(snap.data),
    );
  }
}
