import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../build_info.dart';
import '../../models/employee.dart';
import '../../models/payroll_adjustment.dart';
import '../../models/session_model.dart';
import '../../models/shift_model.dart';
import '../../services/payroll_item_bonus.dart';
import '../../models/staff_shift_model.dart';
import '../../services/firestore_service.dart';
import '../../services/payroll_calculator.dart';
import '../../services/payroll_sales.dart';
import '../../utils/sale_kind.dart';
import '../../services/tips_service.dart';
import '../../utils/bill_split.dart';
import '../../utils/table_label.dart';
import '../../utils/human_error.dart';
import '../../utils/payroll_guard.dart';
import '../../utils/adaptive.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/parse.dart';
import '../../utils/ask_date.dart';

/// Расчёт зарплаты сотрудников за выбранный период: часы и смены (ставка
/// за час или оклад за смену + переработка) — из «Смены сотрудников»,
/// проценты — с закрытых чеков (PayrollSales): официанту с чеков, которые
/// он вёл, кальянщику с кальянов, бармену с бара. Только реально
/// полученные деньги: возвраты, «за счёт заведения», бонусы и закрытие
/// без оплаты процента не дают. Ставки — действовавшие в момент смены.
///
/// Всё, что стоит проверить глазами, помечено в карточке: ручные правки
/// часов (и кто их сделал), правки самому себе, очень длинные смены,
/// изменение ставок в этом периоде.
class PayrollScreen extends StatefulWidget {
  /// Кто работает с экраном — подписывает премии, штрафы и выплаты.
  /// Себе их не выписывает, если есть другой администратор (PayrollGuard).
  final Employee? actor;
  const PayrollScreen({super.key, this.actor});

  String get actorName => actor?.name ?? '';

  @override
  State<PayrollScreen> createState() => _PayrollScreenState();
}

class _PayrollScreenState extends State<PayrollScreen> {
  final _fs = FirestoreService();
  late DateTime _rangeStart;
  late DateTime _rangeEnd;
  bool _loading = true;
  String? _error;
  List<PayrollResult> _results = [];
  List<Employee> _unconfigured = [];

  /// Чаевые «всей смене», которые не на кого было поделить (никто не
  /// отмечал начало смены), и чаевые по именам, которых больше нет.
  double _unassignedTips = 0;

  /// Номера работающих сейчас: остальные в расчёте — уволенные.
  Set<String> _active = const {};

  /// Кальяны и бар, с которых процент некому было начислить.
  Map<String, double> _unassignedSales = const {};

  /// Премии, штрафы, авансы и выплаты за период по сотрудникам.
  Map<String, List<PayrollAdjustment>> _adj = const {};

  /// Бонусы за продажу позиций (MenuItem.staffBonus) по сотрудникам.
  Map<String, ItemBonus> _itemBonus = const {};

  List<PayrollAdjustment> _adjOf(String id) => _adj[id] ?? const [];

  /// Начислено: зарплата + бонусы за позиции + премии − штрафы.
  double _accrued(PayrollResult r) =>
      r.wages +
      (_itemBonus[r.employee.id]?.amount ?? 0) +
      _adjOf(r.employee.id).fold<double>(0, (a, x) => a + x.signedAccrual);

  double _paidOut(PayrollResult r) => _adjOf(r.employee.id).fold<double>(0, (a, x) => a + x.paidOut);

  /// Осталось выдать: начислено + чаевые − уже выдано (аванс, выплаты).
  double _left(PayrollResult r) => _accrued(r) + r.tips - _paidOut(r);

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _rangeStart = DateTime(now.year, now.month, 1);
    _rangeEnd = DateTime(now.year, now.month + 1, 1);
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final active = await _fs.employeesOnce();
      _active = {for (final e in active) e.id};
      // Уволенные — в расчёте за то, что успели отработать.
      final former = await _fs.formerEmployeesOnce().catchError((Object _) => <Employee>[]);
      final employees = [...active, for (final e in former) if (!_active.contains(e.id)) e];
      // Смены с запасом в сутки по краям и открытые — чтобы понять, кто был
      // на смене, когда закрыли чек (общий котёл кальянов и бара). Платим
      // только за смены, закончившиеся в периоде.
      final around = await _fs.closedStaffShiftsInRange(
          _rangeStart.subtract(const Duration(days: 1)), _rangeEnd.add(const Duration(days: 1)));
      final open = await _fs.openStaffShiftsOnce();
      final shifts = around
          .where((s) => s.endedAt != null && !s.endedAt!.isBefore(_rangeStart) && s.endedAt!.isBefore(_rangeEnd))
          .toList();
      final sessions = await _fs.closedSessionsInRange(_rangeStart, _rangeEnd);
      // Чек прошлого периода вернули в этом — процент с него снимаем здесь:
      // зарплату за прошлый уже выдали.
      final returns = [
        for (final s in await _fs.refundedSessionsInRange(_rangeStart, _rangeEnd))
          if (PayrollSales.isLateReturn(s, _rangeStart)) s,
      ];
      if (returns.isNotEmpty) {
        final first = returns.map((s) => s.closedAt!).reduce((a, b) => a.isBefore(b) ? a : b);
        final have = {for (final s in around) s.id};
        around.addAll([
          for (final s in await _fs.closedStaffShiftsInRange(first.subtract(const Duration(days: 1)), _rangeStart))
            if (!have.contains(s.id)) s,
        ]);
      }
      // Условия шагов выручки — на конец периода (для текущего — на сейчас).
      final now = DateTime.now();
      final stepsAt = _rangeEnd.isAfter(now) ? now : _rangeEnd.subtract(const Duration(seconds: 1));
      double sumOf(Iterable<SessionModel> list) => list.fold(0, (a, s) => a + PayrollSales.moneyOf(s));
      final venueRevenue =
          sumOf(sessions.where((s) => PayrollSales.counts(s, periodEnd: _rangeEnd))) - sumOf(returns);
      final sales = PayrollSales.attribute(
          sessions: sessions,
          returns: returns,
          periodEnd: _rangeEnd,
          employees: employees,
          shifts: [...around, ...open]);
      final adjustments = await _fs.payrollAdjustmentsInRange(_rangeStart, _rangeEnd);
      final adj = <String, List<PayrollAdjustment>>{};
      for (final a in adjustments) {
        adj.putIfAbsent(a.employeeId, () => []).add(a);
      }
      final menu = {for (final m in await _fs.menuItemsStream().first) m.id: m};
      final itemBonus = itemBonuses(sessions, menu, returns: returns, periodEnd: _rangeEnd);
      // Чаевые не должны ронять весь отчёт: если их не удалось загрузить,
      // зарплата всё равно посчитается.
      var tips = const <TipModel>[];
      try {
        tips = await TipsService.instance.paidInRange(_rangeStart, _rangeEnd);
      } catch (_) {}
      final tipShares = TipsService.sharesByEmployee(tips);
      final usedTipKeys = <String>{};

      final results = <PayrollResult>[];
      final unconfigured = <Employee>[];
      for (final emp in employees) {
        // Чаевые старых версий — по имени: тёзкам — один раз, а не каждому.
        final empTips = (tipShares[emp.id] ?? 0) +
            (usedTipKeys.add('name:${emp.name}') ? tipShares['name:${emp.name}'] ?? 0 : 0);
        usedTipKeys.add(emp.id);
        final empShifts = shifts.where((s) => s.employeeId == emp.id).toList();
        if (!_active.contains(emp.id) &&
            empShifts.isEmpty &&
            sales.of(emp.id).isEmpty &&
            empTips <= 0 &&
            !adj.containsKey(emp.id) &&
            !itemBonus.containsKey(emp.id)) {
          continue;
        }
        if (!emp.payrollConfigured) {
          // Зарплата не настроена, но чаевые ему оставили — их всё равно
          // нужно выдать, поэтому карточка нужна.
          if (empTips > 0 || adj.containsKey(emp.id) || itemBonus.containsKey(emp.id)) {
            results.add(PayrollCalculator.calculate(employee: emp, closedShifts: empShifts, tips: empTips,
                venueRevenue: venueRevenue, periodEnd: stepsAt));
          } else {
            unconfigured.add(emp);
          }
          continue;
        }
        results.add(PayrollCalculator.calculate(
            employee: emp, closedShifts: empShifts, credits: sales.of(emp.id), tips: empTips,
            venueRevenue: venueRevenue, periodEnd: stepsAt));
      }
      final unassignedTips = tipShares.entries
          .where((e) => !usedTipKeys.contains(e.key))
          .fold<double>(0, (a, e) => a + e.value);
      results.sort((a, b) => b.total.compareTo(a.total));

      if (!mounted) return;
      setState(() {
        _results = results;
        _unconfigured = unconfigured;
        _unassignedTips = unassignedTips;
        _unassignedSales = sales.unassigned;
        _adj = adj;
        _itemBonus = itemBonus;
        _loading = false;
      });
    } catch (e) {
      // Ошибку показываем, а не оставляем вечный спиннер.
      if (!mounted) return;
      setState(() {
        _error = 'Не удалось загрузить: ${humanError(e, lower: true)}';
        _loading = false;
      });
    }
  }

  void _setThisMonth() {
    final now = DateTime.now();
    setState(() {
      _rangeStart = DateTime(now.year, now.month, 1);
      _rangeEnd = DateTime(now.year, now.month + 1, 1);
    });
    _load();
  }

  void _setLastMonth() {
    final now = DateTime.now();
    setState(() {
      _rangeStart = DateTime(now.year, now.month - 1, 1);
      _rangeEnd = DateTime(now.year, now.month, 1);
    });
    _load();
  }

  void _setHalfMonth() {
    // Частый формат оплаты — аванс/получка два раза в месяц.
    final now = DateTime.now();
    if (now.day <= 15) {
      setState(() {
        _rangeStart = DateTime(now.year, now.month, 1);
        _rangeEnd = DateTime(now.year, now.month, 16);
      });
    } else {
      setState(() {
        _rangeStart = DateTime(now.year, now.month, 16);
        _rangeEnd = DateTime(now.year, now.month + 1, 1);
      });
    }
    _load();
  }

  Future<void> _pickCustomRange() async {
    final picked = await askDays(
      context: context,
      firstDate: DateTime.now().subtract(const Duration(days: 730)),
      lastDate: DateTime.now().add(const Duration(days: 1)),
      initialDateRange:
          DateTimeRange(start: _rangeStart, end: _rangeEnd.subtract(const Duration(days: 1))),
    );
    if (picked == null) return;
    setState(() {
      _rangeStart = DateTime(picked.start.year, picked.start.month, picked.start.day);
      _rangeEnd =
          DateTime(picked.end.year, picked.end.month, picked.end.day).add(const Duration(days: 1));
    });
    _load();
  }

  String _fmtDay(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}.${d.year}';

  static String _numStr(double v) =>
      v == v.roundToDouble() ? v.toInt().toString() : v.toString().replaceAll('.', ',');

  /// «3 000 ₽», «766,50 ₽».
  static String _rub(double v) => formatKopecks((v * 100).round());

  /// «7,5» — часы с десятичной запятой, как принято в русском тексте.
  static String _hours(double v) => v.toStringAsFixed(1).replaceAll('.', ',');

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Зарплата')),
      body: CenteredBody(
        maxWidth: 900,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(8),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ActionChip(label: const Text('Пол-месяца'), onPressed: _setHalfMonth),
                  ActionChip(label: const Text('Этот месяц'), onPressed: _setThisMonth),
                  ActionChip(label: const Text('Прошлый месяц'), onPressed: _setLastMonth),
                  ActionChip(
                    avatar: const Icon(Icons.date_range, size: 16),
                    label: Text(
                        '${_fmtDay(_rangeStart)} – ${_fmtDay(_rangeEnd.subtract(const Duration(days: 1)))}'),
                    onPressed: _pickCustomRange,
                  ),
                ],
              ),
            ),
            StreamBuilder<List<StaffShiftModel>>(
              stream: _fs.openStaffShiftsStream(),
              builder: (context, snap) {
                // Только смены, начавшиеся до конца ВЫБРАННОГО периода — иначе
                // баннер пугал бы "не закрыто смен" из-за открытой смены,
                // которая к этому отчёту вообще не относится (например, смена
                // началась сегодня, а отчёт строится за прошлый месяц).
                final open = (snap.data ?? [])
                    .where((s) => s.startedAt.isBefore(_rangeEnd))
                    .toList();
                if (open.isEmpty) return const SizedBox.shrink();
                return Container(
                  width: double.infinity,
                  color: AppColors.wash(AppColors.warning, 0.12),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Text(
                    'Не закрыто смен: ${open.length} (${open.map((s) => s.employeeName).toSet().join(", ")}) — '
                    'их часы не войдут в расчёт, пока смена не закрыта. Закрыть её можно в разделе «Смены сотрудников».',
                    style: const TextStyle(fontSize: 12),
                  ),
                );
              },
            ),
            const Divider(height: 1),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                      ? Center(child: Text(_error!, textAlign: TextAlign.center))
                      : _results.isEmpty
                      ? Center(
                          child: Text(_unconfigured.isEmpty
                              ? 'Нет сотрудников'
                              : 'Ни у одного сотрудника не настроена зарплата.\n'
                                  'Откройте карточку сотрудника → «Зарплата».'),
                        )
                      : ListView(
                          children: [
                            _totalsCard(),
                            if (_unassignedTips > 0.5)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                                child: Text(
                                  'Чаевые без получателя: ${_rub(_unassignedTips)}'
                                  ' — «всей смене», когда никто не отмечал '
                                  'начало смены, или сотрудникам, которых уже нет в списке. '
                                  'Поделите их вручную.',
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                            for (final kind in [SaleKind.hookah, SaleKind.bar])
                              if ((_unassignedSales[kind] ?? 0) > 0.5)
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                                  child: Text(
                                    '${kind == SaleKind.hookah ? 'Кальяны' : 'Бар'} на ${_rub(_unassignedSales[kind]!)} — '
                                    'процент никому не начислен: на смене не было никого с процентом '
                                    '${kind == SaleKind.hookah ? 'с кальянов' : 'с бара'}.',
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                            ..._results.map(_employeeCard),
                            if (_unconfigured.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.all(16),
                                child: Text(
                                  'Без настроенной зарплаты: ${_unconfigured.map((e) => e.name).join(", ")}',
                                  style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                                ),
                              ),
                          ],
                        ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _totalsCard() {
    final totalPay = _results.fold<double>(0, (sum, r) => sum + _left(r));
    final totalHours = _results.fold<double>(0, (sum, r) => sum + r.totalHours);
    if (kSaasMode) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('ОСТАЛОСЬ ВЫДАТЬ', style: AppFonts.overline),
          const SizedBox(height: 2),
          FittedBox(fit: BoxFit.scaleDown, child: Text(_rub(totalPay), style: AppFonts.display(38))),
          Text(
            '${_fmtDay(_rangeStart)} – ${_fmtDay(_rangeEnd.subtract(const Duration(days: 1)))} · ${_hours(totalHours)} ч',
            style: TextStyle(fontSize: 13, color: AppColors.textMuted),
          ),
        ]),
      );
    }
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 6),
      color: Theme.of(context).colorScheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('${_fmtDay(_rangeStart)} – ${_fmtDay(_rangeEnd.subtract(const Duration(days: 1)))}'),
            Text('${_hours(totalHours)} ч · Осталось выдать: ${_rub(totalPay)}',
                style: const TextStyle(fontWeight: FontWeight.bold)),
          ],
        ),
      ),
    );
  }

  /// Кого раскрыли: у остальных — только имя и сумма.
  String _open = '';

  Widget _saasCard(PayrollResult r, List<Widget> details) {
    final emp = r.employee, open = _open == emp.id, left = _left(r), checks = _checks(r).isNotEmpty;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: open ? AppColors.brass : AppColors.border),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          InkWell(
            key: Key('payroll-${emp.id}'),
            onTap: () => setState(() => _open = open ? '' : emp.id),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
              child: Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(emp.name, style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 3),
                    Text(
                      '${r.shiftsCount} ${pluralRu(r.shiftsCount, 'смена', 'смены', 'смен')} · ${_hours(r.totalHours)} ч'
                      '${_active.contains(emp.id) ? '' : ' · уволен'}',
                      style: TextStyle(fontSize: 13, color: AppColors.textMuted),
                    ),
                    if (checks && !open)
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Text('Есть что проверить', style: TextStyle(fontSize: 13, color: AppColors.warning)),
                      ),
                  ]),
                ),
                const SizedBox(width: 12),
                Text(_rub(left),
                    style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        fontFeatures: AppFonts.tabular,
                        color: left < -0.5 ? AppColors.danger : AppColors.textPrimary)),
                Icon(open ? Icons.expand_less_rounded : Icons.expand_more_rounded, color: AppColors.textMuted),
              ]),
            ),
          ),
          if (open) ...[
            Divider(height: 1, color: AppColors.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                ...details,
                const SizedBox(height: 14),
                FilledButton(
                  key: Key('payroll-pay-${emp.id}'),
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                  onPressed: () => _addAdjustment(emp, PayrollAdjustment.payout, suggested: left),
                  child: const Text('Выдать'),
                ),
                const SizedBox(height: 4),
                Wrap(alignment: WrapAlignment.spaceBetween, children: [
                  TextButton(onPressed: () => _addAdjustment(emp, PayrollAdjustment.bonus), child: const Text('Премия')),
                  TextButton(onPressed: () => _addAdjustment(emp, PayrollAdjustment.penalty), child: const Text('Штраф')),
                  TextButton(onPressed: () => _copyPayslip(r), child: const Text('Расчётный листок')),
                ]),
              ]),
            ),
          ],
        ]),
      ),
    );
  }

  Widget _employeeCard(PayrollResult r) {
    final emp = r.employee;
    final rows = <Widget>[];
    if (emp.shiftRateEnabled) {
      rows.add(_row('Оклад за смену',
          '${r.shiftsPaid} × ${_rub(emp.shiftRate)}',
          _rub(r.shiftPay)));
    }
    if (emp.hourlyRateEnabled) {
      rows.add(_row('Обычные часы',
          '${_hours(r.normalHours)} ч × ${_rub(emp.hourlyRate)}',
          _rub(r.hourlyPay)));
    }
    if (emp.overtimeEnabled && r.overtimeHours > 0 && r.overtimePay > 0) {
      rows.add(_row(
          'Переработка',
          '${_hours(r.overtimeHours)} ч × ${_rub(r.overtimeHourPrice)}',
          _rub(r.overtimePay)));
    }
    String pct(double pay, double base) => base > 0 ? '${_numStr(((pay / base) * 1000).round() / 10)}%' : '';
    if (r.checkPay > 0 || (emp.salesPercentEnabled && emp.salesPercentRate > 0)) {
      rows.add(_row('С чеков', '${pct(r.checkPay, r.checkRevenue)} от ${_rub(r.checkRevenue)}', _rub(r.checkPay)));
    }
    if (r.hookahPay > 0 || (emp.salesPercentEnabled && emp.hookahPercentRate > 0)) {
      rows.add(_row(
          'С кальянов',
          '${pct(r.hookahPay, r.hookahRevenue)} от ${_rub(r.hookahRevenue)}'
              '${r.hookahRevenue > r.hookahPersonal + 0.5 ? ' (свои ${_rub(r.hookahPersonal)}, доля смены ${_rub(r.hookahRevenue - r.hookahPersonal)})' : ''}',
          _rub(r.hookahPay)));
    }
    if (r.barPay > 0 || (emp.salesPercentEnabled && emp.barPercentRate > 0)) {
      rows.add(_row(
          'С бара',
          '${pct(r.barPay, r.barRevenue)} от ${_rub(r.barRevenue)}'
              '${r.barRevenue > r.barPersonal + 0.5 ? ' (свои ${_rub(r.barPersonal)}, доля смены ${_rub(r.barRevenue - r.barPersonal)})' : ''}',
          _rub(r.barPay)));
    }
    final ib = _itemBonus[emp.id];
    if (ib != null && ib.amount > 0) {
      rows.add(_row('За продажу позиций',
          ib.qtyByItem.entries.map((e) => '${e.key} × ${e.value}').join(', '), _rub(ib.amount)));
    }
    if (r.revenueStepBonus > 0.005) {
      final earned = r.revenueSteps.where((s) => s.bonusFor(r.venueRevenue) > 0).length;
      rows.add(_row(
        'Бонус за выручку',
        '$earned ${pluralRu(earned, 'шаг', 'шага', 'шагов')} из ${r.revenueSteps.length} · выручка ${_rub(r.venueRevenue)}',
        _rub(r.revenueStepBonus),
      ));
    }
    for (final a in _adjOf(emp.id).where((a) => a.isAccrual)) {
      rows.add(_adjRow(a));
    }
    if (r.tips > 0) {
      rows.add(_row('Чаевые', 'от гостей, не зарплата',
          _rub(r.tips)));
    }
    final payouts = _adjOf(emp.id).where((a) => !a.isAccrual).toList();
    if (kSaasMode) {
      return _saasCard(r, [
        ...rows,
        ..._checks(r),
        if (rows.length > 1 || payouts.isNotEmpty) ...[
          Divider(height: 20, color: AppColors.border),
          _row('Начислено', '', _rub(_accrued(r))),
          for (final a in payouts) _adjRow(a),
        ],
      ]);
    }

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text('${emp.name}${_active.contains(emp.id) ? '' : ' · уволен'}',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                ),
                Text(
                    '${r.shiftsCount} ${pluralRu(r.shiftsCount, 'смена', 'смены', 'смен')} · '
                    '${_hours(r.totalHours)} ч',
                    style: TextStyle(fontSize: 12, color: AppColors.textMuted)),
              ],
            ),
            const SizedBox(height: 6),
            ...rows,
            ..._checks(r),
            const Divider(),
            _row('Начислено', 'зарплата, бонусы, премии и штрафы', _rub(_accrued(r))),
            if (r.tips > 0) _row('Чаевые', '', _rub(r.tips)),
            for (final a in payouts) _adjRow(a),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('Осталось выдать', style: TextStyle(fontWeight: FontWeight.bold)),
                Text(_rub(_left(r)),
                    style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                        color: _left(r) < -0.5 ? AppColors.danger : null)),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: () => _addAdjustment(emp, PayrollAdjustment.bonus),
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('Премия'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _addAdjustment(emp, PayrollAdjustment.penalty),
                  icon: const Icon(Icons.remove, size: 16),
                  label: const Text('Штраф'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _addAdjustment(emp, PayrollAdjustment.payout, suggested: _left(r)),
                  icon: const Icon(Icons.payments_outlined, size: 16),
                  label: const Text('Выдать'),
                ),
                TextButton.icon(
                  onPressed: () => _copyPayslip(r),
                  icon: const Icon(Icons.copy, size: 16),
                  label: const Text('Расчётный листок'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Что стоит проверить: ручные правки часов, правки самому себе, очень
  /// длинные смены, изменение ставок в этом периоде.
  List<Widget> _checks(PayrollResult r) {
    final notes = <String>[];
    if (r.manualShifts > 0) {
      final who = r.editors.isEmpty ? '' : ' — ${r.editors.join(', ')}';
      notes.add('Часы правили вручную: ${r.manualShifts} ${pluralRu(r.manualShifts, 'смена', 'смены', 'смен')}, '
          '${_hours(r.manualHours)} ч$who');
    }
    if (r.selfEditedShifts > 0) {
      notes.add('Сам себе указал время: ${r.selfEditedShifts} ${pluralRu(r.selfEditedShifts, 'раз', 'раза', 'раз')}');
    }
    if (r.longShifts > 0) {
      notes.add('Смены длиннее ${PayrollCalculator.longShiftHours.round()} ч: ${r.longShifts}');
    }
    String shifts(int n) => '$n ${pluralRu(n, 'смена', 'смены', 'смен')}';
    if (r.autoShifts > 0) notes.add('Уход не отмечен, касса закрыла сама: ${shifts(r.autoShifts)}');
    if (r.shortShifts > 0) notes.add('Оклад за смену короче часа: ${shifts(r.shortShifts)}');
    if (r.doubleDays > 0) notes.add('Два оклада за одни сутки: дней ${r.doubleDays}');
    if (r.overlapHours > 0.01) notes.add('Смены накрыли друг друга: ${_hours(r.overlapHours)} ч оплачены один раз');
    final changes = r.employee.payHistory
        .where((c) => !c.at.isBefore(_rangeStart) && c.at.isBefore(_rangeEnd))
        .toList();
    for (final c in changes) {
      notes.add('Оплату изменили ${_fmtDay(c.at)}${c.byName.isNotEmpty ? ' (${c.byName == r.employee.name ? 'сам' : c.byName})' : ''}: '
          '${c.terms.summary()}');
    }
    if (notes.isEmpty) return const [];
    return [
      const SizedBox(height: 6),
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: AppColors.wash(AppColors.warning, 0.12),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Проверьте', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5)),
            const SizedBox(height: 2),
            for (final n in notes) Text('• $n', style: const TextStyle(fontSize: 12.5)),
          ],
        ),
      ),
    ];
  }

  /// Строка премии/штрафа/выплаты с отменой долгим нажатием.
  Widget _adjRow(PayrollAdjustment a) => InkWell(
        onLongPress: () => _cancelAdjustment(a),
        child: _row(
          a.label,
          '${_fmtDay(a.at)}${a.comment.isEmpty ? '' : ' — ${a.comment}'}',
          '${a.type == PayrollAdjustment.penalty || !a.isAccrual ? '−' : '+'}${_rub(a.amount)}',
        ),
      );

  /// Премии, выплаты и их отмена самому себе — как свои смены и ставки.
  bool _guard(String employeeId) {
    final me = widget.actor;
    if (me == null) return true;
    final all = [for (final r in _results) r.employee, ..._unconfigured];
    final reason = PayrollGuard.ownRecordBlock(me, employeeId, all, what: 'свои премии и выплаты');
    if (reason == null) return true;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(reason)));
    return false;
  }

  Future<void> _addAdjustment(Employee emp, String type, {double suggested = 0}) async {
    if (!_guard(emp.id)) return;
    // Деньги из ящика: без записи в «Наличных в кассе» смена закрылась бы с
    // недостачей. Прошлый период тоже выдают сегодня — из сегодняшней кассы.
    ShiftModel? drawer;
    if (kSaasMode && type == PayrollAdjustment.payout) {
      drawer = await _fs.openShiftStream().first.timeout(const Duration(seconds: 5)).catchError((Object _) => null);
      if (!mounted) return;
    }
    var fromDrawer = false;
    final amountCtrl = TextEditingController(text: suggested > 0.5 ? numText(suggested) : '');
    final commentCtrl = TextEditingController();
    var kind = type;
    final title = switch (type) {
      PayrollAdjustment.bonus => 'Премия',
      PayrollAdjustment.penalty => 'Штраф',
      _ => 'Выдать деньги',
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSt) => AlertDialog(
          scrollable: true,
          title: Text('$title — ${emp.name}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (type == PayrollAdjustment.payout)
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: PayrollAdjustment.advance, label: Text('Аванс')),
                    ButtonSegment(value: PayrollAdjustment.payout, label: Text('Расчёт')),
                  ],
                  selected: {kind},
                  onSelectionChanged: (v) => setSt(() => kind = v.first),
                ),
              TextField(
                controller: amountCtrl,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'Сумма, ₽'),
              ),
              if (type == PayrollAdjustment.payout)
                ValueListenableBuilder(
                  valueListenable: amountCtrl,
                  builder: (_, v, __) {
                    final over = (parsePrice(v.text) ?? 0) - (suggested > 0 ? suggested : 0);
                    return Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        over > 0.5
                            ? 'Больше, чем осталось выдать, на ${_rub(over)}'
                            : 'Осталось выдать ${_rub(suggested > 0 ? suggested : 0)}',
                        style: TextStyle(fontSize: 13, color: over > 0.5 ? AppColors.warning : AppColors.textMuted),
                      ),
                    );
                  },
                ),
              if (drawer != null)
                SwitchListTile(
                  key: const Key('payroll-drawer'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Наличными из кассы'),
                  subtitle: const Text('Запишется выплатой в «Наличных в кассе»'),
                  value: fromDrawer,
                  onChanged: (v) => setSt(() => fromDrawer = v),
                ),
              const SizedBox(height: 12),
              TextField(
                controller: commentCtrl,
                maxLength: 100,
                decoration: InputDecoration(
                    labelText: type == PayrollAdjustment.penalty ? 'За что' : 'Комментарий (необязательно)'),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Записать')),
          ],
        ),
      ),
    );
    if (ok != true) return;
    final amount = parsePrice(amountCtrl.text) ?? 0;
    if (amount <= 0) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Впишите сумму больше нуля')));
      return;
    }
    // Запись — внутри выбранного периода: иначе она не попала бы в отчёт.
    final now = DateTime.now();
    final at = now.isBefore(_rangeEnd) && !now.isBefore(_rangeStart) ? now : _rangeEnd.subtract(const Duration(minutes: 1));
    try {
      await _fs.addPayrollAdjustment(PayrollAdjustment(
        employeeId: emp.id,
        employeeName: emp.name,
        type: kind,
        amount: amount,
        comment: commentCtrl.text.trim(),
        at: at,
        createdBy: widget.actorName,
      ), cashShiftId: fromDrawer ? drawer!.id : '');
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось записать: ${humanError(e, lower: true)}')));
      }
    }
  }

  Future<void> _cancelAdjustment(PayrollAdjustment a) async {
    if (!_guard(a.employeeId)) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Отменить: ${a.label.toLowerCase()} ${_rub(a.amount)}?'),
        content: const Text('Запись останется в истории с пометкой «отменена» и не войдёт в расчёт.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Нет')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Отменить запись')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _fs.cancelPayrollAdjustment(a, widget.actorName);
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось отменить: ${humanError(e, lower: true)}')));
      }
    }
  }

  /// Расчётный листок текстом — отправить сотруднику в мессенджер.
  void _copyPayslip(PayrollResult r) {
    final emp = r.employee;
    final b = StringBuffer()
      ..writeln('Расчётный листок: ${emp.name}')
      ..writeln('Период: ${_fmtDay(_rangeStart)} – ${_fmtDay(_rangeEnd.subtract(const Duration(days: 1)))}')
      ..writeln('Смен: ${r.shiftsCount}, часов: ${_hours(r.totalHours)}');
    void line(String label, double v) {
      if (v.abs() > 0.004) b.writeln('$label: ${_rub(v)}');
    }

    line('Оклад за смены', r.shiftPay);
    line('Почасовая оплата', r.hourlyPay);
    line('Переработка', r.overtimePay);
    line('Процент с продаж', r.salesPercentPay);
    line('За продажу позиций', _itemBonus[emp.id]?.amount ?? 0);
    line('Бонус за выручку', r.revenueStepBonus);
    for (final a in _adjOf(emp.id).where((a) => a.isAccrual)) {
      b.writeln('${a.label}${a.comment.isEmpty ? '' : ' (${a.comment})'}: ${a.type == PayrollAdjustment.penalty ? '−' : ''}${_rub(a.amount)}');
    }
    b.writeln('Начислено: ${_rub(_accrued(r))}');
    line('Чаевые', r.tips);
    for (final a in _adjOf(emp.id).where((a) => !a.isAccrual)) {
      b.writeln('${a.label} ${_fmtDay(a.at)}: −${_rub(a.amount)}');
    }
    b.writeln('Осталось выдать: ${_rub(_left(r))}');
    Clipboard.setData(ClipboardData(text: b.toString()));
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Расчётный листок скопирован — отправьте сотруднику')));
  }

  Widget _row(String label, String detail, String amount) {
    if (kSaasMode) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label, style: const TextStyle(fontSize: 15)),
              if (detail.isNotEmpty) Text(detail, style: TextStyle(fontSize: 12.5, height: 1.35, color: AppColors.textMuted)),
            ]),
          ),
          const SizedBox(width: 12),
          Text(amount, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, fontFeatures: AppFonts.tabular)),
        ]),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(child: Text('$label: $detail', style: const TextStyle(fontSize: 13))),
          Text(amount, style: const TextStyle(fontSize: 13)),
        ],
      ),
    );
  }
}
