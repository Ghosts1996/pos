import 'package:flutter/material.dart';
import '../../build_info.dart';
import '../../models/employee.dart';
import '../../models/reservation_model.dart';
import '../../models/table_model.dart';
import '../../services/banquet_service.dart';
import '../../services/firestore_service.dart';
import '../../services/guest_link_service.dart';
import '../../services/notification_service.dart';
import '../../services/staff_session_store.dart';
import '../../services/reservation_service.dart';
import '../../services/venue_service.dart';
import '../../services/ai/ai_agents.dart';
import '../../theme/app_colors.dart';
import '../../utils/phone_utils.dart';
import '../../widgets/ai_assistant_sheet.dart';
import '../../widgets/plan_upsell.dart';
import '../../widgets/prepay_back.dart';
import '../../widgets/table_picker_map.dart';
import 'banquet_screen.dart';
import 'table_detail_screen.dart';
import 'reservation_edit_screen.dart';
import '../../utils/table_label.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/shift_crew.dart';
import '../../widgets/shift_flow.dart';
import '../../utils/adaptive.dart';
import '../../utils/parse.dart';
import '../../widgets/data_wait.dart';
import '../../utils/ask_date.dart';

/// Экран хостес: брони на выбранный день в реальном времени.
/// Сюда мгновенно прилетают брони из клиентского приложения
/// приложения гостя — подтверждение, назначение стола, посадка.
class ReservationsScreen extends StatefulWidget {
  final Employee employee;
  const ReservationsScreen({super.key, required this.employee});

  @override
  State<ReservationsScreen> createState() => _ReservationsScreenState();
}

class _ReservationsScreenState extends State<ReservationsScreen> {
  final _service = ReservationService();
  final _fs = FirestoreService();
  final _guestLink = GuestLinkService();
  DateTime _day = DateTime.now();

  /// Разрешены ли уведомления на планшете.
  ///
  /// Если на Android 13+ сотрудник один раз отказал в разрешении, новые
  /// брони и вызовы гостей перестают всплывать — молча, без единого следа
  /// в приложении. Проверяем и говорим об этом прямо на экране броней:
  /// именно здесь замечают, что «уведомления не приходят».
  bool _notificationsOn = true;

  /// Кто на смене и я ли это.
  ///
  /// Уведомления о вызовах гостей и новых бронях приходят только тому,
  /// кто открыл смену: иначе они сыпались бы на все устройства сразу — и
  /// админу дома, и сменщику, который придёт вечером. Здесь это видно,
  /// чтобы «мне не приходит» не оказалось загадкой.
  String _onShift = '';
  bool _shiftIsMine = true;

  /// Часы работы не заполнены ни на один день — гости в приложении не могут
  /// забронировать стол (каждый день для них «закрыт»). Говорим об этом там,
  /// где персонал смотрит на брони, а не молча теряем гостей.
  bool _hoursMissing = false;

  @override
  void initState() {
    super.initState();
    _checkNotifications();
    _checkShift();
    _checkHours();
  }

  Future<void> _checkHours() async {
    try {
      final p = await VenueService.instance.load();
      if (mounted) setState(() => _hoursMissing = VenueService.hoursNotConfigured(p));
    } catch (_) {}
  }

  /// Кому сейчас идут уведомления о бронях и вызовах — тем, кто на смене
  /// (см. alertsForThisDevice). Если не этому устройству — говорим, кому.
  Future<void> _checkShift() async {
    try {
      final shift = await _fs.currentOpenShift();
      final crew = await loadShiftCrew();
      final myId = await StaffSessionStore.instance.savedEmployeeId();
      final deviceOwnerId = await StaffSessionStore.instance.savedShiftOwnerId();
      if (!mounted) return;
      setState(() {
        _onShift = crew.isEmpty
            ? (shift?.openedBy ?? '')
            : ShiftCrew.shortNames(crew.shifts.map(crew.nameOf).toList());
        _shiftIsMine = alertsForThisDevice(
          onShift: {for (final s in crew.shifts) s.employeeId},
          myId: myId,
          deviceOwnerId: deviceOwnerId,
          shiftOpenerId: shift?.openedById ?? '',
        );
      });
    } catch (_) {
      // Не удалось проверить — просто не показываем подсказку.
    }
  }

  Future<void> _checkNotifications() async {
    final on = await NotificationService.instance.areEnabled();
    if (mounted) setState(() => _notificationsOn = on);
  }

  Future<void> _enableNotifications() async {
    await NotificationService.instance.requestPermission();
    await _checkNotifications();
  }

  /// Показывает тестовое уведомление и объясняет, что получилось.
  /// Молчание уведомлений ничем не отличается от «событий не было», и без
  /// такой проверки причину не найти.
  Future<void> _testNotifications() async {
    final report = await NotificationService.instance.diagnose();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Проверка уведомлений'),
        content: SingleChildScrollView(child: Text(report)),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Понятно')),
        ],
      ),
    );
    await _checkNotifications();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        // Дата — строкой ниже: на узком телефоне три кнопки справа
        // обрезали заголовок до «Брон…» вместе с датой.
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Брони'),
            Text(_fmtDay(_day), style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'ИИ: разбор броней',
            icon: const Icon(Icons.auto_awesome),
            onPressed: () => openAiOrUpsell(context, () => AiAssistantSheet.show(
              context,
              agent: AiAgents.hostess,
              initialQuestion: 'Разбери брони на ближайшую смену.',
              asyncContextBuilder: AiService.instance.hallContext,
              quickPrompts: const [
                'Где конфликты по столам?',
                'Кого лучше пересадить?',
                'Какие брони рискуют не прийти?',
              ],
            )),
          ),
          IconButton(
            tooltip: 'Проверить уведомления',
            icon: const Icon(Icons.notifications_active_outlined),
            onPressed: _testNotifications,
          ),
          IconButton(
            icon: const Icon(Icons.calendar_month),
            onPressed: _pickDay,
          ),
        ],
      ),
      floatingActionButton: kSaasMode
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                FloatingActionButton.extended(
                  heroTag: 'banquet',
                  onPressed: () => _openBanquet(),
                  backgroundColor: AppColors.surface,
                  foregroundColor: AppColors.accent,
                  icon: const Icon(Icons.celebration_outlined),
                  label: const Text('Банкет'),
                ),
                const SizedBox(height: 10),
                FloatingActionButton.extended(
                  heroTag: 'phone',
                  onPressed: _createManual,
                  icon: const Icon(Icons.add),
                  label: const Text('Бронь по телефону'),
                ),
              ],
            )
          : FloatingActionButton.extended(
              onPressed: _createManual,
              icon: const Icon(Icons.add),
              label: const Text('Бронь по телефону'),
            ),
      body: CenteredBody(
        maxWidth: 760,
        child: Column(
          children: [
            if (_hoursMissing)
              Material(
                color: AppColors.wash(AppColors.danger, 0.12),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: Row(
                    children: [
                      Icon(Icons.schedule, color: AppColors.danger, size: 20),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Text(
                          'Не заполнены часы работы — гости не могут забронировать стол '
                          'в приложении. Админ → Профиль заведения → Часы работы.',
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (!_shiftIsMine && _onShift.isNotEmpty)
              Material(
                color: AppColors.wash(AppColors.accent, 0.12),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: Row(
                    children: [
                      Icon(Icons.badge_outlined,
                          color: AppColors.accent, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Вы не на смене — вызовы гостей и новые брони приходят '
                          'уведомлениями тем, кто на смене: $_onShift',
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (!_notificationsOn)
              Material(
                color: AppColors.wash(AppColors.warning, 0.15),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: Row(
                    children: [
                      Icon(Icons.notifications_off,
                          color: AppColors.warning, size: 20),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Text(
                          'Уведомления на планшете выключены — новые брони и '
                          'вызовы гостей не всплывают',
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                      TextButton(
                        onPressed: _enableNotifications,
                        child: const Text('Включить'),
                      ),
                    ],
                  ),
                ),
              ),
            if (kSaasMode) _prepayStrip(),
            Expanded(
              child: _list(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list() {
    return StreamBuilder<List<ReservationModel>>(
        stream: _service.dayStream(_day),
        builder: (context, snap) {
          if (!snap.hasData) return DataWait(snap.error);
          final list = snap.data!;
          if (list.isEmpty) {
            if (kSaasMode) return _nearest();
            return Center(
              child: Text('На этот день броней нет',
                  style: TextStyle(color: AppColors.textMuted)),
            );
          }
          return ListView.separated(
            // Снизу — место под кнопку «Бронь по телефону».
            padding: EdgeInsets.fromLTRB(12, 12, 12, kSaasMode ? 160 : 96),
            itemCount: list.length,
            separatorBuilder: (_, __) => const SizedBox(height: 10),
            itemBuilder: (_, i) => _tile(list[i]),
          );
        },
    );
  }

  /// На выбранный день пусто — 4 ближайшие брони, сначала самые скорые.
  Widget _nearest() {
    return StreamBuilder<List<ReservationModel>>(
      stream: _service.nextStream(count: 4),
      builder: (context, snap) {
        final next = snap.data ?? const <ReservationModel>[];
        final muted = TextStyle(color: AppColors.textMuted);
        return ListView(
          padding: EdgeInsets.fromLTRB(12, 16, 12, 160),
          children: [
            Text('На этот день броней нет', textAlign: TextAlign.center, style: muted),
            const SizedBox(height: 20),
            if (next.isNotEmpty) ...[
              Text('БЛИЖАЙШИЕ БРОНИ',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12, letterSpacing: 1.4, fontWeight: FontWeight.w600)),
              const SizedBox(height: 10),
              for (final r in next) ...[
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() => _day = r.startTime),
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 6, left: 2),
                    child: Text(_dayLabel(r.startTime),
                        style: TextStyle(color: AppColors.accent, fontWeight: FontWeight.w600)),
                  ),
                ),
                _tile(r),
                const SizedBox(height: 12),
              ],
            ] else if (snap.hasData)
              Text('Впереди броней пока нет', textAlign: TextAlign.center, style: muted),
          ],
        );
      },
    );
  }

  static const _weekdays = ['пн', 'вт', 'ср', 'чт', 'пт', 'сб', 'вс'];
  static const _months = ['января', 'февраля', 'марта', 'апреля', 'мая', 'июня', 'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря'];

  String _dayLabel(DateTime d) {
    final now = DateTime.now();
    final day = DateTime(d.year, d.month, d.day);
    final diff = day.difference(DateTime(now.year, now.month, now.day)).inDays;
    final hm = '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    final when = diff == 0 ? 'Сегодня' : diff == 1 ? 'Завтра' : '${d.day} ${_months[d.month - 1]}, ${_weekdays[d.weekday - 1]}';
    return '$when · $hm';
  }

  Widget _tile(ReservationModel r) {
    final color = switch (r.status) {
      ReservationStatus.newRequest => AppColors.warning,
      // Светлая тема: сирень — тот же цвет, что у стола с бронью в зале.
      ReservationStatus.confirmed => AppColors.isLight ? AppColors.palette.tableReserved : AppColors.accent,
      ReservationStatus.seated => AppColors.success,
      _ => AppColors.disabled,
    };

    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: color.withValues(alpha: 0.6)),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: AppColors.wash(color, 0.18),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(_fmtTime(r.startTime),
                    style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 16)),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${r.guestName} · ${r.guestsCount} чел.',
                        style: TextStyle(
                            color: AppColors.textPrimary,
                            fontSize: 16,
                            fontWeight: FontWeight.w600)),
                    Text(
                      '${r.tableName.isEmpty ? 'стол не назначен' : r.tableName} · '
                      '${r.durationMinutes} мин · ${r.status.label}'
                      '${r.source == 'kolibri' ? ' · из приложения' : ''}'
                      '${r.guestConfirmed ? ' · гость подтвердил' : ''}',
                      style: TextStyle(color: AppColors.textMuted, fontSize: 13),
                    ),
                    if (kSaasMode && r.isBanquet) _banquetInfo(r),
                    // Предоплата онлайн (SaaS): гость внёс — при посадке она в счёте.
                    if (kSaasMode && r.prepaidTotal > 0 && !r.isBanquet)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '${r.kind == 'banquet' ? 'Банкет · ' : ''}Предоплата ${rub(r.prepaidTotal)} внесена онлайн',
                          style: TextStyle(color: AppColors.success, fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                      ),
                  ],
                ),
              ),
              if (r.phone.isNotEmpty)
                IconButton(
                  icon: Icon(Icons.phone, color: AppColors.textMuted),
                  onPressed: () => callGuest(context, r.phone),
                ),
            ],
          ),
          if (r.comment.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text('«${r.comment}»',
                style: TextStyle(color: AppColors.textMuted, fontStyle: FontStyle.italic)),
          ],
          if (r.preOrder.isNotEmpty && !(kSaasMode && r.isBanquet)) ...[
            const SizedBox(height: 8),
            Text(
              'Предзаказ: ${r.preOrder.map((i) => '${i.name} ×${i.qty}').join(', ')} '
              '— ${rub(r.preOrderTotal)}',
              style: TextStyle(color: AppColors.success, fontSize: 13),
            ),
          ],
          if (r.aiNote.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.auto_awesome, size: 14, color: AppColors.accent),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(r.aiNote,
                      style: TextStyle(color: AppColors.accent, fontSize: 12)),
                ),
              ],
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (r.status == ReservationStatus.newRequest)
                FilledButton.tonal(
                  onPressed: () => _guard(() => _service.confirm(r.id, widget.employee.name)),
                  child: const Text('Подтвердить'),
                ),
              if (r.status.blocksTable && !r.isBanquet)
                OutlinedButton(
                  key: Key('res-edit-${r.id}'),
                  onPressed: () => _change(r),
                  child: const Text('Изменить'),
                ),
              if (r.status.blocksTable)
                OutlinedButton(
                  onPressed: () => _assignTable(r),
                  child: Text(r.tableId.isEmpty ? 'Назначить стол' : 'Сменить стол'),
                ),
              if (r.status.blocksTable && r.tableId.isNotEmpty)
                FilledButton(
                  onPressed: () => _seat(r),
                  child: const Text('Посадить'),
                ),
              if (kSaasMode && r.isBanquet && r.status.blocksTable) ...[
                OutlinedButton(
                  onPressed: () => _openBanquet(existing: r),
                  child: const Text('Изменить банкет'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _acceptDeposit(r),
                  icon: const Icon(Icons.payments_outlined, size: 18),
                  label: const Text('Принять предоплату'),
                ),
              ],
              if (r.status == ReservationStatus.seated && r.sessionId.isNotEmpty)
                TextButton(
                  onPressed: () => _openSession(r),
                  child: const Text('Открыть чек'),
                ),
              if (r.status.blocksTable) ...[
                TextButton(
                  onPressed: () async {
                    await _guard(() => _service.markNoShow(r.id, widget.employee.name));
                    if (r.prepaidTotal > 0 && mounted) await _prepayBack(r.id);
                  },
                  child: const Text('Не пришёл'),
                ),
                TextButton(
                  onPressed: () => _cancel(r),
                  child: Text('Отменить',
                      style: TextStyle(color: AppColors.danger)),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  /// Банкет: меню, на гостя, предоплата и остаток.
  Widget _banquetInfo(ReservationModel r) {
    final b = banquetSummary(r);
    final lines = <String>[
      if (b.menuTotal > 0) 'Меню ${rub(b.menuTotal)} · ${rub(b.perGuest)} на гостя',
      if (b.prepayRequired > 0)
        'Предоплата ${rub(b.prepaid)} из ${rub(b.prepayRequired)}${b.prepayLeft > 0 ? ' · ждём ${rub(b.prepayLeft)}' : ' · внесена'}'
      else if (b.prepaid > 0)
        'Предоплата внесена: ${rub(b.prepaid)}',
      if (b.menuTotal > 0 && b.prepaid > 0) 'Доплата в день банкета: ${rub(b.balance)}',
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: AppColors.wash(AppColors.accent, 0.14),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text('Банкет', style: TextStyle(color: AppColors.accent, fontSize: 12, fontWeight: FontWeight.w700)),
          ),
          for (final l in lines)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(l,
                  style: TextStyle(
                    fontSize: 13,
                    color: l.contains('ждём') ? AppColors.warning : AppColors.textPrimary,
                    fontWeight: l.startsWith('Предоплата') ? FontWeight.w600 : FontWeight.w400,
                  )),
            ),
          if (r.preOrder.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(r.preOrder.map((i) => '${i.name} ×${i.qty}').join(', '),
                  maxLines: 3, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
            ),
        ],
      ),
    );
  }

  Future<void> _openBanquet({ReservationModel? existing}) async {
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => BanquetScreen(
          existing: existing,
          day: _day,
          employeeName: widget.employee.name,
          pickTable: (start, minutes) => _pickTableOnMap(start: start, durationMinutes: minutes, guestsCount: 1),
        ),
      ),
    );
    if (saved == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(existing == null ? 'Банкет создан' : 'Банкет сохранён')));
    }
  }

  Future<void> _acceptDeposit(ReservationModel r) async {
    final b = banquetSummary(r);
    final ctrl = TextEditingController(text: b.prepayLeft > 0 ? b.prepayLeft.toStringAsFixed(b.prepayLeft % 1 == 0 ? 0 : 2) : '');
    var method = 'cash';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          scrollable: true,
          title: const Text('Предоплата банкета'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'Сумма, ₽'),
              ),
              const SizedBox(height: 12),
              Wrap(spacing: 8, children: [
                ChoiceChip(label: const Text('Наличные'), selected: method == 'cash', onSelected: (_) => setLocal(() => method = 'cash')),
                ChoiceChip(label: const Text('Карта'), selected: method == 'card', onSelected: (_) => setLocal(() => method = 'card')),
              ]),
              const SizedBox(height: 10),
              Text(
                method == 'cash'
                    ? 'Наличные запишутся «Внесением» в кассу смены. Пробьётся чек «аванс».'
                    : 'Проведите оплату на терминале. Пробьётся чек «аванс».',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Принять')),
          ],
        ),
      ),
    );
    final amount = parseNumber(ctrl.text.trim().replaceAll(',', '.').replaceAll(' ', '')) ?? 0;
    if (ok != true) return;
    await _guard(() async {
      final note = await BanquetService.instance.acceptDeposit(
        reservation: r,
        amount: amount,
        method: method,
        employeeName: widget.employee.name,
        employeeId: widget.employee.id,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Предоплата ${rub(amount)} принята, $note')));
      }
    });
  }

  /// Отмена: у банкета с предоплатой — сначала предупреждаем о возврате.
  Future<void> _cancel(ReservationModel r) async {
    if (kSaasMode && r.prepaidTotal > 0) {
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Отменить бронь с предоплатой?'),
          content: Text('Гость внёс ${rub(r.prepaidTotal)}. После отмены касса предложит вернуть деньги и пробьёт чек возврата.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Не отменять')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Отменить бронь'),
            ),
          ],
        ),
      );
      if (yes != true) return;
    }
    var done = false;
    await _guard(() async {
      await _service.cancel(r.id, by: widget.employee.name);
      done = true;
    });
    if (done && mounted) await _prepayBack(r.id);
  }

  /// Бронь отменена или гость не пришёл — что с предоплатой.
  Future<void> _prepayBack(String id) async {
    if (!kSaasMode) return;
    final r = await _service.reservationStream(id).first.timeout(const Duration(seconds: 6)).catchError((Object _) => null);
    if (r == null || !r.prepayWaits || !mounted) return;
    await PrepayBack.run(context, r, employee: widget.employee);
  }

  late final Stream<List<ReservationModel>> _waiting = _service.prepayWaiting();

  Widget _prepayStrip() => StreamBuilder<List<ReservationModel>>(
        stream: _waiting,
        builder: (context, snap) {
          final list = snap.data ?? const <ReservationModel>[];
          if (list.isEmpty) return const SizedBox.shrink();
          return Column(children: [
            for (final r in list.take(3))
              Material(
                color: AppColors.wash(AppColors.warning, 0.15),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
                  child: Row(children: [
                    Icon(Icons.payments_outlined, color: AppColors.warning, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '${r.status == ReservationStatus.noShow ? 'Гость не пришёл' : 'Бронь отменена'}, '
                        '${_fmtDay(r.startTime)}: предоплата ${rub(r.prepaidTotal)}',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                    TextButton(
                      key: Key('prepay-back-${r.id}'),
                      onPressed: () => PrepayBack.run(context, r, employee: widget.employee),
                      child: const Text('Решить'),
                    ),
                  ]),
                ),
              ),
          ]);
        },
      );

  // ---------- ДЕЙСТВИЯ ----------

  Future<void> _guard(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(humanError(e))));
      }
    }
  }

  Future<void> _seat(ReservationModel r) async {
    try {
      final sessionId = await _service.seat(
          reservation: r, employeeName: widget.employee.name, employeeId: widget.employee.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Гость посажен, чек открыт')));
      final table = await _fs.tableStream(r.tableId).first;
      if (table != null && mounted) {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => TableDetailScreen(
              table: table,
              sessionId: sessionId,
              employee: widget.employee,
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(humanError(e))));
      }
    }
  }

  Future<void> _openSession(ReservationModel r) async {
    final table = await _fs.tableStream(r.tableId).first;
    if (table == null || !mounted) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => TableDetailScreen(
          table: table,
          sessionId: r.sessionId,
          employee: widget.employee,
        ),
      ),
    );
  }

  Future<void> _change(ReservationModel r) async {
    final saved = await Navigator.of(context).push<ReservationModel>(MaterialPageRoute(
      builder: (_) => ReservationEditScreen(
        reservation: r,
        pickTable: (start, minutes, guests) => _pickTableOnMap(start: start, durationMinutes: minutes, guestsCount: guests),
      ),
    ));
    if (saved == null || !mounted) return;
    final t = saved.startTime;
    String two(int v) => v.toString().padLeft(2, '0');
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('Сохранено: ${two(t.day)}.${two(t.month)} в ${two(t.hour)}:${two(t.minute)}, ${saved.guestsCount} чел., ${tableLabel(saved.tableName)}'),
    ));
  }

  Future<void> _assignTable(ReservationModel r) async {
    final picked = await _pickTableOnMap(
      start: r.startTime,
      durationMinutes: r.durationMinutes,
      guestsCount: r.guestsCount,
    );
    if (picked != null) {
      await _guard(() => _service.assignTable(r.id, picked));
    }
  }

  /// Открывает карту зала и возвращает выбранный (свободный на этот
  /// интервал) стол — используется и при смене стола у существующей брони,
  /// и при выборе стола для новой брони по телефону.
  Future<TableModel?> _pickTableOnMap({
    required DateTime start,
    required int durationMinutes,
    required int guestsCount,
  }) async {
    final results = await Future.wait([
      _fs.tablesStream().first,
      _service.availableTables(
        start: start,
        durationMinutes: durationMinutes,
        guestsCount: guestsCount,
      ),
      _service.dayStream(start).first,
    ]);
    if (!mounted) return null;

    final allTables = results[0] as List<TableModel>;
    final freeIds = (results[1] as List<TableModel>).map((t) => t.id).toSet();
    // На POS подпись занятости полная — сотрудник вправе видеть, кто и на
    // сколько человек держит стол.
    final busyIntervals = (results[2] as List<ReservationModel>)
        .where((r) => r.status.blocksTable || r.status == ReservationStatus.seated)
        .map((r) => TableBusyInterval(
              tableId: r.tableId,
              startTime: r.startTime,
              endTime: r.endTime,
              description: '${r.guestName} · ${r.guestsCount} чел · ${r.status.label}',
            ))
        .toList();

    if (allTables.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Столы ещё не добавлены администратором')));
      return null;
    }

    return showModalBottomSheet<TableModel>(
      context: context,
      useSafeArea: true, isScrollControlled: true,
      backgroundColor: AppColors.surface,
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.75,
        minChildSize: 0.5,
        maxChildSize: 0.95,
        expand: false,
        builder: (ctx, scrollController) => Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            children: [
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('Выберите стол на карте',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
              ),
              Expanded(
                child: TablePickerMap(
                  tables: allTables,
                  freeTableIds: freeIds,
                  busyIntervals: busyIntervals,
                  start: start,
                  durationMinutes: durationMinutes,
                  onSelect: (t) => Navigator.pop(ctx, t),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _createManual() async {
    final nameCtrl = TextEditingController();
    final phoneCtrl = TextEditingController();
    var guests = 2;
    var time = TimeOfDay.fromDateTime(DateTime.now().add(const Duration(hours: 1)));
    TableModel? pickedTable;
    String? phoneError;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          scrollable: true,
          title: const Text('Новая бронь'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(labelText: 'Имя гостя'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: phoneCtrl,
                keyboardType: TextInputType.phone,
                onChanged: (_) {
                  if (phoneError != null) setLocal(() => phoneError = null);
                },
                decoration: InputDecoration(
                  labelText: 'Телефон (обязательно)',
                  errorText: phoneError,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  const Text('Гостей:'),
                  const SizedBox(width: 12),
                  IconButton(
                    onPressed: () => setLocal(() {
                      guests = (guests - 1).clamp(1, 20);
                      pickedTable = null; // вместимость изменилась — выбор стола сбрасываем
                    }),
                    icon: const Icon(Icons.remove_circle_outline),
                  ),
                  Text('$guests', style: const TextStyle(fontSize: 16)),
                  IconButton(
                    onPressed: () => setLocal(() {
                      guests = (guests + 1).clamp(1, 20);
                      pickedTable = null;
                    }),
                    icon: const Icon(Icons.add_circle_outline),
                  ),
                ],
              ),
              TextButton.icon(
                onPressed: () async {
                  final picked = await showTimePicker(context: ctx, initialTime: time);
                  if (picked != null) {
                    setLocal(() {
                      time = picked;
                      pickedTable = null; // время изменилось — стол мог освободиться/занят
                    });
                  }
                },
                icon: const Icon(Icons.schedule),
                label: Text('Время: ${time.format(ctx)}'),
              ),
              TextButton.icon(
                onPressed: () async {
                  final start = DateTime(_day.year, _day.month, _day.day, time.hour, time.minute);
                  final t = await _pickTableOnMap(
                    start: start,
                    durationMinutes: 90,
                    guestsCount: guests,
                  );
                  if (t != null) setLocal(() => pickedTable = t);
                },
                icon: const Icon(Icons.table_restaurant),
                label: Text(pickedTable == null
                    ? 'Стол: подберём автоматически'
                    : 'Стол: ${pickedTable!.name}'),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(
              onPressed: () {
                // Без номера бронь не создаём: по нему её подтверждают и
                // ищут опаздывающего гостя.
                if (!ReservationService.phoneLooksValid(phoneCtrl.text)) {
                  setLocal(() => phoneError = 'Без номера бронь не создаётся');
                  return;
                }
                Navigator.pop(ctx, true);
              },
              child: const Text('Создать'),
            ),
          ],
        ),
      ),
    );

    if (ok != true) return;
    final start = DateTime(_day.year, _day.month, _day.day, time.hour, time.minute);
    final phone = _normalizePhone(phoneCtrl.text.trim());

    // Если гость уже ставил себе телефон в приложении гостя — находим его
    // профиль и привязываем бронь к нему: тогда она сразу появится в его
    // приложении и придёт пуш о подтверждении. Если профиля ещё нет —
    // бронь всё равно создаётся, просто без привязки (гость не увидит её
    // в приложении, пока не зарегистрируется тем же номером).
    final existingClient = phone.isEmpty ? null : await _guestLink.findByPhone(phone);

    await _guard(() async {
      await _service.create(ReservationModel(
        id: '',
        clientUid: existingClient?.uid ?? '',
        guestName: nameCtrl.text.trim().isEmpty ? 'Гость' : nameCtrl.text.trim(),
        phone: phone,
        guestsCount: guests,
        tableId: pickedTable?.id ?? '',
        tableName: pickedTable?.name ?? '',
        startTime: start,
        status: ReservationStatus.confirmed,
        source: 'phone',
        handledBy: widget.employee.name,
        createdAt: DateTime.now(),
      ));
    });

    if (existingClient == null && phone.isNotEmpty && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Бронь создана. Гость не найден в приложении — '
            'уведомление не отправлено, покажется только при входе тем же номером.'),
      ));
    }
  }

  /// Приводит номер к формату, в котором он хранится в профиле гостя
  /// (приложение гостя использовало Firebase Phone Auth — там номер всегда
  /// в E.164: +7XXXXXXXXXX). Без этого поиск по строке findByPhone почти
  /// никогда не совпадёт с тем, что ввёл сотрудник.
  String _normalizePhone(String raw) {
    var digits = raw.replaceAll(RegExp(r'[^0-9+]'), '');
    if (digits.isEmpty) return '';
    if (digits.startsWith('+7')) return digits;
    if (digits.startsWith('8') && digits.length == 11) return '+7${digits.substring(1)}';
    if (digits.startsWith('7') && digits.length == 11) return '+$digits';
    if (digits.startsWith('9') && digits.length == 10) return '+7$digits';
    return digits.startsWith('+') ? digits : '+$digits';
  }

  Future<void> _pickDay() async {
    final picked = await askDay(
      context: context,
      initialDate: _day,
      firstDate: DateTime.now().subtract(const Duration(days: 30)),
      lastDate: DateTime.now().add(const Duration(days: 120)),
    );
    if (picked != null) setState(() => _day = picked);
  }

  String _fmtDay(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';

  String _fmtTime(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}
