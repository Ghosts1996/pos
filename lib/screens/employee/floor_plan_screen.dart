import 'dart:math' as math;
import 'dart:async';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/client_models.dart';
import '../../models/employee.dart';
import '../../models/reservation_model.dart';
import '../../models/session_model.dart';
import '../../models/table_model.dart';
import '../../models/menu_models.dart';
import '../../services/ai/ai_agents.dart';
import '../../services/firestore_service.dart';
import '../../services/guest_link_service.dart';
import '../../services/reservation_service.dart';
import '../../services/venue_service.dart';
import '../../theme/app_colors.dart';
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
import '../../widgets/app_backdrop.dart';
import '../../widgets/hall_panel.dart';
import '../../widgets/table_checks_sheet.dart';
import '../../widgets/table_tile.dart';
import '../../widgets/takeaway_sheet.dart';
import 'table_detail_screen.dart';
import '../../widgets/data_wait.dart';

/// Какие столы показывать.
enum _HallFilter { all, free, busy, ending, reserved }

/// Зал для сотрудника: схема (как расставил администратор) или список.
///
/// На схеме нажали стол — под ней (на планшете справа) его карточка: гости,
/// сумма, что заказали, «Меню» и «Оплатить». Нажали ещё раз — весь счёт.
/// Стол не выбран — «Сейчас в зале»: занято, гости, деньги и что скоро.
///
/// Сверху — полоса обращений гостей (вызовы и заказы из приложения гостя).
class FloorPlanScreen extends StatefulWidget {
  final Employee employee;
  const FloorPlanScreen({super.key, required this.employee});

  @override
  State<FloorPlanScreen> createState() => _FloorPlanScreenState();
}

class _FloorPlanScreenState extends State<FloorPlanScreen> {
  static const _viewKey = 'hall_view_mode_v1', _hiddenKey = 'zal_hall_summary_hidden';
  bool _summaryHidden = false;
  String? _picked; // стол, чья карточка открыта
  final _scaffold = GlobalKey<ScaffoldState>();
  final _fs = FirestoreService();

  // Стримы создаются один раз: StreamBuilder сравнивает стримы по ссылке, и
  // стрим, созданный прямо в build, переподписывался бы на каждый кадр.
  late final Stream<List<TableModel>> _tables = _fs.tablesStream();
  // Все открытые счета одной подпиской: суммы, гости и таймеры столов.
  late final Stream<List<SessionModel>> _checks = _fs.openChecksStream();
  StreamSubscription<List<MenuItem>>? _menuSub;
  Map<String, String> _photos = const {};
  late final Stream<List<WaiterCall>> _calls = GuestLinkService().openCallsStream();
  // Заказы из приложения гостя, которые ждут «В чек», — стол горит голубым.
  StreamSubscription<List<GuestOrder>>? _ordersSub;
  Set<String> _orderTables = const {};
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
    // Фото блюд — для карточки стола.
    _ordersSub = GuestLinkService().openGuestOrdersStream().listen((orders) {
      final t = {for (final o in orders) if (o.status == 'new' && o.orderType.isEmpty && o.tableId.isNotEmpty) o.tableId};
      if (mounted && !setEquals(t, _orderTables)) setState(() => _orderTables = t);
    }, onError: (Object _) {});
    _menuSub = _fs.menuItemsStream().listen((items) {
      if (!mounted) return;
      setState(() => _photos = {
            for (final i in items)
              if (i.imageUrl.isNotEmpty) i.id: i.imageUrl
          });
    }, onError: (_) {});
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
    _menuSub?.cancel();
    _ordersSub?.cancel();
    super.dispose();
  }

  Future<void> _loadViewMode() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final v = prefs.getString(_viewKey);
      if (!mounted) return;
      setState(() {
        if (v != null) _planMode = v == 'plan';
        _summaryHidden = prefs.getBool(_hiddenKey) ?? false;
      });
    } catch (_) {}
  }

  /// Свернуть или поднять полоску под схемой — касса помнит.
  Future<void> _hideSummary(bool hidden) async {
    setState(() => _summaryHidden = hidden);
    try {
      await (await SharedPreferences.getInstance()).setBool(_hiddenKey, hidden);
    } catch (_) {}
  }

  Future<void> _setPlanMode(bool plan) async {
    setState(() => _planMode = plan);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_viewKey, plan ? 'plan' : 'grid');
    } catch (_) {}
  }

  /// Один чек — сразу открываем его. Несколько — спрашиваем, какой: раньше
  /// всегда открывался первый, и до нужного гостя приходилось листать.
  Future<void> _openTable(TableModel t, {TableStart? start}) async {
    String? sessionId = t.activeSessionIds.length == 1 ? t.activeSessionIds.first : null;
    if (t.activeSessionIds.length > 1) {
      final choice = await TableChecksSheet.show(context, table: t);
      if (choice == null || !mounted) return;
      sessionId = choice == TableChecksSheet.newCheck ? null : choice;
    }
    if (!mounted) return;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => TableDetailScreen(table: t, employee: widget.employee, sessionId: sessionId, start: start),
    ));
  }

  bool _matches(TableState s, _HallFilter filter) {
    switch (filter) {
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
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        // «Назад» закрывает то, что открыто поверх зала: меню или карточку стола.
        onPopInvokedWithResult: (didPop, _) {
          final scaffold = _scaffold.currentState;
          if (didPop) return;
          if (scaffold != null && scaffold.isDrawerOpen) {
            scaffold.closeDrawer();
          } else if (_picked != null) {
            setState(() => _picked = null);
          }
        },
        child: _page(context),
      );

  static double _panelWidth(double screen) => (screen * 0.32).clamp(340.0, 460.0);

  final _panelKey = GlobalKey();
  double _panelHeight = 0;

  /// Высота карточки стола под схемой (телефон): сообщения встают над ней.
  void _measurePanel() {
    final box = mounted ? _panelKey.currentContext?.findRenderObject() : null;
    final h = box is RenderBox && box.hasSize ? box.size.height : 0.0;
    if (mounted && (h - _panelHeight).abs() > 0.5) setState(() => _panelHeight = h);
  }

  Widget _page(BuildContext context) {
    final plan = _planMode ?? true;
    final theme = Theme.of(context);
    final width = MediaQuery.sizeOf(context).width;
    WidgetsBinding.instance.addPostFrameCallback((_) => _measurePanel());
    return Theme(
        // Сообщение снизу не закрывает «Меню» и «Оплатить» в карточке стола.
        data: theme.copyWith(
            snackBarTheme: theme.snackBarTheme.copyWith(
                insetPadding: EdgeInsets.fromLTRB(20, 24, 20 + (plan && width >= 900 ? _panelWidth(width) : 0), 12 + _panelHeight))),
        child: AppBackdrop(
        child: Scaffold(
      key: _scaffold,
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        toolbarHeight: 62,
        titleSpacing: 6,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Зал', style: TextStyle(fontSize: 21, fontWeight: FontWeight.w700, letterSpacing: -0.5, height: 1.15)),
            Text(widget.employee.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: AppColors.textMuted, fontWeight: FontWeight.w500, letterSpacing: 0)),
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
          RoundAction(
            key: const Key('hall-view'),
            tip: plan ? 'Показать списком' : 'Показать схемой',
            icon: plan ? Icons.view_agenda_outlined : Icons.map_outlined,
            onTap: () => _setPlanMode(!plan),
          ),
          RoundAction(
            tip: 'Ассистент зала',
            icon: Icons.auto_awesome,
            onTap: () => openAiOrUpsell(context, () => AiAssistantSheet.show(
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
          const SizedBox(width: 8),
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
                    builder: (context, resSnap) => StreamBuilder<List<SessionModel>>(
                      stream: _checks,
                      builder: (context, checksSnap) => _hall(
                        tables,
                        callTables: {for (final c in callsSnap.data ?? const <WaiterCall>[]) c.tableId},
                        reservations: nextReservationsByTable(resSnap.data ?? const [], now: _now),
                        checks: {for (final s in checksSnap.data ?? const <SessionModel>[]) s.id: s},
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    )));
  }

  Widget _hall(List<TableModel> all,
      {required Set<String> callTables,
      required Map<String, ReservationModel> reservations,
      required Map<String, SessionModel> checks}) {
    final plan = _planMode ?? true;
    final zones = hallZones(all);
    final hasNoZone = zones.isNotEmpty && all.any((t) => t.zone.isEmpty);
    final zoneKeys = [...zones, if (hasNoZone) ''];
    // Выбранная зона пропала (переименовали) — показываем все.
    var zone = _zone != null && zoneKeys.contains(_zone) ? _zone : null;
    // На схеме у каждой зоны своя раскладка — «все сразу» наложились бы.
    if (plan && zone == null && zoneKeys.isNotEmpty) zone = zoneKeys.first;

    HallTableInfo infoOf(TableModel t) {
      final s = t.activeSessionIds.isEmpty ? null : checks[t.activeSessionIds.first];
      return HallTableInfo(
        table: t,
        session: s,
        state: tableStateOf(t, now: DateTime.now(), plannedEnd: s?.plannedEnd, reservation: reservations[t.id]),
        reservation: reservations[t.id],
        call: callTables.contains(t.id),
        order: _orderTables.contains(t.id),
      );
    }

    final infos = [for (final t in all) infoOf(t)];
    final inZone = zone == null ? infos : infos.where((i) => i.table.zone == zone).toList();
    int count(_HallFilter f) => inZone.where((i) => _matches(i.state, f)).length;
    final ending = count(_HallFilter.ending), booked = count(_HallFilter.reserved);

    final chips = <Widget>[
      _filterChip(_HallFilter.all, 'Все', inZone.length),
      _filterChip(_HallFilter.free, 'Свободны', count(_HallFilter.free)),
      _filterChip(_HallFilter.busy, 'Заняты', count(_HallFilter.busy)),
      if (ending > 0 || _filter == _HallFilter.ending) _filterChip(_HallFilter.ending, 'Скоро освободятся', ending),
      if (booked > 0 || _filter == _HallFilter.reserved) _filterChip(_HallFilter.reserved, 'Бронь', booked),
    ];
    final wide = MediaQuery.sizeOf(context).width >= 900;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const OfflineBanner(),
        SizedBox(
          height: 54,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
            children: [
              // Моноблок и планшет: зоны — в той же строке, схеме больше места.
              if (wide && zoneKeys.length > 1) ...[
                ..._zoneTabs(zoneKeys, zone, plan),
                Container(width: 1, margin: const EdgeInsets.fromLTRB(4, 9, 14, 9), color: AppColors.border),
              ],
              ...chips,
            ],
          ),
        ),
        if (!wide && zoneKeys.length > 1)
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              children: _zoneTabs(zoneKeys, zone, plan),
            ),
          ),
        Expanded(
          child: plan
              ? _planBody(inZone, infos, zone ?? '', wide)
              : _list(inZone, showZone: zone == null && zones.length > 1),
        ),
      ],
    );
  }

  List<Widget> _zoneTabs(List<String> keys, String? zone, bool plan) => [
        if (!plan) _zoneTab(null, 'Все зоны', zone),
        for (final z in keys) _zoneTab(z, z.isEmpty ? kNoZoneLabel : z, zone),
      ];

  /// Схема и карточка выбранного стола: на телефоне — поверх низа схемы, от
  /// 900 — справа.
  Widget _planBody(List<HallTableInfo> tables, List<HallTableInfo> all, String zone, bool wide) {
    final picked = all.where((i) => i.table.id == _picked).firstOrNull;
    HallPanel panelFor(HallTableInfo? info) => HallPanel(
      info: info,
      hidden: _summaryHidden,
      onHide: _hideSummary,
      all: all,
      now: DateTime.now(),
      photos: _photos,
      wide: wide,
      onOpen: () => _openTable(picked!.table),
      onMenu: () => _openTable(picked!.table, start: TableStart.menu),
      onPay: () => _openTable(picked!.table, start: TableStart.pay),
      onStart: () => _openTable(picked!.table, start: TableStart.open),
      onPick: (t) => setState(() {
        _picked = t.id;
        if (_zone != null || t.zone != zone) _zone = t.zone;
      }),
    );
    final map = _plan(tables, zone);
    if (wide) {
      return Row(children: [
        Expanded(child: map),
        SizedBox(width: _panelWidth(MediaQuery.sizeOf(context).width), child: panelFor(picked)),
      ]);
    }
    // Место под схемой — только на строку «сколько занято»: карточка стола
    // поднимается поверх, и схема под ней не сжимается и не прыгает. Нажали
    // на стол у нижнего края — схема приподнимается, чтобы он остался виден.
    return LayoutBuilder(builder: (context, box) {
      final shift = picked == null ? 0.0 : math.max(0.0, _tapY + 70 - (box.maxHeight - _panelHeight));
      return ClipRect(
        child: Stack(children: [
          Column(children: [
            Expanded(
              child: Listener(
                onPointerDown: (e) => _tapY = e.localPosition.dy + shift,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOutCubic,
                  transform: Matrix4.translationValues(0, -shift, 0),
                  child: map,
                ),
              ),
            ),
            SafeArea(key: picked == null ? _panelKey : null, top: false, child: panelFor(null)),
          ]),
          if (picked != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: TweenAnimationBuilder<double>(
                key: const ValueKey('hall-card-up'),
                tween: Tween(begin: 0.25, end: 0),
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOutCubic,
                builder: (_, v, child) => FractionalTranslation(translation: Offset(0, v), child: child),
                child: SafeArea(key: _panelKey, top: false, child: panelFor(picked)),
              ),
            ),
        ]),
      );
    });
  }

  double _tapY = 0; // где нажали на схему

  void _tap(HallTableInfo i) {
    // Второе нажатие на тот же стол — сразу весь счёт.
    if (_picked == i.table.id) {
      _openTable(i.table, start: i.state.isBusy ? null : TableStart.open);
      return;
    }
    setState(() => _picked = i.table.id);
  }

  /// Вид «Схема»: стены и подписи — как нарисовал администратор в редакторе
  /// зала; схему можно двигать, приближать и закрепить.
  Widget _plan(List<HallTableInfo> infos, String zone) {
    final byId = {for (final i in infos) i.table.id: i};
    return HallDrawingBuilder(
      zone: zone,
      builder: (context, walls, labels) => GestureDetector(
        // Нажали мимо столов — карточка закрывается.
        onTap: _picked == null ? null : () => setState(() => _picked = null),
        child: HallPlanView(
          tables: [for (final i in infos) i.table],
          walls: walls,
          labels: labels,
          fitToTables: true,
          showHint: false,
          // Зона — «сцена» схемы: другая зона подгоняется заново, а обновление
          // столов той же зоны не сбрасывает то, как схему подвинули (SaaS).
          frameKey: kSaasMode ? 'zone:$zone' : null,
          lockId: kSaasMode ? '${AppScope.tenantId ?? ''}/$zone' : null,
          tileBuilder: (t) {
            final i = byId[t.id]!;
            final s = i.session;
            return TableTile(
              table: t,
              plannedEnd: s?.plannedEnd,
              startTime: s?.startTime,
              guestTag: s?.guestTag,
              billTotal: s?.totalWithDiscount,
              checkCount: i.checks,
              reservation: i.reservation,
              hasCall: i.call,
              guests: s?.guests ?? 0,
              newOrder: i.order,
              toServe: i.toServe,
              precheck: s?.precheckAt != null,
              selected: _picked == t.id,
              dimmed: !_matches(i.state, _filter),
              onTap: () => _tap(i),
            );
          },
        ),
      ),
    );
  }

  /// Вид «Список»: сверху — где нужен человек прямо сейчас, дальше занятые,
  /// бронь и свободные маленькими плитками.
  Widget _list(List<HallTableInfo> tables, {required bool showZone}) {
    final shown = tables.where((i) => _matches(i.state, _filter)).toList()..sort((a, b) => compareTables(a.table, b.table));
    if (shown.isEmpty) {
      return _message(Icons.filter_alt_off_outlined, 'Таких столов сейчас нет', 'Выберите другой фильтр сверху.');
    }
    final now = DateTime.now();
    final urgent = shown.where((i) => i.urgent).toList()
      ..sort((a, b) {
        final c = (b.call ? 1 : 0) - (a.call ? 1 : 0);
        return c != 0 ? c : (a.rest(now)?.inSeconds ?? 1 << 30).compareTo(b.rest(now)?.inSeconds ?? 1 << 30);
      });
    final busy = shown.where((i) => i.state.isBusy && !i.urgent).toList();
    final booked = shown.where((i) => i.state == TableState.reserved && !i.urgent).toList();
    final free = shown.where((i) => i.state == TableState.free && !i.urgent).toList();
    return LayoutBuilder(builder: (context, box) {
      final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.0);
      List<Widget> rows(String title, List<HallTableInfo> list) => list.isEmpty
          ? const []
          : [
              _section(title, list.length),
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                sliver: SliverGrid(
                  gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                      maxCrossAxisExtent: 460, mainAxisExtent: 114 + 46 * (scale - 1), crossAxisSpacing: 12, mainAxisSpacing: 10),
                  delegate: SliverChildBuilderDelegate(
                    (_, n) => HallTableRow(
                        key: ValueKey(list[n].table.id),
                        info: list[n],
                        now: now,
                        showZone: showZone,
                        photos: _photos,
                        onTap: () => _openTable(list[n].table)),
                    childCount: list.length,
                  ),
                ),
              ),
            ];
      return CustomScrollView(slivers: [
        ...rows('Нужно подойти', urgent),
        ...rows('Заняты', busy),
        ...rows('Бронь', booked),
        if (free.isNotEmpty) ...[
          _section('Свободны', free.length),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: box.maxWidth < 380 ? 122 : 136,
                  mainAxisExtent: 118 + 36 * (scale - 1),
                  crossAxisSpacing: 8,
                  mainAxisSpacing: 8),
              delegate: SliverChildBuilderDelegate(
                (_, n) => HallFreeTile(table: free[n].table, showZone: showZone, onTap: () => _openTable(free[n].table)),
                childCount: free.length,
              ),
            ),
          ),
        ],
        SliverToBoxAdapter(child: SizedBox(height: 20 + MediaQuery.paddingOf(context).bottom)),
      ]);
    });
  }

  Widget _section(String title, int n) => SliverPadding(
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 9),
        sliver: SliverToBoxAdapter(
          child: Text.rich(
            TextSpan(text: title, children: [
              TextSpan(text: '  $n', style: TextStyle(color: AppColors.textMuted, fontWeight: FontWeight.w500)),
            ]),
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: -0.2, color: AppColors.textPrimary),
          ),
        ),
      );

  Widget _filterChip(_HallFilter f, String label, int n) {
    final on = _filter == f;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Semantics(
        button: true,
        selected: on,
        child: Material(
          color: on ? AppColors.palette.chipSelected : AppColors.secondary.withValues(alpha: 0.72),
          shape: const StadiumBorder(),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: () => setState(() => _filter = on ? _HallFilter.all : f),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 15),
              child: Center(
                child: Text.rich(
                  TextSpan(text: label, children: [
                    TextSpan(
                        text: '  $n',
                        style: TextStyle(
                            fontWeight: FontWeight.w500,
                            color: (on ? AppColors.palette.onChipSelected : AppColors.textPrimary).withValues(alpha: 0.74))),
                  ]),
                  style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: on ? AppColors.palette.onChipSelected : AppColors.textPrimary),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Зона зала — вкладкой с чертой: фильтры рядом — «пилюли», и их не спутать.
  Widget _zoneTab(String? z, String label, String? selected) {
    final on = selected == z;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => setState(() {
        _zone = z;
        _picked = null;
      }),
      child: Container(
        constraints: const BoxConstraints(minWidth: 48),
        padding: const EdgeInsets.symmetric(horizontal: 4),
        margin: const EdgeInsets.only(right: 16),
        alignment: Alignment.center,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(label,
              style: TextStyle(
                  fontSize: 15,
                  fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                  color: on ? AppColors.textPrimary : AppColors.textMuted)),
          const SizedBox(height: 4),
          Container(
              width: 22,
              height: 3,
              decoration: BoxDecoration(color: on ? AppColors.accent : Colors.transparent, borderRadius: BorderRadius.circular(2))),
        ]),
      ),
    );
  }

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
