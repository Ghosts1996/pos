import 'dart:async';

import 'package:flutter/material.dart';
import '../../build_info.dart';
import '../../services/staff_device_service.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/employee.dart';
import '../../models/session_model.dart';
import '../../services/firestore_service.dart';
import '../../services/notification_service.dart';
import '../../services/signals/kitchen_alarm.dart';
import '../../services/signals/lan_signal_codec.dart';
import '../../services/signals/lan_signals.dart';
import '../../services/signals/signal_hub.dart';
import '../../services/signals/signal_settings.dart';
import '../../services/venue_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/constants.dart';
import '../../utils/human_error.dart';
import '../../utils/happy_price.dart';
import '../../utils/sale_kind.dart';
import '../../widgets/clock_ticker.dart';
import '../../utils/courses.dart';
import '../../utils/kitchen_voice.dart';
import '../../widgets/ai_voice_input.dart';

/// Что готовить: позиции открытых чеков всех столов по цехам — кухня, бар,
/// кальяны. Путь позиции: новая → «Принять» (готовится) → «Готово» (ждёт
/// официанта) → «Выдано» на раздаче или «Подано» у официанта. Официант в
/// счёте стола видит каждый шаг, «Готово» приходит ему уведомлением.
///
/// Билет — один стол (чек): сверху те, что ждут дольше всех. Готовое, но не
/// отданное — в полосе «Ждут выдачи» с таймером.
class KitchenScreen extends StatefulWidget {
  final Employee employee;
  const KitchenScreen({super.key, required this.employee});

  /// Цех по специализации: повар — кухня, бармен — бар, кальянщик —
  /// кальяны, остальным — кухня.
  static String stationFor(String position) {
    switch (AppConstants.normalizePosition(position)) {
      case AppConstants.positionBartender:
        return SaleKind.bar;
      case AppConstants.positionHookahMaster:
        return SaleKind.hookah;
      default:
        return SaleKind.kitchen;
    }
  }

  /// Билеты цеха [station]: столы с неготовыми позициями этого вида,
  /// сверху самые давние.
  static List<KitchenTicket> ticketsFor(List<SessionModel> checks, String station) {
    final out = <KitchenTicket>[];
    for (final s in checks) {
      // Строки без «ждёт с» — из чеков до появления этого экрана: их
      // давно вынесли, на кухне им не место.
      final lines = s.orderItems.where((i) => i.pending > 0 && i.since != null && !i.hold && i.effectiveKind == station).toList();
      if (lines.isEmpty) continue;
      final oldest = lines.map((i) => i.since!).reduce((a, b) => a.isBefore(b) ? a : b);
      out.add(KitchenTicket(session: s, lines: lines, since: oldest));
    }
    out.sort((a, b) => a.since.compareTo(b.since));
    return out;
  }

  /// Готовое, но ещё не отданное гостю: столы цеха [station], сверху то,
  /// что стоит дольше. Старше трёх часов не показываем — забыли отметить.
  static List<KitchenTicket> servingFor(List<SessionModel> checks, String station, {DateTime? now}) {
    final t = now ?? DateTime.now();
    final out = <KitchenTicket>[];
    for (final s in checks) {
      final lines = s.orderItems
          .where((i) => i.toServe > 0 && i.effectiveKind == station && t.difference(i.readyAt!).inHours < 3)
          .toList();
      if (lines.isEmpty) continue;
      final oldest = lines.map((i) => i.readyAt!).reduce((a, b) => a.isBefore(b) ? a : b);
      out.add(KitchenTicket(session: s, lines: lines, since: oldest));
    }
    out.sort((a, b) => a.since.compareTo(b.since));
    return out;
  }

  @override
  State<KitchenScreen> createState() => _KitchenScreenState();
}

class KitchenTicket {
  final SessionModel session;
  final List<OrderItem> lines;
  final DateTime since;
  const KitchenTicket({required this.session, required this.lines, required this.since});
}

class _KitchenScreenState extends State<KitchenScreen> {
  final _fs = FirestoreService();
  late String _station = KitchenScreen.stationFor(widget.employee.position);
  final _busy = <String>{};

  // Новый билет своего цеха звенит, пока повар не нажмёт «Принял»
  // (KitchenAlarm). Первый снимок — без сигнала: это то, что уже было.
  StreamSubscription<List<SessionModel>>? _alertSub;
  StreamSubscription<LanMessage>? _lanSub;
  Set<String>? _knownLines;

  /// Строки, о которых уже сообщили по Wi‑Fi заведения: когда вернётся
  /// интернет и они придут из облака, второй раз не звеним.
  final _viaLan = <String>{};
  bool _sound = true;
  static const _soundKey = 'kitchen_sound_v1';
  static final _alarmId = NotificationService.idFor('kitchen_alarm');

  late final KitchenAlarm _alarm = KitchenAlarm(onRing: _ring, onEscalate: _escalate, onSilence: _silence);

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      if (!mounted) return;
      setState(() => _sound = p.getBool(_soundKey) ?? true);
      _alarm.enabled = _sound;
    }).catchError((Object _) {});
    _alertSub = _fs.openChecksStream().listen(_checkNew, onError: (_) {});
    LanSignals.instance.deviceLabel = 'Кухня · ${widget.employee.name}';
    unawaited(StaffDeviceService().reportUsage('Экран кухни и бара'));
    unawaited(LanSignals.instance.start());
    _lanSub = LanSignals.instance.messages.where((m) => m.kind == LanKind.kitchenOrder).listen(_onLan);
  }

  @override
  void dispose() {
    _alertSub?.cancel();
    _lanSub?.cancel();
    _alarm.dispose();
    unawaited(NotificationService.instance.cancel(_alarmId).catchError((Object _) {}));
    super.dispose();
  }

  List<SessionModel> _lastChecks = const [];

  void _checkNew(List<SessionModel> checks) {
    _lastChecks = checks;
    final lines = <String>{};
    final fresh = <String, (SessionModel, List<OrderItem>)>{};
    final open = <String>{};
    for (final t in KitchenScreen.ticketsFor(checks, _station)) {
      open.add(t.session.id);
      for (final l in t.lines) {
        final key = '${t.session.id}|${l.lineId}|${l.since?.millisecondsSinceEpoch}';
        lines.add(key);
        if (_knownLines == null || _knownLines!.contains(key)) continue;
        if (_viaLan.remove('${t.session.id}|${l.lineId}')) continue;
        fresh.putIfAbsent(t.session.id, () => (t.session, <OrderItem>[])).$2.add(l);
      }
    }
    _knownLines = lines;
    // Всё по чеку уже готово (отметили на другом планшете) — принимать нечего.
    for (final c in _alarm.pending) {
      if (!open.contains(c.sessionId)) _alarm.accept(c.sessionId);
    }
    for (final e in fresh.values) {
      _alarm.raise(e.$1.id, e.$1.tableName, e.$2.map((i) => i.pending > 1 ? '${i.kitchenName} ×${i.pending}' : i.kitchenName).join(', '));
    }
  }

  /// Заказ по Wi‑Fi заведения — приходит и без интернета.
  void _onLan(LanMessage m) {
    if (m.station != _station || m.sessionId.isEmpty) return;
    for (final id in m.lineIds) {
      _viaLan.add('${m.sessionId}|$id');
    }
    _alarm.raise(m.sessionId, m.tableName.isEmpty ? 'Стол' : m.tableName, m.summary);
  }

  String get _stationOrderTitle => switch (_station) {
        SaleKind.bar => 'Новый заказ в бар',
        SaleKind.hookah => 'Новый заказ на кальяны',
        _ => 'Новый заказ на кухню',
      };

  void _ring(KitchenCall call, {required bool first}) {
    HapticFeedback.heavyImpact();
    // На Windows это системный сигнал; на Android звук даёт уведомление с
    // громкостью будильника — оно само повторяется, пока его не снимут.
    SystemSound.play(SystemSoundType.alert);
    if (!first) return;
    unawaited(NotificationService.instance
        .showAlarm(id: _alarmId, title: _stationOrderTitle, body: '${call.tableName}: ${call.summary}')
        .catchError((Object _) {}));
  }

  /// Заказ не приняли за 45 секунд — ещё раз звоним на раздаче (реле).
  void _escalate(KitchenCall call) {
    unawaited(SignalHub.instance
        .ring(SignalEvent.orderFor(_station), table: call.tableName, text: call.summary)
        .catchError((Object _) {}));
  }

  void _silence() {
    unawaited(NotificationService.instance.cancel(_alarmId).catchError((Object _) {}));
  }

  Future<void> _toggleSound() async {
    setState(() => _sound = !_sound);
    _alarm.enabled = _sound;
    try {
      (await SharedPreferences.getInstance()).setBool(_soundKey, _sound);
    } catch (_) {}
  }

  /// «Принял» на красной плашке: звонок снимаем и новые позиции этих
  /// столов — в работу, официант увидит «готовится».
  void _acceptAllCalls() {
    final ids = _alarm.pending.map((c) => c.sessionId).toSet();
    _alarm.acceptAll();
    for (final t in KitchenScreen.ticketsFor(_lastChecks, _station)) {
      if (!ids.contains(t.session.id)) continue;
      final fresh = t.lines.where((i) => i.fresh > 0).map((i) => i.lineId).toSet();
      if (fresh.isNotEmpty) unawaited(_fs.markItemsAccepted(t.session.id, fresh).catchError((Object _) {}));
    }
  }

  Future<void> _accept(SessionModel s, Set<String> ids) => _run('accept:${s.id}', () async {
        _alarm.accept(s.id);
        await _fs.markItemsAccepted(s.id, ids);
      });

  Future<void> _served(SessionModel s, Set<String> ids) => _run('served:${s.id}', () => _fs.markItemsServed(s.id, ids));

  Future<void> _run(String key, Future<void> Function() job) async {
    if (_busy.contains(key)) return;
    setState(() => _busy.add(key));
    try {
      await job();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось отметить: ${humanError(e, lower: true)}')));
      }
    } finally {
      if (mounted) setState(() => _busy.remove(key));
    }
  }

  Future<void> _ready(SessionModel s, Set<String> ids) async {
    final key = '${s.id}:${ids.join(',')}';
    if (_busy.contains(key)) return;
    // Взялся за заказ — значит, принял: звонок по этому столу снимаем.
    _alarm.accept(s.id);
    setState(() => _busy.add(key));
    try {
      await _fs.markItemsReady(s.id, ids);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось отметить: ${humanError(e, lower: true)}')));
      }
    } finally {
      if (mounted) setState(() => _busy.remove(key));
    }
  }

  @override
  Widget build(BuildContext context) {
    final hookahVenue = VenueService.instance.terms.isHookah;
    final stations = [SaleKind.kitchen, SaleKind.bar, if (hookahVenue || _station == SaleKind.hookah) SaleKind.hookah];
    return Scaffold(
      appBar: AppBar(
        title: const Text('Кухня и бар'),
        actions: [
          // SaaS: руки заняты — «готово стол пять», «принял третий», «выдано вип».
          if (kSaasMode && !isWindowsApp)
            AiVoiceInput(
              onDevice: true,
              tooltip: 'Голосом: «готово стол 5», «принял 3», «выдано VIP»',
              color: Theme.of(context).colorScheme.onSurface,
              onResult: _onVoice,
              onError: _onVoiceError,
            ),
          IconButton(
            tooltip: _sound ? 'Выключить сигнал новых заказов' : 'Включить сигнал новых заказов',
            icon: Icon(_sound ? Icons.notifications_active_outlined : Icons.notifications_off_outlined),
            onPressed: _toggleSound,
          ),
        ],
      ),
      body: StreamBuilder<List<SessionModel>>(
        stream: _fs.openChecksStream(),
        builder: (context, snap) {
          if (snap.hasError) {
            return Center(child: Text('Не удалось загрузить заказы: ${humanError(snap.error, lower: true)}'));
          }
          if (!snap.hasData) return const Center(child: CircularProgressIndicator());
          final checks = snap.data!;
          final tickets = KitchenScreen.ticketsFor(checks, _station);
          final serving = KitchenScreen.servingFor(checks, _station);
          return Column(
            children: [
              ListenableBuilder(listenable: _alarm, builder: (context, _) => _alarmBanner()),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final st in stations)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: Text(_stationTitle(st, KitchenScreen.ticketsFor(checks, st).length)),
                            selected: st == _station,
                            onSelected: (_) => setState(() {
                              _station = st;
                              _knownLines = null; // другой цех — без ложного сигнала
                              _alarm.acceptAll();
                            }),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (kSaasMode) _soonStrip(checks, tickets),
              // SaaS, телефон: «Ждут выдачи» и заказы — одной лентой, карточки
              // по высоте содержимого (фиксированная высота резала текст при
              // крупном шрифте и оставляла пустоту в коротких заказах).
              if (kSaasMode && MediaQuery.sizeOf(context).width < 720)
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                    children: [
                      if (serving.isNotEmpty) ...[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
                          child: Text('Ждут выдачи · ${serving.length}',
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.success)),
                        ),
                        for (final s in serving) Padding(padding: const EdgeInsets.only(bottom: 8), child: _servingCard(s, fit: true)),
                        const SizedBox(height: 6),
                      ],
                      if (tickets.isEmpty)
                        _empty()
                      else
                        for (final x in tickets) Padding(padding: const EdgeInsets.only(bottom: 12), child: _ticket(x, fit: true)),
                    ],
                  ),
                )
              else ...[
              if (serving.isNotEmpty) _servingStrip(serving),
              Expanded(
                child: tickets.isEmpty
                    ? _empty()
                    // Как в «Очереди заказов»: на телефоне одна колонка, на
                    // планшете две-три; высота растёт с системным шрифтом.
                    : GridView.builder(
                        padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
                        gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 420,
                          mainAxisSpacing: 12,
                          crossAxisSpacing: 12,
                          mainAxisExtent: context.scaledExtent(250, textPart: 120),
                        ),
                        itemCount: tickets.length,
                        itemBuilder: (context, i) => _ticket(tickets[i]),
                      ),
              ),
              ],
            ],
          );
        },
      ),
    );
  }

  /// Красная плашка, пока есть непринятые заказы: что пришло и «Принял».
  Widget _alarmBanner() {
    final calls = _alarm.pending;
    if (calls.isEmpty) return const SizedBox.shrink();
    return TickerBuilder(builder: (context, now) {
      // Мигает раз в секунду — видно краем глаза от плиты.
      final bright = now.second.isEven;
      return AnimatedContainer(
        duration: const Duration(milliseconds: 300),
        margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
        decoration: BoxDecoration(
          color: AppColors.danger.withValues(alpha: bright ? 0.32 : 0.18),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.danger, width: 2),
        ),
        child: Row(
          children: [
            Icon(Icons.notifications_active, color: AppColors.danger, size: 30),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(calls.length == 1 ? _stationOrderTitle : '$_stationOrderTitle · ${calls.length}',
                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                  for (final c in calls.take(3))
                    Text('${c.tableName}: ${c.summary}',
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14.5)),
                  if (!_alarm.enabled)
                    Text('Звук выключен', style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
                ],
              ),
            ),
            const SizedBox(width: 10),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.danger,
                minimumSize: const Size(132, 56),
                textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              ),
              onPressed: _acceptAllCalls,
              child: const Text('Принял'),
            ),
          ],
        ),
      );
    });
  }

  String _stationTitle(String st, int n) {
    final name = switch (st) { SaleKind.bar => 'Бар', SaleKind.hookah => 'Кальяны', _ => 'Кухня' };
    return n > 0 ? '$name · $n' : name;
  }

  /// Полоса «Ждут выдачи»: готовое, которое ещё не унесли. Таймер краснеет —
  /// блюдо остывает; «Выдано» — когда отдали официанту или гостю.
  Widget _servingStrip(List<KitchenTicket> list) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
              child: Text('Ждут выдачи · ${list.length}',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.success)),
            ),
            SizedBox(
              height: context.scaledExtent(112, textPart: 40),
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: list.length,
                separatorBuilder: (_, __) => const SizedBox(width: 10),
                itemBuilder: (context, i) => _servingCard(list[i]),
              ),
            ),
          ],
        ),
      );

  /// Карточка готового, но не отданного. [fit] (SaaS, телефон): во всю
  /// ширину, высота по содержимому — состав виден целиком при любом шрифте.
  Widget _servingCard(KitchenTicket t, {bool fit = false}) {
    final ids = t.lines.map((l) => l.lineId).toSet();
    final what = t.lines.map((l) => l.toServe > 1 ? '${l.displayName} ×${l.toServe}' : l.displayName).join(', ');
    final served = TextButton.icon(
      style: TextButton.styleFrom(
        foregroundColor: AppColors.success,
        visualDensity: VisualDensity.compact,
        textStyle: const TextStyle(fontWeight: FontWeight.w700),
      ),
      onPressed: _busy.contains('served:${t.session.id}') ? null : () => _served(t.session, ids),
      icon: const Icon(Icons.room_service_outlined, size: 18),
      label: const Text('Выдано'),
    );
    final title = Row(
      children: [
        Expanded(
          child: Text(t.session.tableName,
              maxLines: fit ? 2 : 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
        ),
        TickerBuilder(builder: (context, now) => _minutesChip(now.difference(t.since).inMinutes, warn: 5, danger: 10)),
      ],
    );
    return Container(
      width: fit ? null : 250,
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: AppColors.wash(AppColors.success, 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.success.withValues(alpha: 0.55)),
      ),
      child: fit
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                title,
                const SizedBox(height: 4),
                Text(what, style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
                Align(alignment: Alignment.centerRight, child: served),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                title,
                const SizedBox(height: 2),
                Expanded(
                  child: Text(what, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
                ),
                Align(alignment: Alignment.centerRight, child: served),
              ],
            ),
    );
  }

  /// «12 мин» — серым, жёлтым после [warn], красным после [danger].
  Widget _minutesChip(int minutes, {required int warn, required int danger}) {
    final min = minutes.clamp(0, 999);
    final color = min >= danger ? AppColors.danger : (min >= warn ? AppColors.warning : AppColors.textMuted);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(color: AppColors.wash(color, 0.14), borderRadius: BorderRadius.circular(10)),
      child: Text('$min мин', style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 13)),
    );
  }

  Widget _empty() => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.check_circle_outline, size: 44, color: AppColors.success),
              const SizedBox(height: 12),
              const Text('Всё готово', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Text('Новые позиции появятся здесь сами, как только их добавят в счёт.',
                  textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
            ],
          ),
        ),
      );

  Widget _ticket(KitchenTicket t, {bool fit = false}) {
    final s = t.session;
    final allIds = t.lines.map((i) => i.lineId).toSet();
    final freshIds = t.lines.where((i) => i.fresh > 0).map((i) => i.lineId).toSet();
    final hasFresh = freshIds.isNotEmpty;
    final unaccepted = _alarm.pending.any((c) => c.sessionId == s.id);
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: unaccepted ? AppColors.danger : AppColors.border, width: unaccepted ? 2 : 1),
      ),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(s.tableName, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                    Text(
                      [if (s.guestTag.isNotEmpty) s.guestTag, s.employeeName].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
                    ),
                  ],
                ),
              ),
              _stateChip(hasFresh ? 'Новый' : 'Готовится', hasFresh ? AppColors.danger : AppColors.warning),
              const SizedBox(width: 6),
              TickerBuilder(builder: (context, now) => _minutesChip(now.difference(t.since).inMinutes, warn: 15, danger: 25)),
            ],
          ),
          Divider(height: 18, color: AppColors.border),
          _ticketLines(
            fit,
            [
                for (final i in t.lines)
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => _ready(s, {i.lineId}),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: 34,
                            child: Text('${i.pending}×',
                                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.brass)),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text.rich(TextSpan(children: [
                                  TextSpan(text: i.name, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
                                  if (kSaasMode && i.course >= 2)
                                    TextSpan(
                                        text: '  ${courseLabel(i.course)}',
                                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: AppColors.warning)),
                                ])),
                                if (HappyPrices.withoutMark(i.mods).isNotEmpty)
                                  Text(HappyPrices.withoutMark(i.mods).join(' · '),
                                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                                if (i.note.isNotEmpty)
                                  Text(i.note,
                                      style: TextStyle(
                                          fontSize: 13.5, color: AppColors.brass, fontStyle: FontStyle.italic)),
                              ],
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(top: 2, right: 6),
                            child: _lineState(i),
                          ),
                          Icon(Icons.check_circle_outline, size: 22, color: AppColors.textMuted),
                        ],
                      ),
                    ),
                  ),
            ],
          ),
          if (kSaasMode) _nextCourse(s),
          const SizedBox(height: 8),
          Row(
            children: [
              if (hasFresh) ...[
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.warning,
                      side: BorderSide(color: AppColors.warning.withValues(alpha: 0.7)),
                      minimumSize: const Size(0, 44),
                    ),
                    onPressed: _busy.contains('accept:${s.id}') ? null : () => _accept(s, freshIds),
                    icon: const Icon(Icons.local_fire_department_outlined, size: 18),
                    label: const Text('Принять'),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                flex: hasFresh ? 1 : 2,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: AppColors.success, minimumSize: const Size(0, 44)),
                  onPressed: () => _ready(s, allIds),
                  icon: const Icon(Icons.done_all, size: 18),
                  // Узкая карточка (моноблок 1024, планшет) — чуть мельче, а не «Всё гото…».
                  label: FittedBox(fit: BoxFit.scaleDown, child: Text(t.lines.length == 1 ? 'Готово' : 'Всё готово', maxLines: 1)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// SaaS: что этот стол подаст следующим курсом (официант ещё не дал
  /// команду) — повар видит заранее и рассчитывает время.
  Widget _nextCourse(SessionModel s) {
    final held = heldByCourse(s.orderItems, kind: _station);
    if (held.isEmpty) return const SizedBox.shrink();
    final c = held.keys.first;
    final what = held[c]!.map((i) => i.qty > 1 ? '${i.name} ×${i.qty}' : i.name).join(', ');
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.layers_outlined, size: 16, color: AppColors.textMuted),
        const SizedBox(width: 6),
        Expanded(
          child: Text('Дальше ${courseLabel(c).toLowerCase()}: $what',
              maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
        ),
      ]),
    );
  }

  /// SaaS: столы, у которых в этом цехе всё отдано, но следующий курс ждёт
  /// команды официанта, — «Скоро» над заказами.
  Widget _soonStrip(List<SessionModel> checks, List<KitchenTicket> tickets) {
    final busy = tickets.map((t) => t.session.id).toSet();
    final soon = <(SessionModel, int, int)>[];
    for (final s in checks) {
      if (busy.contains(s.id)) continue;
      final held = heldByCourse(s.orderItems, kind: _station);
      if (held.isEmpty) continue;
      final c = held.keys.first;
      soon.add((s, c, held[c]!.fold<int>(0, (a, i) => a + i.qty)));
    }
    if (soon.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          Text('Скоро ', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.textMuted)),
          for (final (s, c, n) in soon)
            Container(
              margin: const EdgeInsets.only(left: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.border),
              ),
              child: Text('${s.tableName} · ${courseLabel(c).toLowerCase()} · $n шт.', style: const TextStyle(fontSize: 13)),
            ),
        ]),
      ),
    );
  }

  /// Голосовая команда: найти стол и отметить. Неясно — ничего не делаем.
  Future<void> _onVoice(String text) async {
    final cmd = parseKitchenVoice(text);
    void say(String t) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t)));
    if (cmd == null) {
      say('Не понял «$text». Скажите: «готово стол 5», «принял 3» или «выдано VIP»');
      return;
    }
    final list = cmd.action == KitchenVoiceAction.served
        ? KitchenScreen.servingFor(_lastChecks, _station)
        : KitchenScreen.ticketsFor(_lastChecks, _station);
    final idx = matchTable(cmd.target, [for (final t in list) t.session.tableName]);
    if (idx < 0) {
      say(cmd.target.isEmpty ? 'Какой стол? Скажите, например: «готово стол 5»' : 'Стол «${cmd.target}» не найден среди заказов — отметьте рукой');
      return;
    }
    final t = list[idx];
    final ids = t.lines.map((i) => i.lineId).toSet();
    switch (cmd.action) {
      case KitchenVoiceAction.accept:
        final fresh = t.lines.where((i) => i.fresh > 0).map((i) => i.lineId).toSet();
        if (fresh.isEmpty) {
          say('${t.session.tableName}: уже готовится');
          return;
        }
        await _accept(t.session, fresh);
        say('${t.session.tableName}: принято в работу');
      case KitchenVoiceAction.ready:
        await _ready(t.session, ids);
        say('${t.session.tableName}: готово, официант получит сигнал');
      case KitchenVoiceAction.served:
        await _served(t.session, ids);
        say('${t.session.tableName}: выдано');
    }
  }

  void _onVoiceError(String code) {
    final t = code == 'error_no_match' || code == 'error_speech_timeout'
        ? 'Не расслышал — нажмите на микрофон и скажите ещё раз'
        : code.contains('permission')
            ? 'Разрешите доступ к микрофону в настройках телефона'
            : code.contains('language') || code.contains('server') || code.contains('network')
                ? 'Голос работает без интернета: в настройках телефона скачайте русский язык для офлайн-распознавания'
                : 'Голосовой ввод не сработал ($code)';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t)));
  }

  /// Строки билета: в сетке — прокрутка внутри карточки, на телефоне (fit) —
  /// просто колонкой, карточка растёт по содержимому.
  Widget _ticketLines(bool fit, List<Widget> lines) => fit
      ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: lines)
      : Expanded(child: ListView(padding: EdgeInsets.zero, children: lines));

  Widget _stateChip(String text, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(color: AppColors.wash(color, 0.14), borderRadius: BorderRadius.circular(10)),
        child: Text(text, style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 12.5)),
      );

  /// Новая — красная точка, принятая — «готовится».
  Widget _lineState(OrderItem i) {
    if (i.fresh > 0 && i.cooking == 0) {
      return Container(width: 9, height: 9, decoration: BoxDecoration(color: AppColors.danger, shape: BoxShape.circle));
    }
    return Text(i.fresh > 0 ? '${i.cooking} готовится' : 'готовится',
        style: TextStyle(fontSize: 11.5, color: AppColors.warning, fontWeight: FontWeight.w600));
  }
}
