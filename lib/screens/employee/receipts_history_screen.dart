import 'dart:async';

import '../../services/audit_log_service.dart';
import '../../services/printer_service.dart' show kickDrawerFor;
import '../../theme/app_colors.dart';
import 'package:flutter/material.dart';
import '../../services/staff_perms.dart';
import '../../models/employee.dart';
import '../../models/session_model.dart';
import '../../services/firestore_service.dart';
import '../../services/fiscal_refund.dart';
import '../../services/guest_receipt.dart';
import '../../services/people_directory.dart';
import '../../services/venue_service.dart';
import '../../models/shift_model.dart';
import '../../utils/part_refund.dart';
import '../../utils/reopen_check.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/refund_money.dart';
import '../../widgets/part_refund_sheet.dart';
import '../../widgets/refund_money_flow.dart';
import '../../utils/adaptive.dart';
import '../../build_info.dart';
import '../../widgets/camera_record_button.dart';
import '../../widgets/empty_state_card.dart';
import '../../widgets/closed_check_details.dart';
import '../../utils/ask_date.dart';

enum _Period { today, week, month, custom }

/// История закрытых чеков с возможностью сделать возврат — аналог раздела
/// "Возврат чеков" в Restik POS. Список фильтруется по периоду; по нажатию
/// на чек открывается его состав с кнопкой оформления возврата.
class ReceiptsHistoryScreen extends StatefulWidget {
  final Employee employee;

  /// Открыто из админки: кроме возврата можно переоткрыть чек текущей
  /// смены, если его закрыли неправильно (см. ReopenCheck).
  final bool admin;
  const ReceiptsHistoryScreen({super.key, required this.employee, this.admin = false});

  @override
  State<ReceiptsHistoryScreen> createState() => _ReceiptsHistoryScreenState();
}

class _ReceiptsHistoryScreenState extends State<ReceiptsHistoryScreen> {
  final _fs = FirestoreService();
  _Period _period = _Period.today;
  DateTimeRange? _customRange;
  Future<List<SessionModel>>? _future;

  @override
  void initState() {
    super.initState();
    _load();
  }

  DateTimeRange _rangeFor() {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    final tomorrowStart = todayStart.add(const Duration(days: 1));
    switch (_period) {
      case _Period.today:
        return DateTimeRange(start: todayStart, end: tomorrowStart);
      case _Period.week:
        return DateTimeRange(start: todayStart.subtract(const Duration(days: 6)), end: tomorrowStart);
      case _Period.month:
        return DateTimeRange(start: todayStart.subtract(const Duration(days: 29)), end: tomorrowStart);
      case _Period.custom:
        if (_customRange == null) return DateTimeRange(start: todayStart, end: tomorrowStart);
        final end =
            DateTime(_customRange!.end.year, _customRange!.end.month, _customRange!.end.day)
                .add(const Duration(days: 1));
        return DateTimeRange(
          start: DateTime(
              _customRange!.start.year, _customRange!.start.month, _customRange!.start.day),
          end: end,
        );
    }
  }

  void _load() {
    final range = _rangeFor();
    setState(() {
      _future = _fs.closedSessionsInRange(range.start, range.end);
    });
  }

  Future<void> _pickCustomRange() async {
    final now = DateTime.now();
    final picked = await askDays(
      context: context,
      firstDate: DateTime(now.year - 2),
      lastDate: now,
      initialDateRange:
          _customRange ?? DateTimeRange(start: now.subtract(const Duration(days: 6)), end: now),
      // Глобальная тема задаёт TextButton'ам минимальную высоту 56 (под тач-таргеты
      // кассы), из-за чего кнопка "Save" в аппбаре пикера дат перестаёт помещаться
      // и визуально пропадает. Здесь возвращаем стандартный размер только для диалога.
      builder: (context, child) {
        return Theme(
          data: Theme.of(context).copyWith(
            textButtonTheme: const TextButtonThemeData(
              style: ButtonStyle(),
            ),
          ),
          child: child!,
        );
      },
    );
    if (picked != null) {
      setState(() {
        _customRange = picked;
        _period = _Period.custom;
      });
      _load();
    }
  }

  Future<void> _confirmRefund(SessionModel s) async {
    var restock = false;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSt) => AlertDialog(
          scrollable: true,
          title: const Text('Возврат чека'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (kSaasMode) ...[
                Text('${s.tableName} · ${rub(s.totalWithDiscount)}', style: TextStyle(color: AppColors.textMuted)),
                for (final line in refundMoneyHints(s, terminalLinked: RefundMoney.terminal != null))
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 2, right: 8),
                        child: Icon(Icons.payments_outlined, size: 16, color: AppColors.accent),
                      ),
                      Expanded(child: Text(line, style: const TextStyle(fontWeight: FontWeight.w600))),
                    ]),
                  ),
                const SizedBox(height: 12),
                Text('Чек уйдёт из выручки. Кешбэк за него спишется, потраченные бонусы вернутся гостю.',
                    style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
              ] else
                Text('Оформить возврат чека на ${rub(s.totalWithDiscount)} '
                    '(${s.tableName})?\nЧек больше не будет учитываться в выручке отчётов.'
                    '${s.paymentCash > 0 ? '\nНаличные ${rub(s.paymentCash)} будут списаны из кассы как возврат гостю.' : ''}'
                    '\nЕсли гость копит бонусы, кешбэк за этот чек спишется, а бонусы, '
                    'которыми он платил, вернутся на его счёт.'),
              if (kSaasMode) ...[
                const SizedBox(height: 14),
                const Text('Что с продуктами?', style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
                SegmentedButton<bool>(
                  key: const Key('refund-stock'),
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(value: false, label: Text('В потери')),
                    ButtonSegment(value: true, label: Text('На склад')),
                  ],
                  selected: {restock},
                  onSelectionChanged: (v) => setSt(() => restock = v.first),
                ),
                const SizedBox(height: 6),
                Text(
                    restock
                        ? 'Товар вернулся целым: закрытая бутылка, банка. Остаток увеличится'
                        : 'Блюдо приготовлено. Остаток не изменится, себестоимость уйдёт в потери',
                    style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
              ] else CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: restock,
                onChanged: (v) => setSt(() => restock = v ?? false),
                title: const Text('Вернуть продукты на склад'),
                subtitle: const Text(
                    'Если товар вернулся целым — закрытая бутылка, банка. Приготовленное блюдо обратно не возвращают',
                    style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Оформить возврат'),
            ),
          ],
        ),
      ),
    );
    if (confirm != true || !mounted) return;
    await _refund(s, restock: restock);
  }

  /// Вернуть отдельные блюда: выбрали — остальное в чеке остаётся оплаченным.
  Future<void> _pickPart(SessionModel s) async {
    final c = await PartRefundSheet.show(context, s);
    if (c == null || !mounted) return;
    await _refund(s, restock: c.restock, take: c.take, cashFirst: c.cashFirst);
  }

  /// Возврат чека или его части ([take]): учёт, склад, кассовый чек, деньги.
  Future<void> _refund(SessionModel check, {required bool restock, Map<int, int>? take, bool cashFirst = false}) async {
    if (!await StaffPerms.ensure(context, employeeId: widget.employee.id, key: StaffPerms.refund, employeeName: widget.employee.name)) return;
    if (!mounted) return;
    var stockFailed = false;
    var s = check;
    try {
      if (take != null) {
        s = await _fs.refundPart(check, take, cashFirst: cashFirst, employeeName: widget.employee.name, employeeId: widget.employee.id);
        if (!mounted) return;
      }
      final done = take != null || await _fs.refundSession(s.id, employeeName: widget.employee.name, employeeId: widget.employee.id);
      // Журнал кассы: возврат — для антифрода и видеоконтроля (серия отмен).
      if (done && kSaasMode) {
        unawaited(AuditLogService.instance.refunded(
            employeeName: widget.employee.name, employeeId: widget.employee.id,
            sessionId: s.id, tableName: s.tableName, sum: s.totalWithDiscount));
      }
      // Возврат наличными — открыть ящик (если он включён).
      if (done && kSaasMode && s.paymentCash > 0.004) {
        final err = await kickDrawerFor(
            reason: 'refund', employeeName: widget.employee.name, employeeId: widget.employee.id, sessionId: s.id);
        if (err != null && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Денежный ящик не открылся: $err')));
        }
      }
      if (done && restock) {
        try {
          await _fs.restockRefundedSession(s.id, employeeName: widget.employee.name);
        } catch (_) {
          stockFailed = true;
        }
      } else if (done && kSaasMode) {
        // Не записалось — деньги и чек возврата от этого не зависят.
        unawaited(_fs.writeOffRefundedSession(s.id, employeeName: widget.employee.name).then((_) {}, onError: (Object _) {}));
      }
      _load();
      final fiscalError = done && s.fiscalReceiptPrinted ? await sendFiscalRefund(s, fs: _fs) : null;
      if (!mounted) return;
      if (fiscalError != null) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Чек возврата не пробит'),
            content: Text('Возврат в учёте оформлен, но $fiscalError.\n\n'
                'Пробейте на ККТ чек «возврат прихода» на ${rub(s.totalWithDiscount)} вручную.'),
            actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(stockFailed
                ? 'Возврат оформлен, но продукты на склад не вернулись — сделайте приход вручную'
                : done && s.fiscalReceiptPrinted
                    ? 'Возврат оформлен, чек возврата отправлен в кассу'
                    : 'Возврат оформлен')));
      }
      if (done && mounted) await RefundMoney.run(context, s);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось оформить возврат: ${humanError(e, lower: true)}')));
      }
    }
  }

  /// Переоткрыть чек: возврат по нему и новый открытый чек на том же столе.
  Future<void> _confirmReopen(SessionModel s) async {
    ShiftModel? shift;
    try {
      shift = await _fs.currentOpenShift();
    } catch (_) {}
    if (!mounted) return;
    final problem = ReopenCheck.problem(s, openShift: shift);
    if (problem != null) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Переоткрыть нельзя'),
          content: Text(problem),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
        ),
      );
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Переоткрыть чек?'),
        content: Text('Чек ${s.tableName} на ${rub(s.totalWithDiscount)} снова откроется на столе со всеми позициями. '
            'Добавьте недостающее, выберите правильный способ оплаты и закройте стол заново.\n\n'
            'По старому чеку касса оформит возврат'
            '${s.fiscalReceiptPrinted ? ' и отправит на ККТ чек возврата прихода' : ''}'
            '${s.paymentCash > 0 ? ', наличные ${rub(s.paymentCash)} останутся в кассе и придут новой оплатой' : ''}. '
            'Бонусы гостя и склад пересчитаются, на кухню позиции повторно не уйдут.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Переоткрыть')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (!await StaffPerms.ensure(context, employeeId: widget.employee.id, key: StaffPerms.refund, employeeName: widget.employee.name)) return;
    if (!mounted) return;
    try {
      await _fs.reopenSession(s, employeeName: widget.employee.name, employeeId: widget.employee.id);
      final fiscalError = s.fiscalReceiptPrinted ? await sendFiscalRefund(s, fs: _fs) : null;
      _load();
      if (!mounted) return;
      if (fiscalError != null) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Чек возврата не пробит'),
            content: Text('Чек переоткрыт, но $fiscalError.\n\n'
                'Пробейте на ККТ чек возврата прихода на ${rub(s.totalWithDiscount)} вручную.'),
            actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('Чек снова открыт на столе ${s.tableName}. Исправьте его и закройте заново')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось переоткрыть чек: ${humanError(e, lower: true)}')));
      }
    }
  }

  void _openDetails(SessionModel s) {
    if (kSaasMode) return _openDetailsSaas(s);
    showModalBottomSheet(
      context: context,
      useSafeArea: true, isScrollControlled: true,
      builder: (_) => DraggableScrollableSheet(
        initialChildSize: 0.6,
        maxChildSize: 0.9,
        expand: false,
        builder: (context, scrollController) => Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('${s.tableName} · ${s.employeeName}',
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
              Row(children: [
                Expanded(
                  child: Text(
                    '${_formatDateTime(s.startTime)} — ${s.closedAt != null ? _formatDateTime(s.closedAt!) : ''}',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                  ),
                ),
                // «Смотреть момент (−7 с)»: запись камеры на время закрытия чека (SaaS).
                if (kSaasMode && s.closedAt != null) CameraRecordButton(at: s.closedAt!),
              ]),
              const Divider(),
              Expanded(
                child: ListView(
                  controller: scrollController,
                  children: s.orderItems
                      .map((i) => ListTile(
                            dense: true,
                            title: Text(i.name),
                            trailing: Text(
                                '${i.qty} × ${rub(i.price)} = ${rub(i.total)}'),
                          ))
                      .toList(),
                ),
              ),
              const Divider(),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text('К оплате', style: TextStyle(fontWeight: FontWeight.bold)),
                  Text(rub(s.totalWithDiscount),
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                ],
              ),
              Text(
                'Карта ${rub(s.paymentCard)} · Наличные ${rub(s.paymentCash)} · Терминал ${rub(s.paymentTerminal)}'
                '${s.terminalBank.isNotEmpty && s.paymentTerminal > 0 ? ' (${s.terminalBank})' : ''}'
                '${s.paymentAggregator > 0 ? ' · ${s.aggregatorName.isEmpty ? 'Агрегатор' : s.aggregatorName} ${rub(s.paymentAggregator)}' : ''}'
                ' · За счёт заведения ${rub(s.paymentComp)}',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
              const SizedBox(height: 12),
              if (s.refunded)
                Chip(
                  label: Text(s.reopenedTo.isNotEmpty ? 'Чек переоткрыт и исправлен' : 'Возврат оформлен'),
                  avatar: Icon(s.reopenedTo.isNotEmpty ? Icons.edit_note : Icons.undo, size: 16),
                )
              else ...[
                if (widget.admin) ...[
                  FilledButton.tonalIcon(
                    onPressed: () {
                      Navigator.pop(context);
                      _confirmReopen(s);
                    },
                    icon: const Icon(Icons.edit_note),
                    label: const Text('Переоткрыть чек'),
                  ),
                  const SizedBox(height: 8),
                ],
                FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
                  onPressed: () {
                    Navigator.pop(context);
                    _confirmRefund(s);
                  },
                  icon: const Icon(Icons.undo),
                  label: const Text('Оформить возврат'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// SaaS: подробный чек — кто, когда, гости, позиции с добавками и
  /// пожеланиями, скидка, все оплаты, чаевые и кассовый чек.
  /// Отправить чек гостю на почту: сразу после оплаты забыли спросить адрес
  /// или гость просит ещё раз.
  Future<void> _mailReceipt(SessionModel s) async {
    final messenger = ScaffoldMessenger.of(context);
    final venue = VenueService.instance.cached;
    if (!venue.mailReceipts) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('Чеки на почту не отправляются'),
          content: Text(venue.receiptMailReady
              ? 'Отправка выключена. Включить: Админ → «Профиль заведения» → «Чек гостю на почту».'
              : 'Заведение ещё не подключило свою почту. Это делает владелец на сайте zalpos.ru: кабинет → «Настройки» → «Почта для чеков».'),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
        ),
      );
      return;
    }
    final uid = s.loyaltyClientUid;
    final ctrl = TextEditingController(text: uid.isEmpty ? '' : Pd.guestEmail(uid));
    String? error;
    final email = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, redraw) {
          void send() {
            final v = ctrl.text.trim();
            if (GuestReceipt.emailOk(v)) return Navigator.pop(ctx, v);
            redraw(() => error = 'Проверьте адрес почты');
          }

          return AlertDialog(
            scrollable: true,
            title: const Text('Чек на почту'),
            content: TextField(
              key: const Key('check-mail-field'),
              controller: ctrl,
              autofocus: true,
              autocorrect: false,
              keyboardType: TextInputType.emailAddress,
              onSubmitted: (_) => send(),
              decoration: InputDecoration(labelText: 'Почта гостя', hintText: 'anna@mail.ru', errorText: error),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
              FilledButton(onPressed: send, child: const Text('Отправить')),
            ],
          );
        },
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => ctrl.dispose());
    if (email == null) return;
    try {
      // Адрес — в справочник в РФ, в заявке его нет.
      if (uid.isEmpty || email.toLowerCase() != Pd.guestEmail(uid)) {
        await People.instance.put('session', s.id, extra: {'guestContact': email});
      }
      unawaited(GuestReceipt.mail(s.id).catchError((Object _) {}));
      messenger.showSnackBar(const SnackBar(content: Text('Чек уйдёт на почту в течение минуты. Нет письма — посмотрите в «Спаме»')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Не отправлено: ${humanError(e, lower: true)}')));
    }
  }

  void _openDetailsSaas(SessionModel s) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => DraggableScrollableSheet(
        initialChildSize: 0.85,
        minChildSize: 0.5,
        maxChildSize: 0.95,
        expand: false,
        builder: (context, scrollController) => Padding(
          padding: EdgeInsets.fromLTRB(16, 16, 16, 12 + MediaQuery.of(context).padding.bottom),
          child: ClosedCheckDetails(
            session: s,
            controller: scrollController,
            camera: s.closedAt != null ? CameraRecordButton(at: s.closedAt!) : null,
            actions: [
              if (!s.isCancelled && !s.closedWithoutPayment && !s.training) ...[
                OutlinedButton.icon(
                  key: const Key('check-mail'),
                  onPressed: () => _mailReceipt(s),
                  icon: const Icon(Icons.forward_to_inbox_outlined),
                  label: const Text('Чек на почту'),
                ),
                const SizedBox(height: 8),
              ],
              // Отменённый заказ — не продажа: возвращать и исправлять нечего.
              if (s.isCancelled)
                const SizedBox.shrink()
              else if (s.refunded) ...[
                Center(
                  child: Chip(
                    label: Text(s.reopenedTo.isNotEmpty ? 'Чек переоткрыт и исправлен' : 'Возврат оформлен'),
                    avatar: Icon(s.reopenedTo.isNotEmpty ? Icons.edit_note : Icons.undo, size: 16),
                  ),
                ),
                // Банк не ответил или кассу закрыли: деньги можно вернуть и позже.
                if (RefundMoney.hasOnline(s) && s.reopenedTo.isEmpty) ...[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    key: const Key('check-refund-online'),
                    onPressed: () => RefundMoney.returnOnline(context, s),
                    icon: const Icon(Icons.currency_exchange_rounded),
                    label: const Text('Вернуть онлайн-оплату или проверить'),
                  ),
                ],
              ]
              else ...[
                if (widget.admin) ...[
                  FilledButton.tonalIcon(
                    onPressed: () {
                      Navigator.pop(context);
                      _confirmReopen(s);
                    },
                    icon: const Icon(Icons.edit_note),
                    label: const Text('Переоткрыть чек'),
                  ),
                  const SizedBox(height: 8),
                ],
                if (PartRefund.possible(s)) ...[
                  OutlinedButton.icon(
                    key: const Key('check-part'),
                    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                    onPressed: () {
                      Navigator.pop(context);
                      _pickPart(s);
                    },
                    icon: const Icon(Icons.playlist_remove_rounded),
                    label: const Text('Вернуть часть блюд'),
                  ),
                  const SizedBox(height: 8),
                ],
                FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: AppColors.danger, minimumSize: const Size.fromHeight(52)),
                  onPressed: () {
                    Navigator.pop(context);
                    _confirmRefund(s);
                  },
                  icon: const Icon(Icons.undo),
                  label: const Text('Оформить возврат'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  String _formatDateTime(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.day)}.${two(d.month)} ${two(d.hour)}:${two(d.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.admin ? 'Чеки' : 'История чеков')),
      body: CenteredBody(
        maxWidth: 760,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    label: const Text('Сегодня'),
                    selected: _period == _Period.today,
                    onSelected: (_) {
                      setState(() => _period = _Period.today);
                      _load();
                    },
                  ),
                  ChoiceChip(
                    label: const Text('7 дней'),
                    selected: _period == _Period.week,
                    onSelected: (_) {
                      setState(() => _period = _Period.week);
                      _load();
                    },
                  ),
                  ChoiceChip(
                    label: const Text('30 дней'),
                    selected: _period == _Period.month,
                    onSelected: (_) {
                      setState(() => _period = _Period.month);
                      _load();
                    },
                  ),
                  ChoiceChip(
                    label: const Text('Свой период'),
                    selected: _period == _Period.custom,
                    onSelected: (_) => _pickCustomRange(),
                  ),
                ],
              ),
            ),
            Expanded(
              child: FutureBuilder<List<SessionModel>>(
                future: _future,
                builder: (context, snap) {
                  if (snap.connectionState == ConnectionState.waiting) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snap.hasError) {
                    return Center(
                        child: Text('Ошибка загрузки: ${humanError(snap.error, lower: true)}',
                            style: TextStyle(color: AppColors.danger)));
                  }
                  final sessions = snap.data ?? [];
                  if (sessions.isEmpty) {
                    if (kSaasMode) {
                      final today = _period == _Period.today;
                      return EmptyStateCard(
                        icon: Icons.receipt_long_outlined,
                        title: today ? 'Сегодня закрытых чеков пока нет' : 'За этот период закрытых чеков нет',
                        text: today ? 'Закрытые счета появятся здесь сразу после оплаты.' : 'Попробуйте период побольше.',
                        actionLabel: _period == _Period.today
                            ? 'Показать за 7 дней'
                            : _period == _Period.week
                                ? 'Показать за 30 дней'
                                : null,
                        onAction: () {
                          setState(() => _period = _period == _Period.today ? _Period.week : _Period.month);
                          _load();
                        },
                      );
                    }
                    return const Center(child: Text('За этот период закрытых чеков нет'));
                  }
                  return RefreshIndicator(
                    onRefresh: () async => _load(),
                    child: ListView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
                      itemCount: sessions.length,
                      itemBuilder: (context, index) {
                        final s = sessions[index];
                        final off = s.refunded || (kSaasMode && s.isCancelled);
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Material(
                          color: AppColors.surface,
                          borderRadius: BorderRadius.circular(22),
                          clipBehavior: Clip.antiAlias,
                          child: ListTile(
                          contentPadding: const EdgeInsets.fromLTRB(16, 4, 18, 4),
                          leading: Icon(
                              s.refunded
                                  ? Icons.undo
                                  : off
                                      ? Icons.block
                                      : Icons.receipt_long,
                              color: s.refunded ? AppColors.warning : (off ? AppColors.textMuted : AppColors.accent)),
                          title: Text('${s.tableName} · ${s.employeeName}'),
                          subtitle: Text(
                            '${_formatDateTime(s.startTime)} — ${s.closedAt != null ? _formatDateTime(s.closedAt!) : ''}'
                            '${s.refunded ? (s.reopenedTo.isNotEmpty ? '  ·  переоткрыт' : s.refundOf.isNotEmpty ? '  ·  возврат части чека' : '  ·  возврат оформлен') : ''}'
                            '${!s.refunded && s.partRefunds.isNotEmpty ? '  ·  часть блюд вернули' : ''}'
                            '${kSaasMode && s.isCancelled ? '  ·  ${s.cancelLabel}' : ''}'
                            '${s.reopenedFrom.isNotEmpty ? '  ·  исправленный' : ''}',
                          ),
                          trailing: Text(
                            rub(s.totalWithDiscount),
                            style: TextStyle(
                              fontSize: 17,
                              letterSpacing: -0.3,
                              fontWeight: FontWeight.w700,
                              decoration: off ? TextDecoration.lineThrough : null,
                              color: off ? AppColors.textMuted : null,
                            ),
                          ),
                          onTap: () => _openDetails(s),
                        )));
                      },
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}