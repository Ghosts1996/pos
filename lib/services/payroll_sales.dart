import '../models/employee.dart';
import '../models/session_model.dart';
import '../models/staff_shift_model.dart';
import '../utils/promo_policy.dart';
import '../utils/sale_kind.dart';
import '../utils/shift_crew.dart';
import 'ware_break.dart';

/// Продажа, с которой сотруднику положен процент.
class SaleCredit {
  /// Когда закрыт чек — по ставке этого момента и считается процент.
  final DateTime at;

  /// 'check' — чек, который сотрудник вёл (открыл стол); 'hookah' или
  /// 'bar' — позиции этого вида.
  final String base;

  /// Сумма, реально полученная деньгами (наличные, карта, терминал,
  /// агрегатор доставки), —
  /// без скидок, бонусов и «за счёт заведения».
  final double amount;

  /// Для 'check': сколько из [amount] — кальяны (процент «с чеков» может
  /// их не брать).
  final double hookahAmount;

  /// Для 'hookah'/'bar': добавил сам (true) или доля общего котла смены.
  final bool personal;

  const SaleCredit({
    required this.at,
    required this.base,
    required this.amount,
    this.hookahAmount = 0,
    this.personal = true,
  });
}

/// Итог распределения продаж периода.
class PayrollSalesResult {
  final Map<String, List<SaleCredit>> credits;

  /// Кальяны и бар, процент с которых некому было начислить: на смене не
  /// было никого с таким процентом. Сумма по видам.
  final Map<String, double> unassigned;

  const PayrollSalesResult(this.credits, this.unassigned);

  List<SaleCredit> of(String employeeId) => credits[employeeId] ?? const [];
}

/// Раскладывает выручку закрытых чеков по сотрудникам:
///  • официанту — процент с чеков, которые он вёл (открыл стол);
///  • кальяны — тому, кто их добавил в чек, если у него есть процент с
///    кальянов; иначе поровну на всех, у кого такой процент и кто был на
///    смене, когда закрыли чек;
///  • напитки бара — так же, по проценту с бара.
///
/// Чтобы процент нельзя было «нарисовать»: считаем только деньги,
/// реально полученные за чек (наличные + карта + терминал + агрегатор
/// доставки), — чек «за счёт
/// заведения», оплата бонусами, закрытие без оплаты и возвраты процента не
/// дают; кто добавил позицию, касса пишет сама по PIN, переписать чужую
/// позицию на себя нельзя.
///
/// Чек вернули уже после конца периода, когда зарплату за него отдали: в том
/// периоде он остаётся, а процент снимается в периоде возврата.
class PayrollSales {
  PayrollSales._();

  /// Какая доля счёта оплачена деньгами (0…1): с бонусов, «за счёт
  /// заведения» и закрытия без оплаты процента нет.
  static double moneyShare(SessionModel s) {
    final money = moneyOf(s);
    final total = s.totalWithDiscount;
    if (money <= 0 || total <= 0) return 0;
    return money >= total ? 1 : money / total;
  }

  /// Деньги за чек. Депозит гость внёс раньше — это тоже деньги.
  static double moneyOf(SessionModel s) =>
      s.paymentCash + s.paymentCard + s.paymentTerminal + s.paymentAggregator + s.paymentDeposit;

  /// Возвраты до этого дня уже вычтены из периода продажи — второй раз нельзя.
  static final lateRefundsFrom = DateTime(2026, 12, 25);

  /// Чек идёт в зарплату периода до [periodEnd].
  static bool counts(SessionModel s, {DateTime? periodEnd}) {
    if (s.status != 'closed' || s.closedAt == null || s.closedWithoutPayment) return false;
    final r = s.refundedAt;
    return !s.refunded || (periodEnd != null && r != null && !r.isBefore(periodEnd) && !r.isBefore(lateRefundsFrom));
  }

  /// Возврат этого периода по чеку, за который заплатили в прошлом.
  static bool isLateReturn(SessionModel s, DateTime periodStart) {
    final r = s.refundedAt, c = s.closedAt;
    return s.refunded && s.status == 'closed' && !s.closedWithoutPayment && r != null && c != null &&
        c.isBefore(periodStart) && !r.isBefore(lateRefundsFrom);
  }

  /// [returns] — чеки прошлых периодов, возвращённые в этом: их процент
  /// снимается у тех же людей.
  static PayrollSalesResult attribute({
    required List<SessionModel> sessions,
    List<SessionModel> returns = const [],
    DateTime? periodEnd,
    required List<Employee> employees,
    required List<StaffShiftModel> shifts,
  }) {
    final byId = {for (final e in employees) e.id: e};
    final byName = <String, Employee>{};
    for (final e in employees) {
      byName.putIfAbsent(e.name, () => e);
    }
    final liveShifts = shifts.where((s) => !s.cancelled).toList();
    final credits = <String, List<SaleCredit>>{};
    final unassigned = <String, double>{SaleKind.hookah: 0, SaleKind.bar: 0};

    void credit(String id, SaleCredit c) => (credits[id] ??= []).add(c);

    void add(SessionModel s, int sign) {
      final at = s.closedAt!;
      final factor = moneyShare(s);
      if (factor <= 0) return;

      var all = 0.0;
      var hookah = 0.0;
      // Позиции бара и кальяна: [вид] → список (сумма, кто сколько добавил, штук).
      final pools = <String, double>{SaleKind.hookah: 0, SaleKind.bar: 0};
      for (final item in s.orderItems) {
        // Плата за разбитую посуду — возмещение, а не продажа.
        if (item.qty <= 0 || WareBreak.isLine(item)) continue;
        final discount = PromoPolicy.restricted(item) ? 0.0 : s.discountPercent / 100;
        final amount = item.total * (1 - discount) * factor;
        if (amount <= 0) continue;
        all += amount;
        final kind = item.effectiveKind;
        if (kind == SaleKind.hookah) hookah += amount;
        if (kind != SaleKind.hookah && kind != SaleKind.bar) continue;

        var attributedQty = 0;
        item.by.forEach((empId, n) {
          final q = n < item.qty - attributedQty ? n : item.qty - attributedQty;
          final e = byId[empId];
          if (q <= 0 || e == null) return;
          if (e.termsAt(at).percentFor(kind) <= 0) return; // нет процента — его штуки в общий котёл
          final share = amount * q / item.qty;
          credit(empId, SaleCredit(at: at, base: kind, amount: share * sign));
          attributedQty += q;
        });
        final rest = amount * (item.qty - attributedQty).clamp(0, item.qty) / item.qty;
        pools[kind] = pools[kind]! + rest;
      }

      // Официанту — процент с чека, который он вёл.
      final waiter = s.employeeId.isNotEmpty ? byId[s.employeeId] : byName[s.employeeName];
      if (waiter != null && all > 0) {
        credit(waiter.id, SaleCredit(at: at, base: 'check', amount: all * sign, hookahAmount: hookah * sign));
      }

      // Общий котёл: поровну на всех с этим процентом, кто был на смене.
      pools.forEach((kind, amount) {
        if (amount <= 0) return;
        final onShift = <String>{
          for (final sh in liveShifts)
            // Забытую открытой смену дальше 16 часов на смену не считаем: иначе
            // долю котла получал бы тот, кто давно ушёл.
            if (!sh.effectiveStart.isAfter(at) && at.isBefore(sh.endedAt ?? sh.startedAt.add(staleShiftAfter)))
              sh.employeeId,
        };
        final eligible = onShift.where((id) => (byId[id]?.termsAt(at).percentFor(kind) ?? 0) > 0).toList();
        if (eligible.isEmpty) {
          unassigned[kind] = unassigned[kind]! + amount * sign;
          return;
        }
        final share = amount / eligible.length;
        for (final id in eligible) {
          credit(id, SaleCredit(at: at, base: kind, amount: share * sign, personal: false));
        }
      });
    }

    for (final s in sessions) {
      if (counts(s, periodEnd: periodEnd)) add(s, 1);
    }
    for (final s in returns) {
      add(s, -1);
    }
    return PayrollSalesResult(credits, unassigned);
  }
}
