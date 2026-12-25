import '../../services/ware_break.dart';
import '../../widgets/ware_break_sheet.dart';
import '../../services/app_scope.dart';
import '../../services/wallet_service.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import '../../services/staff_perms.dart';
import '../../utils/hourly.dart';
import '../../utils/serve_marks.dart';
import '../../build_info.dart';
import '../../widgets/hold_to_remove.dart';
import 'package:flutter/services.dart';
import '../../models/employee.dart';
import '../../models/table_model.dart';
import '../../models/session_model.dart';
import '../../services/audit_log_service.dart';
import '../../services/firestore_service.dart';
import '../../services/kitchen_cancel_print.dart';
import '../../services/kitchen_print.dart';
import '../../services/printer_service.dart';
import '../../widgets/printer_issue_snack.dart';
import '../../widgets/delivery_order_card.dart';
import '../../widgets/move_table_picker.dart';
import '../../models/reservation_model.dart';
import '../../services/reservation_service.dart';
import '../../widgets/void_item_dialog.dart';
import '../../widgets/order_note_sheet.dart';
import '../../widgets/table_checks_sheet.dart';
import '../../widgets/timer_display.dart';
import '../../widgets/clock_ticker.dart';
import '../../theme/app_colors.dart';
import '../../utils/courses.dart';
import '../../utils/constants.dart';
import 'menu_selection_screen.dart';
import 'payment_screen.dart';
import 'split_bill_screen.dart';
import '../../utils/table_label.dart';
import '../../services/venue_service.dart';
import '../../utils/human_error.dart';
import '../../utils/service_charge.dart';
import '../../utils/table_deposit.dart';
import '../../widgets/table_ai_tips_bar.dart';
import '../../widgets/serve_mark.dart';
import '../../widgets/table_tips_card.dart';
import '../../utils/money.dart';
import '../../utils/kitchen_slips.dart';
import '../../utils/time_cafe.dart';
import '../../utils/parse.dart';
import '../../widgets/data_wait.dart';

class TableDetailScreen extends StatefulWidget {
  final TableModel table;
  final Employee employee;

  /// Конкретный чек за столом, который нужно открыть. Если null (и на
  /// столе есть открытые чеки), экран сам выберет первый из них — но
  /// сотрудник сможет переключиться на другой через кнопку "Чеки за столом".
  final String? sessionId;

  const TableDetailScreen({
    super.key,
    required this.table,
    required this.employee,
    this.sessionId,
  });

  @override
  State<TableDetailScreen> createState() => _TableDetailScreenState();
}

class _TableDetailScreenState extends State<TableDetailScreen> {
  /// «Начать сеанс» — про кальян; в ресторане и кафе стол просто открывают.
  String get _startLabel => VenueService.instance.terms.isHookah ? 'Начать сеанс' : 'Открыть стол';
  final _fs = FirestoreService();
  // Чек стола не найден в базе — через 5 с стол освобождается (SaaS).
  Timer? _missingTimer;
  bool _busy = false;
  bool _sending = false;
  String? _sessionId;

  /// Карточка вошедшего сотрудника из базы — живая: админ поменял
  /// должность (например, сделал кальянщиком) — «Перезабивка» появляется
  /// сразу, без повторного входа. Пока не пришла — та, что была при входе.
  Employee? _me;
  StreamSubscription<List<Employee>>? _meSub;

  /// В заведении ведут посуду — есть кнопка «Бой посуды».
  bool _hasWare = false;

  @override
  void initState() {
    super.initState();
    _sessionId = widget.sessionId;
    refreshPrintFlags().then((_) {
      if (mounted) setState(() {});
    });
    WareBreak.available().then((v) {
      if (v && mounted) setState(() => _hasWare = true);
    });
    _meSub = _fs.employeesStream().listen((list) {
      final fresh = list.where((e) => e.id == widget.employee.id).firstOrNull;
      final cur = _me ?? widget.employee;
      if (fresh != null && mounted && (fresh.position != cur.position || fresh.role != cur.role)) {
        setState(() => _me = fresh);
      }
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _meSub?.cancel();
    _missingTimer?.cancel();
    super.dispose();
  }

  void _showError(Object e) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString())));
  }

  Future<void> _startSession() async {
    final start = await _askGuestTag();
    if (start == null) return; // отменили диалог
    final (guestTag, guests) = start;

    setState(() => _busy = true);
    try {
      final id = await _fs.openSession(
        table: widget.table,
        employeeName: widget.employee.name,
        employeeId: widget.employee.id,
        guestTag: guestTag,
        guests: guests,
        durationMinutes: AppConstants.sessionMinutes,
      );
      if (mounted) setState(() => _sessionId = id);
    } on TableFullException catch (e) {
      _showError(e);
    } catch (e) {
      _showError('Не удалось начать сеанс — проверьте интернет');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Имя гостя, чтобы на плитке зала было видно, кто сидит за столом —
  /// не только таймер, и сколько гостей (по ним тайм-кафе считает время).
  /// Имя необязательное: подтвердить можно и пустым.
  /// Возвращает null, если сотрудник закрыл диалог кнопкой «Отмена».
  Future<(String, int)?> _askGuestTag() async {
    final ctrl = TextEditingController();
    var guests = 1;
    final result = await showDialog<(String, int)>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          scrollable: true,
          title: const Text('Кто за столом?'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            TextField(
              controller: ctrl,
              autofocus: true,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(
                labelText: 'Имя гостя (необязательно)',
                hintText: 'Например, Константин',
              ),
              onSubmitted: (v) => Navigator.pop(ctx, (v.trim(), guests)),
            ),
            const SizedBox(height: 16),
            const Text('Сколько гостей'),
            const SizedBox(height: 6),
            _GuestsStepper(value: guests, onChanged: (v) => set(() => guests = v)),
          ]),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, (ctrl.text.trim(), guests)),
              child: Text(_startLabel),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    return result;
  }

  /// Поменять число гостей за столом (пришли ещё, кто-то ушёл).
  Future<void> _editGuests(SessionModel session) async {
    var n = session.guests > 0 ? session.guests : TimeCafe.guestsIn(session);
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: const Text('Сколько гостей за столом'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            _GuestsStepper(value: n, onChanged: (v) => set(() => n = v)),
            if (TimeCafe.hasLine(session)) ...[
              const SizedBox(height: 10),
              Text('Время тайм-кафе в счёте пересчитается на это число гостей.',
                  style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
            ],
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, n), child: const Text('Сохранить')),
          ],
        ),
      ),
    );
    if (picked == null) return;
    try {
      await _fs.setGuests(session, picked);
    } catch (e) {
      _showError('Не удалось сохранить число гостей — проверьте интернет');
    }
  }

  Future<void> _refill(SessionModel session, bool unlimited) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        scrollable: true,
        title: const Text('Перезабивка'),
        content: Text(unlimited
            // Стол без ограничения времени: таймер не трогаем — только
            // отмечаем перезабивку и заново запускаем напоминание про угли.
            ? 'Отметить перезабивку? Напоминание про угли начнётся заново, '
                'время стола не ограничивается.'
            : 'Сбросить таймер и начать новые '
                '${AppConstants.formatSessionDuration(AppConstants.sessionMinutes)}?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Перезабить')),
        ],
      ),
    );
    if (confirm == true) {
      try {
        await _fs.refillSession(session.id,
            tableId: session.tableId,
            durationMinutes: unlimited ? AppConstants.unlimitedSessionMinutes : AppConstants.sessionMinutes);
      } catch (e) {
        _showError('Не удалось отметить перезабивку — проверьте интернет');
      }
    }
  }

  /// Разделить счёт — см. SplitBillScreen. Перенесли позиции в новый чек —
  /// предлагаем сразу к нему перейти.
  Future<void> _splitBill(TableModel t, SessionModel session) async {
    if (session.orderItems.isEmpty) {
      _showError('Сначала добавьте позиции в заказ');
      return;
    }
    final newId = await Navigator.of(context).push<String>(MaterialPageRoute(
      builder: (_) => SplitBillScreen(session: session, table: t, employee: widget.employee),
    ));
    if (newId == null || !mounted) return;
    if (newId == session.id) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Счета объединены')));
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: const Text('Счёт разделён — создан отдельный чек'),
      action: SnackBarAction(
          label: 'Открыть',
          onPressed: () {
            if (mounted) setState(() => _sessionId = newId);
          }),
    ));
  }

  /// «Время»: добавить или убавить минуты к сеансу. Одно нажатие —
  /// сразу применяется, в подсказке видно, до скольки теперь стол.
  Future<void> _extend(SessionModel session) async {
    final choice = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _TimeAdjustSheet(plannedEnd: session.plannedEnd, startTime: session.startTime),
    );
    if (choice == null) return;
    try {
      await _fs.extendSession(session.id, session.plannedEnd, choice, tableId: session.tableId);
      // Таймер уменьшили — в журнал (антифрод, видеоконтроль TABLE_TIMER_MANIPULATION).
      if (kSaasMode && choice < 0) {
        unawaited(AuditLogService.instance.timerChanged(
            employeeName: (_me ?? widget.employee).name,
            sessionId: session.id,
            minutes: choice,
            tableName: session.tableName,
            tableId: session.tableId));
      }
      if (!mounted) return;
      final end = session.plannedEnd.add(Duration(minutes: choice));
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('${choice > 0 ? '+$choice' : '−${-choice}'} мин · стол до ${_hhmm(end)}'),
        duration: const Duration(seconds: 2),
      ));
    } catch (e) {
      _showError('Не удалось изменить время — проверьте интернет');
    }
  }

  static String _hhmm(DateTime d) => '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  /// Тайм-кафе: сколько гостей платят за время и сколько с каждого. Сумма
  /// по тарифу подставлена — её можно поправить (скидка, договорились).
  Future<(int, double?)?> _askTime(SessionModel session) {
    final sat = TimeCafe.sat(session.startTime);
    final calc = TimeCafe.costPerGuest(sat);
    final sumCtrl = TextEditingController(text: calc.toStringAsFixed(0));
    var n = TimeCafe.hasLine(session) ? TimeCafe.guestsIn(session) : (session.guests > 0 ? session.guests : 1);
    return showDialog<(int, double?)>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, set) {
        final per = parseNumber(sumCtrl.text.replaceAll(',', '.').trim());
        return AlertDialog(
          scrollable: true,
          title: const Text('Время в счёт'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
                'За столом ${TimeCafe.durationLabel(TimeCafe.billedMinutes(sat))} · по тарифу ${calc.toStringAsFixed(0)} ₽ за гостя',
                style: TextStyle(color: AppColors.textMuted)),
            const SizedBox(height: 14),
            const Text('Сколько гостей платят за время'),
            const SizedBox(height: 6),
            _GuestsStepper(value: n, onChanged: (v) => set(() => n = v)),
            const SizedBox(height: 10),
            TextField(
              controller: sumCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              onChanged: (_) => set(() {}),
              decoration: const InputDecoration(labelText: 'Сумма за гостя, ₽'),
            ),
            const SizedBox(height: 8),
            Text(
                per == null || per < 0
                    ? 'Введите сумму'
                    : 'Итого за время: ${(per.roundToDouble() * n).toStringAsFixed(0)} ₽',
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(
              onPressed: per == null || per < 0
                  ? null
                  : () => Navigator.pop(ctx, (n, per.roundToDouble() == calc ? null : per)),
              child: const Text('В счёт'),
            ),
          ],
        );
      }),
    ).whenComplete(sumCtrl.dispose);
  }

  /// «Время в счёт»: строка со временем за столом, повторно — пересчёт.
  Future<bool> _addTime(SessionModel session) async {
    final r = await _askTime(session);
    if (r == null) return false;
    final (guests, perGuest) = r;
    try {
      final sat = TimeCafe.sat(session.startTime);
      await _fs.setTimeCafeLine(session.id, sat, guests, perGuest: perGuest);
      if (mounted) {
        final sum = (perGuest ?? TimeCafe.costPerGuest(sat)).roundToDouble() * guests;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(
              'Время в счёте: ${TimeCafe.durationLabel(TimeCafe.billedMinutes(sat))} · ${sum.toStringAsFixed(0)} ₽'),
          duration: const Duration(seconds: 2),
        ));
      }
      return true;
    } catch (e) {
      _showError('Не удалось добавить время — проверьте интернет');
      return false;
    }
  }

  /// «Закрыть стол» открывает PaymentScreen — закрытие происходит там.
  /// Тайм-кафе: время в счёте пересчитывается на момент оплаты, а если его
  /// не добавляли — спрашиваем.
  Future<void> _openPayment(SessionModel session, {bool takeaway = false}) async {
    if (TimeCafe.ready && !takeaway) {
      if (TimeCafe.hasLine(session)) {
        // Время в счёте — на момент оплаты; сумму, поправленную вручную, не трогаем.
        final manual = session.orderItems.any((i) => i.menuItemId == TimeCafe.lineId && i.name.endsWith(' · вручную'));
        if (!manual) {
          try {
            await _fs.setTimeCafeLine(session.id, TimeCafe.sat(session.startTime), TimeCafe.guestsIn(session));
          } catch (_) {}
        }
      } else {
        final add = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Добавить время в счёт?'),
            content: Text(
                'Гости за столом ${TimeCafe.durationLabel(TimeCafe.billedMinutes(TimeCafe.sat(session.startTime)))}. '
                'Тайм-кафе включено, а время ещё не добавлено в счёт.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Без времени')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Добавить время')),
            ],
          ),
        );
        if (add == null || !mounted) return;
        if (add && !await _addTime(session)) return;
      }
      final fresh = await _fs.sessionStream(session.id).first.catchError((_) => null);
      if (fresh != null) session = fresh;
      if (!mounted) return;
    }
    // Процент за обслуживание (SaaS) — по счёту на момент оплаты.
    if (ServiceCharge.ready || session.orderItems.any((i) => ServiceCharge.isLine(i) || i.hourly)) {
      session = await _withServiceLine(session);
      if (!mounted) return;
    }
    // Депозит стола (SaaS): недобор в счёт, если он сгорает.
    var tableDeposit = 0.0;
    if (kSaasMode && WalletSettings.tableDepositOn && !session.isTakeaway) {
      try {
        tableDeposit = await _fs.syncTableDepositLine(session.id, session.tableId);
        if (tableDeposit > 0 || session.orderItems.any(TableDeposit.isLine)) {
          final fresh = await _fs.sessionStream(session.id).first.timeout(const Duration(seconds: 6));
          if (fresh != null) session = fresh;
        }
      } catch (_) {
        // Без связи — оплата как обычно, без депозита стола.
      }
      if (!mounted) return;
    }
    final paySession = session;
    final done = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
          builder: (_) => PaymentScreen(
              session: paySession,
              tableDeposit: tableDeposit,
              employeeId: (_me ?? widget.employee).id,
              employeeName: (_me ?? widget.employee).name)),
    );
    if (done == true && mounted) Navigator.pop(context);
  }

  /// Пересчитать строку «Обслуживание» в чеке и вернуть свежий чек.
  Future<SessionModel> _withServiceLine(SessionModel session) async {
    try {
      await _fs.syncServiceLine(session.id);
      final fresh = await _fs.sessionStream(session.id).first.timeout(const Duration(seconds: 6));
      if (fresh != null) return fresh;
    } catch (_) {
      // Без связи строка пересчитана по копии в памяти — показываем, что есть.
    }
    return session;
  }

  /// Нажатие на строку «Обслуживание»: гость отказался — строка уходит из
  /// счёта и больше не появляется (ст. 16 ЗоЗПП: навязывать нельзя).
  Future<void> _serviceLineTap(SessionModel session) async {
    final off = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${ServiceCharge.title} ${ServiceCharge.percentLabel(ServiceCharge.percent)}'),
        content: const Text('Процент пересчитывается сам, когда меняется заказ. '
            'Если гость отказался от него, уберите строку — в этот счёт она больше не добавится.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Закрыть')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Гость отказался')),
        ],
      ),
    );
    if (off != true) return;
    try {
      await _fs.setServiceOff(session.id, true);
    } catch (e) {
      _showError('Не удалось убрать: ${humanError(e, lower: true)}');
    }
  }

  static String _hhmmOr(DateTime? t) => t == null ? '—' : _hhmm(t);

  /// Почасовая услуга: сколько идёт и «Остановить время» (гости ушли).
  Future<void> _hourlyTap(SessionModel session, OrderItem i) async {
    final now = HourlyLines.now();
    final mins = i.since == null ? 0 : now.difference(i.since!).inMinutes;
    final hours = i.since == null ? i.qty : HourlyLines.hoursFor(i.since!, now);
    final stop = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(i.name),
        content: Text('Начало: ${_hhmmOr(i.since)} · идёт ${mins ~/ 60} ч ${mins % 60} мин.\n'
            'К оплате сейчас: $hours ч × ${_money(i.price)} = ${_money(i.price * (hours > i.qty ? hours : i.qty))}.\n\n'
            'Следующий час касса добавит сама (через ${HourlyLines.grace.inMinutes} мин после конца часа). '
            'Гости ушли — остановите время, дальше сумма не растёт.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Закрыть')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Остановить время')),
        ],
      ),
    );
    if (stop != true) return;
    try {
      await _fs.stopHourly(session.id, i.lineId);
    } catch (e) {
      _showError('Не удалось остановить: ${humanError(e, lower: true)}');
    }
  }

  Future<void> _serviceBack(SessionModel session) async {
    try {
      await _fs.setServiceOff(session.id, false);
    } catch (e) {
      _showError('Не удалось вернуть: ${humanError(e, lower: true)}');
    }
  }

  Future<void> _applyCard(String sessionId) async {
    final me = _me ?? widget.employee;
    if (!await StaffPerms.ensure(context, employeeId: me.id, key: StaffPerms.discount, employeeName: me.name)) return;
    if (!mounted) return;
    final controller = TextEditingController();
    final number = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        scrollable: true,
        title: const Text('Скидочная карта'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(hintText: 'Номер карты'),
          autofocus: true,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(context, controller.text.trim()), child: const Text('Применить')),
        ],
      ),
    );
    if (number == null || number.isEmpty) return;
    try {
      final card = await _fs.findCardByNumber(number);
      if (card == null) {
        _showError('Карта не найдена или деактивирована');
        return;
      }
      await _fs.applyDiscountCard(sessionId, card);
      if (kSaasMode) {
        unawaited(AuditLogService.instance.discountApplied(
            employeeName: (_me ?? widget.employee).name,
            sessionId: sessionId,
            percent: card.discountPercent,
            cardNumber: card.cardNumber));
      }
    } catch (e) {
      _showError('Не удалось применить карту — проверьте интернет');
    }
  }

  /// Открывает диалог для установки/смены подписи чека (кто сидит за
  /// столом) — показывается затем прямо на плитке стола на карте зала.
  Future<void> _editGuestTag(SessionModel session) async {
    final controller = TextEditingController(text: session.guestTag);
    final tag = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        scrollable: true,
        title: const Text('Кто сидит за столом'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 24,
          decoration: const InputDecoration(hintText: 'Например: Аня, Компания у окна'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(context, controller.text.trim()), child: const Text('Сохранить')),
        ],
      ),
    );
    if (tag == null) return;
    try {
      await _fs.setGuestTag(session.id, tag, tableId: session.tableId);
    } catch (e) {
      _showError('Не удалось сохранить подпись — проверьте интернет');
    }
  }

  /// Пересадка гостя за другой стол: показывает карту зала со свободными
  /// (и не заполненными до лимита) столами, переносит открытый чек на
  /// выбранный стол вместе со всем заказом, таймером и историей.
  Future<void> _moveTable(SessionModel session, TableModel currentTable) async {
    final me = _me ?? widget.employee;
    if (!await StaffPerms.ensure(context, employeeId: me.id, key: StaffPerms.move, employeeName: me.name)) return;
    if (!mounted) return;
    final target = await Navigator.of(context).push<TableModel>(
      MaterialPageRoute(
        builder: (_) => kSaasMode
            ? _MoveTableScreenSaas(currentTable: currentTable, fs: _fs, plannedEnd: session.plannedEnd)
            : _MoveTableScreen(currentTable: currentTable, fs: _fs),
      ),
    );
    if (target == null) return;
    try {
      await _fs.moveSessionToTable(
        sessionId: session.id,
        fromTableId: currentTable.id,
        toTableId: target.id,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Гость пересажен за стол «${target.name}»')),
        );
        Navigator.pop(context);
      }
    } on TableFullException catch (e) {
      _showError(e);
    } catch (e) {
      _showError('Не удалось пересадить: ${humanError(e, lower: true)}');
    }
  }

  Future<void> _removeCard(String sessionId) async {
    try {
      await _fs.applyDiscountCard(sessionId, null);
    } catch (e) {
      _showError('Не удалось убрать скидку — проверьте интернет');
    }
  }

  /// «Пожелание» под строкой заказа: есть — показываем его, нет —
  /// неприметная ссылка «+ пожелание».
  Widget _noteLink(String sessionId, OrderItem i) {
    final has = i.note.isNotEmpty;
    if (kSaasMode) {
      return _LineChip(
        icon: has ? Icons.edit_note_rounded : Icons.add_rounded,
        text: has ? i.note : 'пожелание',
        color: has ? AppColors.brass : null,
        onTap: () => _editNote(sessionId, i),
      );
    }
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () => _editNote(sessionId, i),
      child: Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(has ? Icons.edit_note : Icons.add, size: 16, color: has ? AppColors.brass : AppColors.textMuted),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                has ? i.note : 'пожелание',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  color: has ? AppColors.brass : AppColors.textMuted,
                  fontStyle: has ? FontStyle.italic : FontStyle.normal,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// «Подать позже» / «ждёт команды» под строкой заказа.
  Widget _holdLink(String sessionId, OrderItem i) => InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: () async {
          try {
            await _fs.setOrderItemHold(sessionId, i.lineId, !i.hold);
          } catch (e) {
            _showError('Не удалось изменить подачу: ${humanError(e, lower: true)}');
          }
        },
        child: Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(i.hold ? Icons.pause_circle_filled : Icons.schedule,
                  size: 16, color: i.hold ? AppColors.warning : AppColors.textMuted),
              const SizedBox(width: 4),
              Text(i.hold ? 'ждёт команды' : 'подать позже',
                  style: TextStyle(
                      fontSize: 13,
                      color: i.hold ? AppColors.warning : AppColors.textMuted,
                      fontWeight: i.hold ? FontWeight.w600 : FontWeight.normal)),
            ],
          ),
        ),
      );

  /// SaaS: «подать позже» у строки. Нажатие: ждёт → 3-я подача → 4-я → сразу.
  /// Ждущие строки кухня видит в «Следом», но не готовит.
  Widget _courseLink(String sessionId, OrderItem i) {
    final c = i.course >= 2 ? i.course : (i.hold ? 2 : 0);
    final waiting = i.hold;
    return _LineChip(
      icon: waiting ? Icons.pause_circle_filled : Icons.layers_outlined,
      text: !waiting ? 'подать позже' : (c == 2 ? 'подадим позже' : courseLabel(c)),
      color: waiting ? AppColors.warning : null,
      onTap: () async {
        try {
          await _fs.setOrderItemCourse(sessionId, i.lineId, waiting ? nextCourseTap(c) : 2);
        } catch (e) {
          _showError('Не удалось изменить подачу: ${humanError(e, lower: true)}');
        }
      },
    );
  }

  /// Плашка «Ждут команды: N шт.» с кнопкой «Подать» — следующий курс.
  Widget _heldStrip(SessionModel session) {
    final n = session.orderItems.where((i) => i.hold).fold<int>(0, (a, i) => a + i.qty);
    if (n == 0) return const SizedBox.shrink();
    if (kSaasMode) return _courseStrip(session);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
        decoration: BoxDecoration(
          color: AppColors.wash(AppColors.warning, 0.10),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.warning.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            Icon(Icons.pause_circle_outline, size: 20, color: AppColors.warning),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Ждут команды: $n шт.', style: const TextStyle(fontWeight: FontWeight.w600)),
                  Text('следующий курс — кухня его пока не видит',
                      style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
                ],
              ),
            ),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 40), padding: const EdgeInsets.symmetric(horizontal: 14)),
              onPressed: () => _fireHeld(session),
              icon: const Icon(Icons.play_arrow_rounded, size: 20),
              label: const Text('Подать'),
            ),
          ],
        ),
      ),
    );
  }

  /// SaaS: «Подать позже · 3 шт.», ниже — что именно и что дальше, кнопка «Готовить».
  Widget _courseStrip(SessionModel session) {
    final byCourse = heldByCourse(session.orderItems);
    final first = byCourse.keys.first;
    final lines = byCourse[first]!;
    final n = lines.fold<int>(0, (a, i) => a + i.qty);
    final later = byCourse.keys.skip(1).map(courseLabel).join(', ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
        decoration: BoxDecoration(
          color: AppColors.wash(AppColors.warning, 0.10),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.warning.withValues(alpha: 0.35)),
        ),
        child: Row(children: [
          Icon(Icons.layers_outlined, size: 20, color: AppColors.warning),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${first == 2 ? 'Подать позже' : courseLabel(first)} · $n шт.', style: const TextStyle(fontWeight: FontWeight.w600)),
              Text(lines.map((i) => i.qty > 1 ? '${i.name} ×${i.qty}' : i.name).join(', '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
              if (later.isNotEmpty)
                Text('потом: $later', style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
            ]),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            style: FilledButton.styleFrom(
                minimumSize: const Size(0, 44), padding: const EdgeInsets.symmetric(horizontal: 14)),
            onPressed: () => _fireHeld(session),
            icon: const Icon(Icons.play_arrow_rounded, size: 20),
            // Не «Подать»: рядом «Подать всё» — отметка, что блюда уже у гостя.
            label: const Text('Готовить'),
          ),
        ]),
      ),
    );
  }

  Future<void> _fireHeld(SessionModel session) async {
    var fired = 0;
    try {
      if (kSaasMode) {
        fired = await _fs.fireNextCourse(session.id);
      } else {
        await _fs.fireHeldItems(session.id);
      }
    } catch (e) {
      _showError('Не удалось подать: ${humanError(e, lower: true)}');
      return;
    }
    // SaaS: «Готовить» — уже команда официанта, вторая кнопка не нужна. Кухня
    // без экрана узнаёт о блюде только с бумаги: бегунок печатаем сразу. То,
    // что ждёт «На кухню», остаётся ждать (см. OrderItem.unsent).
    if (kSaasMode && fired >= 2 && printKitchenTickets && mounted) {
      final fresh = await _fs
          .sessionStream(session.id)
          .firstWhere((s) => s == null || !s.orderItems.any((i) => i.hold && courseOf(i) <= fired))
          .timeout(const Duration(seconds: 8))
          .catchError((_) => null);
      if (!mounted) return;
      if (fresh != null && printableSlips(fresh).isNotEmpty) return _printTickets(fresh);
    }
    // Бегунки сразу — если так настроено в «Интеграциях».
    if (!kSaasMode && printKitchenTickets && printKitchenAuto && mounted) {
      final fresh = await _fs.sessionStream(session.id).first;
      if (fresh != null && mounted) await _sendToKitchen(fresh, auto: true);
    } else if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(kSaasMode
              ? (fired >= 2 ? 'Отправлено — уже готовят' : 'Ждущих блюд нет')
              : 'Подано — позиции ушли в цеха')));
    }
  }

  Future<void> _editNote(String sessionId, OrderItem i) async {
    final note = await showOrderNoteSheet(context, i);
    if (note == null || note == i.note || !mounted) return;
    try {
      await _fs.setOrderItemNote(sessionId, i.lineId, note);
    } catch (e) {
      _showError('Не удалось сохранить пожелание: ${humanError(e, lower: true)}');
    }
  }

  /// Плашка «Новое в заказе» с кнопкой «На кухню» — когда в «Интеграциях»
  /// включены бегунки и есть позиции, которые ещё не печатали.
  Widget _kitchenStrip(SessionModel session) {
    final drafts = kitchenDraftCount(session);
    // SaaS: напоминание «бегунок не печатали» — только по цехам со своим
    // принтером; нет принтера — плашки нет.
    final only = kSaasMode ? stationHasPrinter : null;
    final n = drafts + (printKitchenTickets ? kitchenUnsentCount(session, only: only) : 0);
    if (n == 0) return const SizedBox.shrink();
    // SaaS: кнопка и подпись называют цех — кальян не «на кухню».
    final st = kSaasMode ? kitchenPendingStations(session, unsent: printKitchenTickets, only: only) : <String>{};
    final who = kSaasMode ? stationsWho(st) : 'кухня и бар';
    final verb = who.contains(' и ') || who.contains(',') ? 'не видят' : 'не видит';
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
        decoration: BoxDecoration(
          color: AppColors.wash(AppColors.brass, 0.10),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.brass.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            Icon(Icons.receipt_long_outlined, size: 20, color: AppColors.brass),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Новое в заказе: $n шт.', style: const TextStyle(fontWeight: FontWeight.w600)),
                  Text(drafts > 0 ? '$who ещё $verb — проверьте и отправьте' : 'бегунок ещё не печатали',
                      style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
                ],
              ),
            ),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 40), padding: const EdgeInsets.symmetric(horizontal: 14)),
              onPressed: _sending ? null : () => _sendToKitchen(session),
              icon: _sending
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.print_outlined, size: 18),
              label: Text(kSaasMode ? sendButtonLabel(st) : 'На кухню'),
            ),
          ],
        ),
      ),
    );
  }

  /// Печатает бегунки на новые позиции — каждый цех на свой принтер
  /// (кухня — на кухонный, бар — на барный, кальяны — на принтер
  /// кальянщика или барный, иначе на чековый) —
  /// и отмечает отправленным только то, что напечаталось: не вышел бегунок
  /// бара — его позиции остаются в «Новое в заказе», кухня не повторится.
  Future<void> _sendToKitchen(SessionModel session, {bool auto = false}) async {
    if (_sending) return;
    // «Только по кнопке»: сначала отдаём ждущие позиции кухне и бару, потом
    // печатаем на них бегунок (если бегунки включены).
    final where = kSaasMode ? stationsWhere(kitchenPendingStations(session)) : 'на кухню и в бар';
    if (kitchenDraftCount(session) > 0) {
      setState(() => _sending = true);
      var n = 0;
      try {
        n = await _fs.releaseDrafts(session.id);
      } catch (e) {
        if (mounted) {
          setState(() => _sending = false);
          _showError('Не удалось отправить $where: ${humanError(e, lower: true)}');
        }
        return;
      }
      if (!mounted) return;
      setState(() => _sending = false);
      if (!printKitchenTickets) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Отправлено $where: $n шт.')));
        return;
      }
      // Поток сначала отдаёт прежний снимок счёта, где позиции ещё «ждут
      // кнопки», — по нему бегунок пустой, и печаталось только со второго
      // нажатия. Ждём снимок, где позиции уже ушли в работу.
      final fresh = await _fs
          .sessionStream(session.id)
          .firstWhere((s) => s == null || kitchenDraftCount(s) == 0)
          .timeout(const Duration(seconds: 8))
          .catchError((_) => null);
      if (!mounted) return;
      if (fresh == null) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Отправлено $where: $n шт. Бегунок — нажмите кнопку отправки ещё раз.')));
        return;
      }
      session = fresh;
    }
    await _printTickets(session, auto: auto);
  }

  /// Печать бегунков на то, что уже в работе; что вышло — сообщением.
  Future<void> _printTickets(SessionModel session, {bool auto = false}) async {
    final slips = printableSlips(session);
    if (slips.isEmpty) return;
    setState(() => _sending = true);
    final r = await printSlips(_fs, session.id, slips);
    final printed = r.printed, failed = r.failed;
    if (r.noPrinter) {
      if (!mounted) return;
      setState(() => _sending = false);
      if (!auto) {
        if (kSaasMode) {
          showPrinterIssue(context, 'Принтер цеха не подключён',
              detail: 'Админ → «Интеграции» → принтеры цехов (кухня, бар, кальяны)', setup: true);
        } else {
          _showError('Принтер не подключён. Подключите его в «Интеграциях» — Bluetooth или Wi‑Fi.');
        }
      }
      return;
    }
    if (mounted) {
      setState(() => _sending = false);
      final ok = printed.map((s) => s.title.toLowerCase()).join(', ');
      final text = failed.isEmpty
          ? 'Бегунок напечатан: $ok'
          : '${ok.isEmpty ? '' : 'Напечатано: $ok. '}Не напечаталось: ${failed.join(', ')} — нажмите кнопку отправки ещё раз.';
      if (kSaasMode && failed.isNotEmpty) {
        final id = session.id;
        showPrinterIssue(context, 'Не напечаталось: ${failed.join(', ')}',
            detail: 'Заказ сохранён, на бумаге его ещё нет', retry: () => reprintSlips(id));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
      }
    }
  }

  /// Предчек — счёт гостю до оплаты на чековом принтере кассы.
  Future<void> _printPrecheck(SessionModel session) async {
    final me = _me ?? widget.employee;
    if (!await StaffPerms.ensure(context, employeeId: me.id, key: StaffPerms.precheck, employeeName: me.name)) return;
    if (!mounted) return;
    final printer = activeReceiptPrinter;
    if (printer == null) {
      if (kSaasMode) {
        showPrinterIssue(context, 'Чековый принтер не подключён', detail: 'Админ → «Интеграции» → «Чековый принтер»', setup: true);
      } else {
        _showError('Чековый принтер не подключён. Подключите его в «Интеграциях» — Bluetooth или Wi‑Fi.');
      }
      return;
    }
    if (session.orderItems.isEmpty) {
      _showError('В счёте пока ничего нет');
      return;
    }
    if (ServiceCharge.ready || session.orderItems.any((i) => ServiceCharge.isLine(i) || i.hourly)) {
      session = await _withServiceLine(session);
      if (!mounted) return;
    }
    Future<void> Function()? again;
    try {
      final data = PrecheckData(
        venueName: VenueService.instance.cached.name.trim(),
        tableName: session.tableName,
        guestTag: session.guestTag,
        waiter: session.employeeName,
        at: DateTime.now(),
        lines: [for (final i in session.orderItems) PrecheckLine(i.displayName, i.qty, i.price)],
        subtotal: session.orderTotal,
        discountPercent: session.discountPercent,
        total: session.totalWithDiscount,
      );
      again = () => (activeReceiptPrinter ?? printer).printPrecheck(data);
      await again();
      // Отметка «предчек был» (SaaS): позиция, убранная после него, — событие видеоконтроля.
      if (kSaasMode && session.precheckAt == null) {
        AppScope.col('sessions').doc(session.id).update(
            {'precheckAt': AuditLogService.nowForLog().millisecondsSinceEpoch}).then((_) {}, onError: (Object _) {});
      }
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Предчек напечатан')));
    } catch (e) {
      if (!mounted) return;
      if (kSaasMode) {
        showPrinterIssue(context, 'Предчек не напечатался', detail: humanError(e), retry: again);
      } else {
        _showError('Не удалось напечатать предчек: ${humanError(e, lower: true)}');
      }
    }
  }

  /// [delta] < 0 приходит только по долгому нажатию «−» (см. _QtyStepper):
  /// случайное касание позицию не уберёт. Любое удаление — в журнал кассы;
  /// то, что уже готовят, — отмена с причиной и PIN администратора.
  Future<void> _changeQty(SessionModel session, OrderItem line, int delta) async {
    final me = _me ?? widget.employee;
    if (delta < 0 &&
        !await StaffPerms.ensure(context, employeeId: me.id, key: StaffPerms.remove, employeeName: me.name)) return;
    if (!mounted) return;
    if (delta > 0 && !await StaffPerms.ensure(context, employeeId: me.id, key: StaffPerms.add, employeeName: me.name))
      return;
    if (!mounted) return;
    final approved = delta < 0 && voidNeedsApproval(line);
    if (approved) {
      final ok = await confirmVoid(context,
          employee: widget.employee,
          line: line,
          sessionId: session.id,
          tableName: session.tableName,
          afterPrecheck: kSaasMode && session.precheckAt != null);
      if (!ok) return;
    }
    if (!mounted) return;
    // Удаление нового (ещё не готовят) — SaaS: причина одним нажатием.
    var reason = '';
    if (kSaasMode && delta < 0 && !approved) {
      final r = await askRemoveReason(context, line, qty: -delta);
      if (r == null || !mounted) return;
      reason = r;
    }
    try {
      await _fs.changeOrderItemQty(session.id, line.lineId, delta, employeeId: widget.employee.id);
      if (delta < 0) {
        unawaited(printKitchenCancel(session, line, -delta, reason: reason, waiter: (_me ?? widget.employee).name)
            .then((problem) {
          if (problem != null && mounted) showPrinterIssue(context, problem, detail: 'Позиция убрана из счёта');
        }));
      }
      if (delta < 0 && !approved) {
        unawaited(AuditLogService.instance.orderItemRemoved(
          employeeName: (_me ?? widget.employee).name,
          sessionId: session.id,
          tableName: session.tableName,
          itemName: line.displayName,
          qty: -delta,
          sum: line.price * -delta,
          afterPrecheck: kSaasMode && session.precheckAt != null,
          tableId: session.tableId,
          reason: reason,
          employeeId: (_me ?? widget.employee).id,
          draft: line.draft >= -delta,
        ));
      }
      if (delta < 0) {
        AuditLogService.instance.noteRemoval(session, line, -delta,
            employeeName: (_me ?? widget.employee).name,
            employeeId: (_me ?? widget.employee).id,
            how: approved ? 'void' : 'remove');
      }
    } catch (e) {
      _showError('Не удалось изменить заказ: ${humanError(e, lower: true)}');
    }
  }

  /// Показывает список всех открытых чеков стола: можно переключиться на
  /// другой чек или открыть новый (если позволяет лимит maxOpenSessions).
  Future<void> _pickAnotherCheck(TableModel t) async {
    final choice = await TableChecksSheet.show(context, table: t, currentId: _sessionId);
    if (choice == null || !mounted) return;
    if (choice == TableChecksSheet.newCheck) {
      await _startSession();
    } else {
      setState(() => _sessionId = choice);
    }
  }

  /// Чек на экране — для вопроса «отправить на кухню?» при выходе.
  SessionModel? _shown;

  /// Выход из счёта, когда позиции ждут кнопки «На кухню»: официант мог
  /// забыть отправить — спрашиваем.
  Future<void> _leave() async {
    final s = _shown;
    final n = s == null ? 0 : kitchenDraftCount(s);
    if (n == 0) {
      if (mounted) Navigator.of(context).pop();
      return;
    }
    final st = kSaasMode ? kitchenPendingStations(s!) : <String>{};
    final label = kSaasMode ? sendButtonLabel(st) : 'На кухню';
    final who = kSaasMode ? stationsWho(st) : 'кухня и бар';
    final verb = who.contains(' и ') || who.contains(',') ? 'не видят' : 'не видит';
    final go = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(kSaasMode ? 'Заказ не отправлен' : 'Заказ не отправлен на кухню'),
        content: Text('В счёте $n шт. ждут кнопки «$label» — $who их ещё $verb.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, 'stay'), child: const Text('Остаться')),
          TextButton(onPressed: () => Navigator.pop(ctx, 'leave'), child: const Text('Выйти без отправки')),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'send'), child: Text(label)),
        ],
      ),
    );
    if (!mounted || go == null || go == 'stay') return;
    if (go == 'send') await _sendToKitchen(s!);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !kitchenByButton,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_leave());
      },
      child: _scaffold(context),
    );
  }

  final _barKey = GlobalKey();
  double _barHeight = 72;

  /// Высота нижней панели вместе с отступом системной полосы (её меняют
  /// шрифт, чаевые, скидка).
  void _measureBar() {
    final box = _barKey.currentContext?.findRenderObject();
    if (!mounted || box is! RenderBox || !box.hasSize) return;
    final h = box.size.height;
    if ((h - _barHeight).abs() > 0.5) setState(() => _barHeight = h);
  }

  Widget _scaffold(BuildContext context) {
    final theme = Theme.of(context);
    // Любое сообщение снизу — над панелью «Итого / Закрыть стол», а не на ней.
    return Theme(
      data: theme.copyWith(
          snackBarTheme: theme.snackBarTheme.copyWith(insetPadding: EdgeInsets.fromLTRB(15, 5, 15, 8 + _barHeight))),
      child: Scaffold(
      appBar: AppBar(title: Text(tableLabel(widget.table.name))),
      // Подписка только на этот стол — изменения других столов экран не
      // перестраивают.
      body: StreamBuilder<TableModel?>(
        stream: _fs.tableStream(widget.table.id),
        builder: (context, tablesSnap) {
          if (tablesSnap.hasError) {
            return Center(
              child: Text('Ошибка соединения: ${humanError(tablesSnap.error, lower: true)}',
                  style: TextStyle(color: AppColors.danger)),
            );
          }
          final t = tablesSnap.data ?? widget.table;

          // _sessionId намеренно не сверяем с activeSessionIds стола: стрим
          // столов отстаёт, и сразу после openSession() новый чек в нём ещё
          // не виден — экран сбросил бы чек и снова показал «Начать сеанс»,
          // а повторное нажатие открыло бы второй чек. Закрытие с другого
          // устройства ловим ниже по статусу самой сессии.
          if (_sessionId == null) return _freeTable(t);

          return StreamBuilder<SessionModel?>(
            stream: _fs.sessionStream(_sessionId!),
            builder: (context, sessSnap) {
              if (sessSnap.hasError) {
                return Center(
                  child: Text('Ошибка соединения: ${humanError(sessSnap.error, lower: true)}',
                      style: TextStyle(color: AppColors.danger)),
                );
              }
              final session = sessSnap.data;
              if (session == null) {
                // Чека нет в базе (удалён, стол «помнит» несуществующий чек):
                // раньше здесь была вечная крутилка. Ждём 5 с (чек мог ещё не
                // дойти) и освобождаем стол (SaaS).
                if (kSaasMode && sessSnap.connectionState == ConnectionState.active) {
                  final missing = _sessionId;
                  _missingTimer ??= Timer(const Duration(seconds: 5), () {
                    _missingTimer = null;
                    if (!mounted || _sessionId != missing) return;
                    unawaited(_fs.repairStaleTables(tableId: t.id));
                    final others = t.activeSessionIds.where((id) => id != missing).toList();
                    setState(() => _sessionId = others.isEmpty ? null : others.first);
                  });
                }
                return const Center(child: CircularProgressIndicator());
              }
              _missingTimer?.cancel();
              _missingTimer = null;
              _shown = session;

              // Чек закрыли (в т.ч. с другого устройства через оплату) —
              // переключаемся на другой открытый чек этого стола или на
              // экран "Начать сеанс". Проверяем по статусу самого документа
              // чека, а не по activeSessionIds стола: это тот же документ,
              // что уже отображается на экране, поэтому здесь нет той
              // задержки, что была бы при сверке с отдельным стримом столов.
              if (session.status != 'active') {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted) return;
                  // Заказ с собой закрыт — назад к залу: соседние заказы
                  // принадлежат другим гостям.
                  if (t.isTakeaway) {
                    Navigator.of(context).maybePop();
                    return;
                  }
                  final others = t.activeSessionIds.where((id) => id != _sessionId).toList();
                  // Стол всё ещё числит закрытый чек — освобождаем его (SaaS).
                  if (kSaasMode && t.activeSessionIds.contains(_sessionId)) {
                    unawaited(_fs.repairStaleTables(tableId: t.id));
                  }
                  setState(() => _sessionId = others.isEmpty ? null : others.first);
                });
                return const Center(child: CircularProgressIndicator());
              }

              return _activeSession(t, session);
            },
          );
        },
      ),
      ),
    );
  }

  /// Свободный стол: одна понятная кнопка вместо голой кнопки посреди экрана.
  Widget _freeTable(TableModel t) {
    final duration = AppConstants.sessionUnlimited
        ? 'без ограничения времени'
        : 'сеанс ${AppConstants.formatSessionDuration(AppConstants.sessionMinutes)}';
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 88,
                height: 88,
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  shape: BoxShape.circle,
                  border: Border.all(color: AppColors.border),
                ),
                child: Icon(Icons.table_restaurant, size: 40, color: AppColors.success),
              ),
              const SizedBox(height: 16),
              const Text('Стол свободен', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              Text('${seatsLabel(t.seats)} · $duration',
                  textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity,
                height: 56,
                child: FilledButton.icon(
                  onPressed: _busy ? null : _startSession,
                  icon: _busy
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.play_arrow_rounded),
                  label: Text(_startLabel, style: const TextStyle(fontSize: 18)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Открытый чек: статус стола, действия плитками, заказ и закреплённая
  /// снизу панель с итогом — итог и «Закрыть стол» видны всегда, даже
  /// при длинном заказе.
  Widget _activeSession(TableModel t, SessionModel session) {
    final hookah = VenueService.instance.terms.isHookah;
    // «Перезабивка» — у кальянщика и универсала, а в кальянной ещё у
    // админа, см. AppConstants.canRefillHookah.
    final canRefill = (_me ?? widget.employee).canRefillHookah(hookahVenue: hookah);
    // Стол «без ограничений» (см. AppConstants.unlimitedSessionMinutes):
    // таймер и кнопка «Время» ему не нужны — вместо отсчёта показываем,
    // сколько гости уже сидят.
    final unlimited = AppConstants.isUnlimitedRemaining(session.remaining);
    final hasOtherChecks = t.activeSessionIds.length > 1;
    final canAddMore = t.activeSessionIds.length < t.maxOpenSessions;
    final discounted = session.discountPercent > 0;

    final split = _TableAction(
      icon: Icons.call_split_rounded,
      label: 'Разделить',
      hint: kSaasMode ? 'или объединить' : 'счёт на части',
      // Кто кальяны не ведёт, у того «Перезабивки» нет — главное место
      // занимает раздел счёта.
      accent: !canRefill,
      onTap: () => _splitBill(t, session),
    );
    final actions = <_TableAction>[
      if (canRefill)
        _TableAction(
          icon: Icons.refresh_rounded,
          label: 'Перезабивка',
          hint: unlimited ? 'угли заново' : null,
          accent: true,
          onTap: () => _refill(session, unlimited),
        ),
      if (!canRefill) split,
      if (!unlimited && !t.isTakeaway)
        _TableAction(
          icon: Icons.more_time_rounded,
          label: 'Время',
          hint: '± 5 · 10 · 30 мин',
          onTap: () => _extend(session),
        ),
      if (TimeCafe.ready && !t.isTakeaway)
        _TableAction(
          icon: Icons.hourglass_bottom_rounded,
          label: 'Тайм-кафе',
          hint: TimeCafe.hasLine(session) ? 'пересчитать время' : 'время в счёт',
          accent: true,
          onTap: () => _addTime(session),
        ),
      _TableAction(
        icon: Icons.local_offer_outlined,
        label: session.guestTag.isEmpty ? 'Подписать' : 'Подпись',
        hint: session.guestTag.isEmpty ? 'кто за столом' : session.guestTag,
        onTap: () => _editGuestTag(session),
      ),
      _TableAction(
        icon: discounted ? Icons.percent_rounded : Icons.card_giftcard,
        label: discounted ? 'Скидка ${percentText(session.discountPercent)}%' : 'Скидка',
        hint: discounted ? 'убрать' : 'по карте',
        onTap: () => discounted ? _removeCard(session.id) : _applyCard(session.id),
      ),
      if (_hasWare)
        _TableAction(
          icon: Icons.wine_bar_outlined,
          label: 'Бой посуды',
          hint: 'списать, в счёт',
          onTap: () => showWareBreak(context, employee: _me ?? widget.employee, session: session),
        ),
      _TableAction(
        icon: Icons.swap_horiz_rounded,
        label: 'Пересадить',
        hint: 'за другой стол',
        onTap: () => _moveTable(session, t),
      ),
      if (canRefill) split,
      if (!t.isTakeaway && (hasOtherChecks || canAddMore))
        _TableAction(
          icon: Icons.receipt_long_outlined,
          label: hasOtherChecks ? 'Чеки' : 'Ещё чек',
          hint: hasOtherChecks ? '${t.activeSessionIds.length} из ${t.maxOpenSessions}' : 'отдельный счёт',
          onTap: () => _pickAnotherCheck(t),
        ),
    ];

    return LayoutBuilder(builder: (context, box) {
      // На планшете содержимое не растягивается на всю ширину — так его
      // удобнее читать; на телефоне — стандартные поля 16.
      final side = box.maxWidth > 792 ? (box.maxWidth - 760) / 2 : 16.0;
      // Чаевые гостя из приложения видны прямо в счёте (SaaS), а не только
      // на экране оплаты.
      return SessionTipsWatch(
          sessionId: session.id,
          builder: (context, tips) => Column(
                children: [
                  Expanded(
                    child: ListView(
                      padding: EdgeInsets.fromLTRB(side, 12, side, 24),
                      children: [
                        if (t.isTakeaway)
                          DeliveryOrderCard(session: session, employee: widget.employee)
                        else
                          _SessionStatusCard(
                              session: session,
                              showRefills: canRefill,
                              unlimited: unlimited,
                              onGuests: () => _editGuests(session)),
                        // Кабинка (SaaS): цена часа есть, а время в счёте не идёт —
                        // стол сделали кабинкой, когда гости уже сидели.
                        if (kSaasMode &&
                            HourlySettings.enabled &&
                            t.isCabin &&
                            !session.isTakeaway &&
                            !session.orderItems.any((i) => i.menuItemId == HourlyLines.cabinLineId))
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Material(
                              color: AppColors.surface,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                                side: BorderSide(color: AppColors.brass),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
                                child: Row(children: [
                                  Icon(Icons.schedule, color: AppColors.brass),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text('Кабинка · ${_money(t.hourlyPrice)} в час — время пока не считается',
                                        style: const TextStyle(fontWeight: FontWeight.w600)),
                                  ),
                                  FilledButton(
                                    key: const Key('cabin-start'),
                                    onPressed: () async {
                                      try {
                                        await _fs.startCabinTime(session.id, t);
                                      } catch (e) {
                                        _showError('Не удалось: ${humanError(e, lower: true)}');
                                      }
                                    },
                                    child: const Text('Начать'),
                                  ),
                                ]),
                              ),
                            ),
                          ),
                        const SizedBox(height: 12),
                        _ActionGrid(actions: actions),
                        SizedBox(height: kSaasMode && MediaQuery.sizeOf(context).height < 720 ? 14 : 24),
                        _orderHeader(session),
                        const SizedBox(height: 10),
                        _heldStrip(session),
                        _kitchenStrip(session),
                        if (_serveMarks(session)) _serveStrip(session),
                        if (session.orderItems.isEmpty) _emptyOrder(session) else _orderList(session),
                        // Допродажи без ИИ: что чаще берут вместе (только SaaS).
                        if (kSaasMode && session.orderItems.isNotEmpty) TableAiTipsBar(session: session),
                        if (tips.isNotEmpty) TableTipsCard(tips: tips),
                      ],
                    ),
                  ),
                  Builder(builder: (_) {
                    WidgetsBinding.instance.addPostFrameCallback((_) => _measureBar());
                    return _TotalBar(
                    key: _barKey,
                    session: session,
                    side: side,
                    tips: tipsOnBill(tips),
                    onPay: () => _openPayment(session, takeaway: t.isTakeaway),
                    onPrecheck: session.orderItems.isEmpty ? null : () => _printPrecheck(session),
                    );
                  }),
                ],
              ));
    });
  }

  Future<void> _openMenu(SessionModel session) async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => MenuSelectionScreen(
            session: session, employeeId: widget.employee.id, employeeName: (_me ?? widget.employee).name)));
    // «Отправлять сразу»: вернулись из меню — новое уходит на кухню и бар.
    if (!mounted || !printKitchenTickets || !printKitchenAuto || kitchenByButton) return;
    final fresh = await _fs.sessionStream(session.id).first.catchError((_) => null);
    if (fresh != null && mounted && kitchenUnsentCount(fresh, only: kSaasMode ? stationHasPrinter : null) > 0) {
      await _sendToKitchen(fresh, auto: true);
    }
  }

  Widget _orderHeader(SessionModel session) {
    final count = session.orderItems.fold<int>(0, (a, i) => a + i.qty);
    return Row(
      children: [
        const Text('Заказ', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18)),
        // При крупном шрифте на узком экране счётчик ужимается, а не кнопка.
        Expanded(
          child: Text(count > 0 ? '  ·  $count ${pluralRu(count, 'позиция', 'позиции', 'позиций')}' : '',
              maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppColors.textMuted)),
        ),
        const SizedBox(width: 8),
        FilledButton.icon(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 44),
            padding: const EdgeInsets.symmetric(horizontal: 16),
          ),
          onPressed: () => _openMenu(session),
          icon: const Icon(Icons.add),
          label: const Text('Добавить'),
        ),
      ],
    );
  }

  Widget _emptyOrder(SessionModel session) => Material(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => _openMenu(session),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 16),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: AppColors.border),
            ),
            child: Column(
              children: [
                Icon(Icons.restaurant_menu, size: 34, color: AppColors.textMuted),
                const SizedBox(height: 10),
                const Text('Заказ пока пуст', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text('Нажмите, чтобы открыть меню', style: TextStyle(color: AppColors.textMuted)),
              ],
            ),
          ),
        ),
      );

  /// Где позиция: ждёт кухню → готовится → готово, заберите → подано.
  /// [kds] — по чеку уже работали на экране «Кухня и бар»; без него «ждёт
  /// кухню» не пишем: в заведении без экрана кухни это было бы неправдой.
  Widget _kitchenState(OrderItem i, {required bool kds, bool marks = false}) {
    Widget tag(IconData icon, String text, Color color) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 3),
            Flexible(
              child: Text(text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: color, fontSize: 12.5, fontWeight: FontWeight.w600)),
            ),
          ],
        );
    // Галочка уже стоит в кружке слева — второй раз не рисуем.
    if (marks && i.served >= i.qty) {
      return Text(ServeMarks.label(i),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: AppColors.success, fontSize: 13, fontWeight: FontWeight.w500));
    }
    if (i.draft > 0) {
      return tag(Icons.outbox_outlined, i.draft < i.qty ? 'ещё ${i.draft} не отправлено' : 'не отправлено на кухню',
          AppColors.brass);
    }
    if (i.toServe > 0) {
      return tag(Icons.check_circle,
          i.toServe < i.qty ? 'готово ${i.toServe} из ${i.qty} — заберите' : 'готово — заберите', AppColors.success);
    }
    if (marks && i.served > 0) return tag(Icons.done, ServeMarks.label(i), AppColors.success);
    if (i.cooking > 0) return tag(Icons.local_fire_department, 'готовится', AppColors.warning);
    if (kds && i.pending > 0 && i.since != null && !i.hold)
      return tag(Icons.schedule, 'ждёт кухню', AppColors.textMuted);
    if (i.ready > 0 && i.ready == i.qty && i.readyAt != null) return tag(Icons.done_all, 'подано', AppColors.textMuted);
    if (i.ready > 0)
      return tag(Icons.check_circle, i.pending > 0 ? 'готово ${i.ready} из ${i.qty}' : 'готово', AppColors.success);
    return const SizedBox.shrink();
  }

  /// Кружки «подано» у строк счёта (SaaS): выключаются в «Профиле заведения».
  /// Заказ с собой и доставка живут по своим шагам — там их нет.
  bool _serveMarks(SessionModel session) =>
      kSaasMode && !session.isTakeaway && VenueService.instance.cached.showServeMarks;

  /// Нажатие видно сразу, а запись на сервер идёт следом: строка → «подано»
  /// (true) или «ещё не отдали» (false).
  final Map<String, bool> _given = {};

  OrderItem _shownLine(OrderItem i) {
    final want = _given[i.lineId];
    if (want == null) return i;
    return want ? i.markGiven() : i.unmarkGiven();
  }

  Future<void> _writeGiven(Set<String> ids, bool given, Future<void> Function() write) async {
    if (ids.isEmpty || ids.any(_given.containsKey)) return; // прежнее нажатие ещё пишется
    setState(() => _given.addAll({for (final id in ids) id: given}));
    try {
      await write();
      // Счёт приходит обновлённым чуть позже записи — без паузы кружок мигнул бы.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
    } catch (e) {
      _showError('Не удалось отметить: ${humanError(e, lower: true)}');
    }
    if (mounted) setState(() => ids.forEach(_given.remove));
  }

  Future<void> _toggleGiven(SessionModel session, OrderItem i) async {
    if (i.served >= i.qty) {
      return _writeGiven({i.lineId}, false, () => _fs.unmarkItemGiven(session.id, i.lineId));
    }
    if (i.toGive <= 0) return;
    if (ServeMarks.early(i, ServeMarks.kitchenScreens(session.orderItems))) {
      if (await askServeEarly(context, [i]) != true || !mounted) return;
    }
    await _writeGiven({i.lineId}, true, () => _fs.markItemsGiven(session.id, {i.lineId}));
  }

  Future<void> _giveAll(SessionModel session) async {
    var lines = ServeMarks.pending(session.orderItems);
    final screens = ServeMarks.kitchenScreens(session.orderItems);
    final early = [for (final i in lines) if (ServeMarks.early(i, screens)) i];
    if (early.isNotEmpty) {
      final rest = [for (final i in lines) if (!early.contains(i)) i];
      final partly = {for (final i in early) if (i.toServe > 0) i.lineId};
      final all = await askServeEarly(context, early, ready: rest.length + partly.length);
      if (all == null || !mounted) return;
      if (!all) {
        // «Только готовое»: из строк, где готова часть, — эту часть.
        lines = rest;
        if (partly.isNotEmpty) {
          try {
            await _fs.markItemsGiven(session.id, partly, onlyReady: true);
          } catch (e) {
            _showError('Не удалось отметить: ${humanError(e, lower: true)}');
          }
        }
      }
    }
    if (!mounted) return;
    final ids = {for (final i in lines) i.lineId};
    await _writeGiven(ids, true, () => _fs.markItemsGiven(session.id, ids));
  }

  /// «Подано 2 из 5 · Подать всё» — когда в счёте больше одной строки.
  Widget _serveStrip(SessionModel session) {
    final items = [for (final i in session.orderItems) _shownLine(i)];
    if (items.where(ServeMarks.isLine).length < 2) return const SizedBox.shrink();
    return ServeProgress(
      items: items,
      onAll: ServeMarks.pending(items).isEmpty ? null : () => _giveAll(session),
    );
  }

  Future<void> _markServed(SessionModel session, OrderItem i) async {
    try {
      await _fs.markItemsServed(session.id, {i.lineId});
    } catch (e) {
      _showError('Не удалось отметить: ${humanError(e, lower: true)}');
    }
  }

  /// Строка счёта: отметка «подано», название и подробности, количество, сумма.
  Widget _orderLine(
    SessionModel session,
    OrderItem i, {
    required bool svc,
    required bool hr,
    required bool kds,
    required bool stacked,
    ServeMark? mark,
  }) {
    final given = mark != null && i.served >= i.qty;
    // «300 ₽ × 1» повторяет сумму справа — пишем, только когда порций больше.
    final plain = kSaasMode && !svc && !hr && i.qty == 1;
    final about = Text(
        svc
            ? 'от суммы счёта · нажмите, если гость отказался'
            : hr
                ? 'с ${_hhmmOr(i.since)} · ${_money(i.price)} × ${i.qty} ч · идёт, нажмите, чтобы остановить'
                : '${_money(i.price)} × ${i.qty}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: AppColors.textMuted, fontSize: 13));
    final known = svc ? null : _kitchenState(i, kds: kds, marks: mark != null);
    final state = known is SizedBox ? null : known;
    final stepper = i.menuItemId.isEmpty || svc
        ? null
        : _QtyStepper(
            qty: i.qty,
            onMinus: () => _changeQty(session, i, -1),
            onPlus: () => _changeQty(session, i, 1),
          );
    final total = Text(_money(i.total),
        textAlign: TextAlign.right,
        style: TextStyle(
            fontSize: 15, fontWeight: FontWeight.w600, color: given ? AppColors.textMuted : AppColors.textPrimary));
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(i.name,
            maxLines: stacked ? 3 : 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
        if (i.mods.isNotEmpty)
          Text(i.mods.join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, color: AppColors.brass)),
        if (!plain || state != null) const SizedBox(height: 2),
        if (stacked)
          Wrap(
            spacing: 8,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [if (!plain) about, if (state != null) state],
          )
        else if (plain)
          state ?? const SizedBox.shrink()
        else
          Row(
            children: [
              Flexible(child: about),
              if (state != null) ...[
                const SizedBox(width: 8),
                Flexible(child: state),
              ],
            ],
          ),
        // Готово на раздаче — официант забрал и отдал гостю. Где есть кружок
        // «подано», отдельная кнопка не нужна.
        if (i.toServe > 0 && mark == null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.success,
                side: BorderSide(color: AppColors.success.withValues(alpha: 0.6)),
                visualDensity: VisualDensity.compact,
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
              onPressed: () => _markServed(session, i),
              icon: const Icon(Icons.room_service_outlined, size: 16),
              label: Text(i.toServe > 1 ? 'Подано ×${i.toServe}' : 'Подано'),
            ),
          ),
        // Уже у гостя — пожелание повару писать поздно; написанное видно.
        if (i.menuItemId.isNotEmpty && !svc && !(given && i.note.isEmpty))
          Wrap(
            spacing: kSaasMode ? 6 : 14,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _noteLink(session.id, i),
              // Подать позже: не уходит на кухню до «Подать». Кальян не
              // откладывают — у него кнопка только если уже отложен.
              if (kSaasMode)
                (i.hold || (i.effectiveKind != 'hookah' && i.sent == 0 && i.accepted == 0 && i.ready == 0)
                    ? _courseLink(session.id, i)
                    : const SizedBox.shrink())
              else if (i.hold || i.unsent > 0)
                _holdLink(session.id, i),
            ],
          ),
      ],
    );
    return Row(
      children: [
        if (mark != null) ...[mark, SizedBox(width: stacked ? 2 : 6)],
        Expanded(child: details),
        if (stacked) ...[
          const SizedBox(width: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              total,
              if (stepper != null) ...[const SizedBox(height: 8), stepper],
            ],
          ),
        ] else ...[
          if (stepper != null) stepper,
          SizedBox(width: 76, child: total),
        ],
      ],
    );
  }

  Widget _orderList(SessionModel session) {
    final marks = _serveMarks(session);
    // «Ждёт кухню» пишем, только если этот цех в счёте уже работал на экране.
    final screens = marks ? ServeMarks.kitchenScreens(session.orderItems) : const <String>{};
    final kds = !marks && session.orderItems.any((x) => x.accepted > 0 || x.readyAt != null);
    final narrow = MediaQuery.sizeOf(context).width < 420;
    final rows = <Widget>[];
    for (var k = 0; k < session.orderItems.length; k++) {
      final i = marks ? _shownLine(session.orderItems[k]) : session.orderItems[k];
      final mark = marks && ServeMarks.isLine(i);
      final given = mark && i.served >= i.qty;
      // Процент за обслуживание (SaaS): без «+/−», нажатие — «Гость отказался».
      final svc = ServiceCharge.isLine(i);
      // Почасовая услуга (SaaS): нажатие — «Остановить время».
      final hr = kSaasMode && i.hourly;
      if (k > 0) rows.add(Divider(height: 1, color: AppColors.border));
      rows.add(InkWell(
        onTap: svc ? () => _serviceLineTap(session) : (hr ? () => _hourlyTap(session, i) : null),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          // Подано — зелёная черта и лёгкий тон, готово и ждёт на раздаче —
          // латунные: видно с одного взгляда, а текст читается спокойно.
          decoration: BoxDecoration(
            color: given
                ? AppColors.success.withValues(alpha: 0.07)
                : mark && i.toServe > 0
                    ? AppColors.brass.withValues(alpha: 0.09)
                    : AppColors.surface.withValues(alpha: 0),
            border: Border(
              left: BorderSide(
                width: 3,
                color: given
                    ? AppColors.success
                    : mark && i.toServe > 0
                        ? AppColors.brass
                        : AppColors.surface.withValues(alpha: 0),
              ),
            ),
          ),
          padding: EdgeInsets.fromLTRB(mark ? (narrow ? 3 : 5) : 11, 12, narrow && marks ? 10 : 14, 12),
          child: _orderLine(session, i,
              svc: svc,
              hr: hr,
              kds: kds || screens.contains(i.effectiveKind),
              // На телефоне количество и сумма — справа друг под другом, а
              // названию и отметкам — вся остальная ширина.
              stacked: kSaasMode && narrow,
              mark: !mark
                  ? null
                  : ServeMark(
                      key: ValueKey('serve-${i.lineId}'),
                      item: i,
                      width: narrow ? 40 : 48,
                      onTap: given || i.toGive > 0 ? () => _toggleGiven(session, i) : null,
                    )),
        ),
      ));
    }
    // Гость отказался от процента за обслуживание — можно вернуть.
    if (kSaasMode && session.serviceOff && ServiceCharge.ready && session.orderType.isEmpty) {
      if (rows.isNotEmpty) rows.add(Divider(height: 1, color: AppColors.border));
      rows.add(Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
        child: Row(
          children: [
            Expanded(
              child: Text(
                  '${ServiceCharge.title} ${ServiceCharge.percentLabel(ServiceCharge.percent)} — гость отказался',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
            ),
            TextButton(onPressed: () => _serviceBack(session), child: const Text('Вернуть')),
          ],
        ),
      ));
    }
    if (session.discountPercent > 0) {
      rows.add(Divider(height: 1, color: AppColors.border));
      rows.add(Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Text('Скидка ${percentText(session.discountPercent)}%',
                  style: TextStyle(color: AppColors.success)),
            ),
            Text('−${_money(session.orderTotal - session.totalWithDiscount)}',
                style: TextStyle(color: AppColors.success, fontWeight: FontWeight.w600)),
          ],
        ),
      ));
    }
    return Container(
      // Цвет поданной строки не выходит за скруглённые углы карточки.
      clipBehavior: marks ? Clip.antiAlias : Clip.none,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(children: rows),
    );
  }
}

String _money(double v) => rub(v);

String _hhmm(DateTime d) => '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

String _sat(Duration d) => TimerDisplay.formatSat(d);

/// Главная карточка стола: сколько осталось (или сколько уже сидят, если
/// время не ограничено), кто открыл, подпись, перезабивки, скидка.
class _SessionStatusCard extends StatelessWidget {
  final SessionModel session;
  final bool showRefills;
  final bool unlimited;
  final VoidCallback onGuests;
  const _SessionStatusCard(
      {required this.session, required this.showRefills, required this.unlimited, required this.onGuests});

  /// Гостей за столом: указанное при открытии, а у старых чеков — из
  /// строки тайм-кафе. 0 — не знаем.
  int get _guests => session.guests > 0 ? session.guests : (TimeCafe.hasLine(session) ? TimeCafe.guestsIn(session) : 0);

  String get _guestsLabel =>
      _guests == 0 ? 'сколько гостей?' : '$_guests ${pluralRu(_guests, 'гость', 'гостя', 'гостей')}';

  /// «⏱ Тайм-кафе: 1 ч 05 мин · 325 ₽ × 2 = 650 ₽».
  String _timeCafeLine(Duration sat) {
    final per = TimeCafe.costPerGuest(sat);
    final mins = TimeCafe.durationLabel(TimeCafe.billedMinutes(sat));
    final n = _guests;
    return n > 1
        ? '⏱ Тайм-кафе: $mins · ${per.toStringAsFixed(0)} ₽ × $n = ${(per * n).toStringAsFixed(0)} ₽'
        : '⏱ Тайм-кафе: $mins · ${per.toStringAsFixed(0)} ₽${n == 1 ? '' : ' за гостя'}';
  }

  @override
  Widget build(BuildContext context) {
    // Невысокий экран терминала — карточка плотнее (SaaS).
    final compact = kSaasMode && MediaQuery.sizeOf(context).height < 720;
    return Container(
      padding: EdgeInsets.all(compact ? 14 : 18),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TickerBuilder(builder: (context, now) {
            final left = session.plannedEnd.difference(now);
            final sat = now.difference(session.startTime);
            final String caption;
            final String big;
            final String sub;
            final Color color;
            if (unlimited) {
              caption = 'За столом';
              big = _sat(sat);
              sub = 'с ${_hhmm(session.startTime)}';
              color = AppColors.textPrimary;
            } else if (left.isNegative) {
              caption = 'Время вышло';
              big = '+${TimerDisplay.formatRemaining(-left)}';
              sub = 'закончилось в ${_hhmm(session.plannedEnd)} · за столом ${_sat(sat)}';
              color = AppColors.danger;
            } else {
              caption = 'Осталось';
              big = TimerDisplay.formatRemaining(left);
              sub = 'до ${_hhmm(session.plannedEnd)} · за столом ${_sat(sat)}';
              color = TimerDisplay.colorFor(left);
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(caption, style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
                const SizedBox(height: 2),
                Text(big,
                    style: TextStyle(
                      fontSize: compact ? 30 : 36,
                      fontWeight: FontWeight.w700,
                      color: color,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    )),
                Text(sub, style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
                if (TimeCafe.ready) ...[
                  const SizedBox(height: 6),
                  Text(_timeCafeLine(sat),
                      style: TextStyle(color: AppColors.brass, fontSize: 14, fontWeight: FontWeight.w600)),
                ],
              ],
            );
          }),
          SizedBox(height: compact ? 10 : 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _InfoChip(icon: Icons.person_outline, text: session.employeeName.isEmpty ? '—' : session.employeeName),
              _InfoChip(
                icon: Icons.group_outlined,
                text: _guestsLabel,
                color: _guests > 0 ? null : AppColors.brass,
                onTap: onGuests,
              ),
              if (showRefills)
                _InfoChip(
                  icon: Icons.refresh_rounded,
                  text: session.refillCount == 0
                      ? 'без перезабивок'
                      : '${session.refillCount} ${pluralRu(session.refillCount, 'перезабивка', 'перезабивки', 'перезабивок')}',
                ),
              if (session.discountPercent > 0)
                _InfoChip(
                  icon: Icons.percent_rounded,
                  text: 'скидка ${percentText(session.discountPercent)}%',
                  color: AppColors.success,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _InfoChip extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color color;
  final VoidCallback? onTap;
  _InfoChip({required this.icon, required this.text, Color? color, this.onTap}) : color = color ?? AppColors.textMuted;

  @override
  Widget build(BuildContext context) {
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: AppColors.surfaceElevated,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 180),
            child: Text(text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: color == AppColors.textMuted ? AppColors.textPrimary : color, fontSize: 13)),
          ),
          if (onTap != null) ...[
            const SizedBox(width: 4),
            Icon(Icons.edit_outlined, size: 14, color: AppColors.textMuted),
          ],
        ],
      ),
    );
    if (onTap == null) return chip;
    return Material(
      color: Colors.transparent,
      child: InkWell(borderRadius: BorderRadius.circular(999), onTap: onTap, child: chip),
    );
  }
}

/// − N + для числа гостей: от 1 до 50.
class _GuestsStepper extends StatelessWidget {
  final int value;
  final ValueChanged<int> onChanged;
  const _GuestsStepper({required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) => Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        IconButton.filledTonal(
            onPressed: value > 1 ? () => onChanged(value - 1) : null,
            tooltip: 'Меньше',
            icon: const Icon(Icons.remove)),
        SizedBox(
            width: 64,
            child: Text('$value',
                textAlign: TextAlign.center, style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w700))),
        IconButton.filledTonal(
            onPressed: value < 50 ? () => onChanged(value + 1) : null, tooltip: 'Больше', icon: const Icon(Icons.add)),
      ]);
}

class _TableAction {
  final IconData icon;
  final String label;
  final String? hint;
  final bool accent;
  final VoidCallback onTap;
  const _TableAction({required this.icon, required this.label, this.hint, this.accent = false, required this.onTap});
}

/// Действия со столом — сеткой плиток: 3 в ряд на телефоне, больше на планшете.
class _ActionGrid extends StatelessWidget {
  final List<_TableAction> actions;
  const _ActionGrid({required this.actions});

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      const gap = 10.0;
      final cols = box.maxWidth < 440 ? 3 : (box.maxWidth < 640 ? 4 : 6);
      // Невысокий экран (смарт-терминал 5,5" вертикально, 8" в альбомной):
      // плитки ниже и без подсказки — заказ стола виден сразу (SaaS).
      final compact = kSaasMode && MediaQuery.sizeOf(context).height < 720;
      final w = (box.maxWidth - gap * (cols - 1)) / cols;
      // SaaS: неполный последний ряд растягиваем — без пустого угла; широкая
      // плитка — в одну строку, поэтому и ниже остальных.
      final rest = kSaasMode ? actions.length % cols : 0;
      return Wrap(
        spacing: gap,
        runSpacing: gap,
        children: [
          for (final (k, a) in actions.indexed)
            if (k >= actions.length - rest)
              _tile(a, (box.maxWidth - gap * (rest - 1)) / rest - .01, compact, flat: true)
            else
              _tile(a, w, compact),
        ],
      );
    });
  }

  Widget _tile(_TableAction a, double w, bool compact, {bool flat = false}) {
    // Заметная плитка залита цветом кнопки — и надпись на ней светлая в обеих
    // темах (в светлой чёрный текст на тёмной плитке не читался).
    final fg = a.accent ? AppColors.onAccent : AppColors.textPrimary;
    final icon = Icon(a.icon, size: compact || flat ? 22 : 26, color: fg);
    final align = flat ? TextAlign.start : TextAlign.center;
    final label = Text(a.label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: align,
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: fg));
    final hint = a.hint == null || compact
        ? null
        : Text(a.hint!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: align,
            style: TextStyle(fontSize: 11, color: a.accent ? AppColors.onAccent.withValues(alpha: 0.8) : AppColors.textMuted));
    return SizedBox(
      width: w,
      child: Material(
        color: a.accent ? AppColors.primary : AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: a.onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: compact ? 58 : (flat ? 60 : 88)),
            padding: EdgeInsets.symmetric(horizontal: flat ? 14 : 8, vertical: compact ? 8 : (flat ? 10 : 12)),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: a.accent ? AppColors.primary : AppColors.border),
            ),
            child: flat
                ? Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    icon,
                    const SizedBox(width: 10),
                    Flexible(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [label, if (hint != null) hint],
                      ),
                    ),
                  ])
                : Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [icon, SizedBox(height: compact ? 4 : 6), label, if (hint != null) hint],
                  ),
          ),
        ),
      ),
    );
  }
}

/// Тихая кнопка под строкой заказа: «+ пожелание», «курс». С [color] —
/// заполнено: видно сразу.
class _LineChip extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color? color;
  final VoidCallback onTap;
  const _LineChip({required this.icon, required this.text, required this.onTap, this.color});

  @override
  Widget build(BuildContext context) {
    final c = color ?? AppColors.textMuted;
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      // Поле нажатия больше самой пилюли.
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: color == null ? AppColors.background.withValues(alpha: AppColors.isLight ? .6 : .55) : AppColors.wash(color!, .14),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 11, 4),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 15, color: c),
              const SizedBox(width: 4),
              Flexible(
                child: Text(text,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, height: 1.25, color: c, fontWeight: color == null ? FontWeight.w500 : FontWeight.w600)),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// − 2 + — количество позиции прямо в строке заказа.
class _QtyStepper extends StatelessWidget {
  final int qty;
  final VoidCallback onMinus;
  final VoidCallback onPlus;
  const _QtyStepper({required this.qty, required this.onMinus, required this.onPlus});

  @override
  Widget build(BuildContext context) {
    Widget btn(IconData icon, VoidCallback onTap, String tip) => SizedBox(
          width: 36,
          height: 36,
          child: IconButton(
            tooltip: tip,
            padding: EdgeInsets.zero,
            iconSize: 18,
            onPressed: onTap,
            icon: Icon(icon),
          ),
        );
    // «−» — только долгим нажатием: защита от случайного касания и от
    // незаметного удаления позиций. Короткое касание — подсказка.
    final minus = SizedBox(
      width: 36,
      height: 36,
      child: HoldToRemove(onRemove: onMinus, child: const Icon(Icons.remove, size: 18)),
    );
    return Container(
      margin: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(
        color: kSaasMode ? null : AppColors.surfaceElevated,
        border: kSaasMode ? Border.all(color: AppColors.border) : null,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          minus,
          SizedBox(
            width: 24,
            child: Text('$qty', textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          btn(Icons.add, onPlus, 'Больше'),
        ],
      ),
    );
  }
}

/// Итог и «Закрыть стол» — закреплены внизу экрана.
class _TotalBar extends StatelessWidget {
  final SessionModel session;
  final double side;
  final VoidCallback onPay;
  final VoidCallback? onPrecheck;

  /// Чаевые гостя «к счёту» — подпись под итогом.
  final double tips;
  const _TotalBar({super.key, required this.session, required this.side, required this.onPay, this.onPrecheck, this.tips = 0});

  @override
  Widget build(BuildContext context) {
    final discounted = session.discountPercent > 0;
    return Container(
      decoration: BoxDecoration(
        color: AppColors.isLight ? AppColors.surface : AppColors.surfaceElevated,
        border: Border(top: BorderSide(color: AppColors.border)),
        boxShadow: AppColors.isLight
            ? const [BoxShadow(color: Color(0x14282420), blurRadius: 14, offset: Offset(0, -3))]
            : null,
      ),
      padding: EdgeInsets.fromLTRB(side, 12, side, 12 + MediaQuery.of(context).padding.bottom),
      child: Row(
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Итого', style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
                // Крупная сумма на узком телефоне с крупным шрифтом
                // уменьшается, а не вылезает под кнопку.
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(_money(session.totalWithDiscount),
                          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700)),
                      if (discounted) ...[
                        const SizedBox(width: 8),
                        Text(_money(session.orderTotal),
                            style: TextStyle(
                              color: AppColors.textMuted,
                              decoration: TextDecoration.lineThrough,
                            )),
                      ],
                    ],
                  ),
                ),
                if (tips > 0)
                  Text('+ чаевые ${_money(tips)}',
                      key: const Key('total-tips'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: AppColors.brass, fontSize: 13, fontWeight: FontWeight.w600)),
              ],
            ),
          ),
          // Предчек — счёт гостю на бумаге до оплаты.
          if (onPrecheck != null) ...[
            SizedBox(
              height: 56,
              width: 56,
              child: Tooltip(
                message: 'Предчек — счёт гостю',
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    padding: EdgeInsets.zero,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  onPressed: onPrecheck,
                  // Крупный шрифт (×1,3) на кассовых терминалах: подпись
                  // не вылезает из кнопки 56×56, а чуть уменьшается.
                  child: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Padding(
                      padding: EdgeInsets.all(2),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.receipt_long_outlined, size: 20),
                          Text('Предчек', style: TextStyle(fontSize: 10.5)),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          SizedBox(
            height: 56,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.success,
                foregroundColor: AppColors.isLight ? AppColors.onAccent : Colors.black,
                padding: EdgeInsets.symmetric(horizontal: MediaQuery.sizeOf(context).width < 360 ? 14 : 22),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              ),
              onPressed: onPay,
              icon: const Icon(Icons.payments_outlined),
              label: const Text('Закрыть стол', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            ),
          ),
        ],
      ),
    );
  }
}

/// SaaS: пересадка — столы по группам, брони на каждом столе, бронь,
/// которая начнётся раньше, чем гость уйдёт, — с подтверждением
/// (lib/widgets/move_table_picker.dart).
class _MoveTableScreenSaas extends StatefulWidget {
  final TableModel currentTable;
  final FirestoreService fs;
  final DateTime plannedEnd;
  const _MoveTableScreenSaas({required this.currentTable, required this.fs, required this.plannedEnd});

  @override
  State<_MoveTableScreenSaas> createState() => _MoveTableScreenSaasState();
}

class _MoveTableScreenSaasState extends State<_MoveTableScreenSaas> {
  // Брони на 12 часов вперёд (и опоздавшие на полчаса) — один поток на экран.
  late final Stream<List<ReservationModel>> _res = ReservationService().upcomingStream(hours: 12);
  late final Stream<List<TableModel>> _tables = widget.fs.tablesStream();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Пересадить гостя')),
      body: StreamBuilder<List<TableModel>>(
        stream: _tables,
        builder: (context, snap) {
          if (!snap.hasData) return DataWait(snap.error);
          return StreamBuilder<List<ReservationModel>>(
            stream: _res,
            builder: (context, resSnap) {
              final now = DateTime.now();
              final timeKnown = widget.plannedEnd.isAfter(now) &&
                  !AppConstants.isUnlimitedRemaining(widget.plannedEnd.difference(now));
              return MoveTablePicker(
                currentTable: widget.currentTable,
                tables: snap.data!,
                reservations: resSnap.data ?? const [],
                stayUntil: moveStayUntil(widget.plannedEnd, now),
                timeKnown: timeKnown,
                now: now,
                onPick: (t) => Navigator.pop(context, t),
              );
            },
          );
        },
      ),
    );
  }
}

/// Карта зала для выбора стола, на который переносится гость. Показывает
/// все столы; занятые до предела столы отмечены и недоступны для выбора —
/// пересадить на уже полностью занятый стол нельзя.
class _MoveTableScreen extends StatelessWidget {
  final TableModel currentTable;
  final FirestoreService fs;
  const _MoveTableScreen({required this.currentTable, required this.fs});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Пересадить на стол')),
      body: StreamBuilder<List<TableModel>>(
        stream: fs.tablesStream(),
        builder: (context, snap) {
          if (!snap.hasData) return DataWait(snap.error);
          final tables = snap.data!.where((t) => t.id != currentTable.id).toList()
            ..sort((a, b) => a.name.compareTo(b.name));
          if (tables.isEmpty) {
            return const Center(child: Text('Других столов в зале нет'));
          }
          return ListView.separated(
            padding: const EdgeInsets.all(12),
            itemCount: tables.length,
            separatorBuilder: (_, __) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final t = tables[index];
              final full = t.isFull;
              return Material(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(10),
                child: ListTile(
                  enabled: !full,
                  leading: Icon(
                    t.status == 'occupied' ? Icons.event_seat : Icons.chair_outlined,
                    color: t.status == 'occupied' ? AppColors.danger : AppColors.success,
                  ),
                  title: Text(t.name),
                  subtitle: Text(t.status == 'occupied'
                      ? full
                          ? 'Занят, чеков: ${t.activeSessionIds.length}/${t.maxOpenSessions} — уже максимум'
                          : 'Занят, но можно открыть ещё чек (${t.activeSessionIds.length}/${t.maxOpenSessions})'
                      : 'Свободен · ${seatsLabel(t.seats)}'),
                  onTap: full ? null : () => Navigator.pop(context, t),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

/// Нижняя панель «Время»: +5/+10/+30 и −5/−10/−30 минут. Убавить так,
/// чтобы конец сеанса оказался раньше его начала, нельзя — такие кнопки
/// неактивны.
class _TimeAdjustSheet extends StatelessWidget {
  final DateTime plannedEnd;
  final DateTime startTime;
  const _TimeAdjustSheet({required this.plannedEnd, required this.startTime});

  static String _hhmm(DateTime d) => '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  /// «+10» крупно и «мин» под ним — в узкой кнопке на телефоне не
  /// переносится на две строки.
  static Widget _label(String value) => Column(mainAxisSize: MainAxisSize.min, children: [
        Text(value, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, height: 1.1)),
        const Text('мин', style: TextStyle(fontSize: 12, height: 1.1)),
      ]);

  @override
  Widget build(BuildContext context) {
    final left = plannedEnd.difference(DateTime.now());
    final leftText = left.isNegative
        ? 'время вышло ${TimerDisplay.formatSat(-left)} назад'
        : 'осталось ${TimerDisplay.formatSat(left)}';
    Widget row(String title, IconData icon, bool add) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Icon(icon, size: 18, color: add ? AppColors.success : AppColors.warning),
              const SizedBox(width: 6),
              Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
            ]),
            const SizedBox(height: 10),
            Row(children: [
              for (final m in AppConstants.extendOptions) ...[
                if (m != AppConstants.extendOptions.first) const SizedBox(width: 10),
                Expanded(
                  child: SizedBox(
                    height: 64,
                    child: add
                        ? FilledButton.tonal(
                            style: FilledButton.styleFrom(
                                padding: EdgeInsets.zero,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
                            onPressed: () => Navigator.pop(context, m),
                            child: _label('+$m'),
                          )
                        : OutlinedButton(
                            style: OutlinedButton.styleFrom(
                                padding: EdgeInsets.zero,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
                            onPressed: plannedEnd.subtract(Duration(minutes: m)).isAfter(startTime)
                                ? () => Navigator.pop(context, -m)
                                : null,
                            child: _label('−$m'),
                          ),
                  ),
                ),
              ],
            ]),
          ],
        );
    // Прокрутка — на низком экране (телефон на боку, окно Windows) обе
    // строки кнопок не помещались.
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Время стола', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text('Сейчас до ${_hhmm(plannedEnd)} · $leftText', style: TextStyle(color: AppColors.textMuted)),
            const SizedBox(height: 20),
            row('Добавить', Icons.add_circle_outline, true),
            const SizedBox(height: 18),
            row('Убавить', Icons.remove_circle_outline, false),
          ],
        ),
      ),
    );
  }
}

/// Шапка заказа с собой или доставки: кто, телефон, адрес, сколько ждёт.
