import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../build_info.dart';
import '../data/app_db.dart';
import '../models/cash_op.dart';
import '../models/client_models.dart';
import '../models/fiscal_receipt.dart';
import 'app_scope.dart';
import 'fiscal_queue.dart';
import 'kassa_service.dart';
import '../utils/parse.dart';

/// Депозиты и долги гостей (только SaaS). Настройки — Касса · Админ →
/// «Депозиты и долги» (документ settings/wallet), живьём на всех кассах.
///
/// • Депозит — деньги гостя, внесённые заранее: чек «аванс» (54-ФЗ — в
///   момент получения денег), при оплате счёта — зачёт аванса.
/// • Долг — счёт закрыт «в долг»: чек «передача в кредит» (весь счёт) или
///   «частичный расчёт и кредит» (часть), при погашении — «оплата кредита».
///   Давать в долг может только администратор (PIN из 6 цифр).
/// • Депозит стола — минимальная сумма заказа за столом. Недобор либо
///   сгорает (строка «Депозит стола» в счёте), либо нет — переключатель.
class WalletSettings {
  WalletSettings._();

  static bool depositsOn = false;
  static bool tableDepositOn = false;

  /// Недобор до депозита стола остаётся заведению (строка в счёте).
  static bool tableDepositBurn = false;
  static bool debtsOn = false;

  /// Лимит долга на гостя по умолчанию, ₽. У гостя может быть свой.
  static double debtLimit = 5000;

  /// Гость видит свой долг в приложении.
  static bool debtShowGuest = true;

  /// При оплате счёта касса предлагает заодно погасить долг гостя.
  static bool debtRepayOnPay = true;

  /// Напоминать владельцу в бот о долгах старше N дней (0 — не напоминать).
  static int remindDays = 14;

  static const defaultDebtLimit = 5000.0;

  static StreamSubscription<dynamic>? _sub;

  static void watch() {
    _sub?.cancel();
    if (!kSaasMode) return;
    try {
      _sub = AppScope.col('settings').doc('wallet').snapshots().listen((d) => apply(d.data()), onError: (Object _) {});
    } catch (_) {}
  }

  static void apply(Object? raw) {
    final m = raw is Map ? raw : const {};
    depositsOn = m['depositsOn'] == true;
    tableDepositOn = m['tableDepositOn'] == true;
    tableDepositBurn = m['tableDepositBurn'] == true;
    debtsOn = m['debtsOn'] == true;
    debtLimit = cleanMoney(m['debtLimit'], fallback: defaultDebtLimit);
    debtShowGuest = m['debtShowGuest'] != false;
    debtRepayOnPay = m['debtRepayOnPay'] != false;
    final r = m['remindDays'];
    remindDays = (r is num ? r.round() : int.tryParse('$r') ?? 14).clamp(0, 365);
  }

  static Map<String, dynamic> toMap({
    required bool depositsOn,
    required bool tableDepositOn,
    required bool tableDepositBurn,
    required bool debtsOn,
    required double debtLimit,
    required bool debtShowGuest,
    required bool debtRepayOnPay,
    int remindDays = 14,
  }) =>
      {
        'depositsOn': depositsOn,
        'tableDepositOn': tableDepositOn,
        'tableDepositBurn': tableDepositBurn,
        'debtsOn': debtsOn,
        'debtLimit': debtLimit,
        'debtShowGuest': debtShowGuest,
        'debtRepayOnPay': debtRepayOnPay,
        'remindDays': remindDays,
        'updatedAt': FieldValue.serverTimestamp(),
      };

  /// Сумма из поля ввода: «5 000», «2500,50»; мусор или минус — [fallback].
  static double cleanMoney(Object? v, {double fallback = 0}) {
    final n = v is num ? v.toDouble() : parseNumber('$v'.replaceAll(RegExp(r'[\s ₽]'), '').replaceAll(',', '.'));
    if (n == null || !n.isFinite || n < 0 || n > 10000000) return fallback;
    return (n * 100).roundToDouble() / 100;
  }

  /// Тестам — вернуть всё как было.
  static void reset() => apply(const {});

  /// Включить или выключить депозиты и долги из «Профиля заведения»: меняются
  /// только эти два флага, остальные настройки (лимит, депозит стола…) — как были.
  static Future<void> setFeatures({required bool deposits, required bool debts}) async {
    await AppScope.col('settings').doc('wallet').set({
      'depositsOn': deposits,
      'debtsOn': debts,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    depositsOn = deposits;
    debtsOn = debts;
  }

  /// Текущие флаги с сервера (или копии на устройстве), для экранов настроек.
  static Future<({bool deposits, bool debts})> loadFeatures() async {
    try {
      final d = (await AppScope.col('settings').doc('wallet').get()).data();
      if (d != null) apply(d);
    } catch (_) {}
    return (deposits: depositsOn, debts: debtsOn);
  }
}

/// Одна операция кошелька гостя — документ walletOps/{id} (рядом с
/// bonusOperations: у сети — общий на все точки).
class WalletOp {
  final String id;
  final String clientUid;

  /// deposit_in | deposit_spend | deposit_refund | debt_give | debt_repay
  final String kind;
  final double amount;

  /// cash | card | '' (списание с депозита, долг по чеку)
  final String method;
  final String sessionId;
  final String tableName;
  final String note;
  final String by;
  final DateTime createdAt;

  const WalletOp({
    required this.id,
    required this.clientUid,
    required this.kind,
    required this.amount,
    this.method = '',
    this.sessionId = '',
    this.tableName = '',
    this.note = '',
    this.by = '',
    required this.createdAt,
  });

  factory WalletOp.fromDoc(DocumentSnapshot doc) {
    final d = doc.data() as Map<String, dynamic>? ?? const {};
    final at = d['createdAt'];
    return WalletOp(
      id: doc.id,
      clientUid: '${d['clientUid'] ?? ''}',
      kind: '${d['kind'] ?? ''}',
      amount: (d['amount'] as num?)?.toDouble() ?? 0,
      method: '${d['method'] ?? ''}',
      sessionId: '${d['sessionId'] ?? ''}',
      tableName: '${d['tableName'] ?? ''}',
      note: '${d['note'] ?? ''}',
      by: '${d['by'] ?? ''}',
      createdAt: at is Timestamp ? at.toDate() : DateTime.now(),
    );
  }

  bool get isDeposit => kind.startsWith('deposit');
  bool get isDebt => kind.startsWith('debt');

  /// + к депозиту / к долгу или − от него.
  bool get adds => kind == 'deposit_in' || kind == 'debt_give' || kind == 'debt_manual' || kind == 'deposit_back';

  String get title => walletOpTitle(kind);
}

String walletOpTitle(String kind) => switch (kind) {
      'deposit_in' => 'Внесён депозит',
      'deposit_spend' => 'Оплата с депозита',
      'deposit_refund' => 'Депозит возвращён',
      'debt_give' => 'Счёт в долг',
      'debt_repay' => 'Долг погашен',
      'deposit_back' => 'Возврат чека — на депозит',
      'debt_cancel' => 'Возврат чека — долг снят',
      'debt_manual' => 'Долг записан вручную',
      'debt_writeoff' => 'Долг списан',
      _ => 'Операция',
    };

String _methodLabel(String m) => m == 'cash' ? 'наличными' : m == 'card' ? 'картой' : '';

/// Сколько ещё можно дать в долг гостю: лимит минус текущий долг.
double debtRoom(ClientProfile p) {
  final limit = p.debtLimit ?? WalletSettings.debtLimit;
  final room = limit - p.debtBalance;
  return room > 0 ? (room * 100).roundToDouble() / 100 : 0;
}

/// Почему нельзя провести оплату с депозита/в долг (null — можно).
String? walletPaymentProblem({
  required ClientProfile? guest,
  required double deposit,
  required double debt,
  required bool canGiveDebt,
}) {
  if (deposit <= 0.004 && debt <= 0.004) return null;
  if (guest == null) return 'Чтобы оплатить с депозита или в долг, выберите гостя по номеру телефона';
  if (deposit > 0.004) {
    if (!WalletSettings.depositsOn) return 'Депозиты выключены в настройках';
    if (deposit > guest.depositBalance + 0.004) {
      return 'На депозите гостя только ${_rub(guest.depositBalance)}';
    }
  }
  if (debt > 0.004) {
    if (!WalletSettings.debtsOn) return 'Долги выключены в настройках';
    if (!canGiveDebt) return 'В долг отдаёт только администратор — нужен его PIN';
    final room = debtRoom(guest);
    if (debt > room + 0.004) {
      return room <= 0.004
          ? 'У гостя уже долг ${_rub(guest.debtBalance)} — лимит исчерпан'
          : 'В долг можно ещё не больше ${_rub(room)} (лимит ${_rub(guest.debtLimit ?? WalletSettings.debtLimit)})';
    }
  }
  return null;
}

String _rub(double v) {
  final s = v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2).replaceAll('.', ',');
  final neg = s.startsWith('-');
  final digits = neg ? s.substring(1) : s;
  final parts = digits.split(',');
  final b = StringBuffer();
  for (var i = 0; i < parts[0].length; i++) {
    if (i > 0 && (parts[0].length - i) % 3 == 0) b.write(' ');
    b.write(parts[0][i]);
  }
  return '${neg ? '−' : ''}$b${parts.length > 1 ? ',${parts[1]}' : ''} ₽';
}

String walletRub(double v) => _rub(v);

/// Чек «аванс» за депозит (возврат депозита — тот же чек возвратом).
FiscalReceipt depositReceipt({required String id, required double amount, required String pay, String contact = '', bool refund = false}) {
  final r = FiscalReceipt(
    receiptId: id,
    items: [
      FiscalReceiptItem(
        name: 'Депозит гостя',
        price: amount,
        quantity: 1,
        vat: kassaDefaultVat,
        paymentObject: FiscalPaymentObject.payment,
      ),
    ],
    payments: [FiscalPayment(pay == 'cash' ? 'cash' : 'card', amount)],
    buyerContact: contact,
    advance: true,
  );
  return refund ? FiscalReceipt(
    receiptId: id,
    items: r.items,
    payments: r.payments,
    buyerContact: contact,
    advance: true,
    refund: true,
  ) : r;
}

/// Чек «оплата кредита» — гость погашает долг.
FiscalReceipt debtRepayReceipt({required String id, required double amount, required String pay, String contact = ''}) =>
    FiscalReceipt(
      receiptId: id,
      items: [
        FiscalReceiptItem(
          name: 'Погашение долга',
          price: amount,
          quantity: 1,
          vat: kassaDefaultVat,
          paymentObject: FiscalPaymentObject.payment,
        ),
      ],
      payments: [FiscalPayment(pay == 'cash' ? 'cash' : 'card', amount)],
      buyerContact: contact,
      creditPayment: true,
    );

class WalletService {
  WalletService._();
  static final WalletService instance = WalletService._();

  CollectionReference<Map<String, dynamic>> get _clients => AppScope.loyaltyCol('clients');
  CollectionReference<Map<String, dynamic>> get _ops => AppScope.loyaltyCol('walletOps');

  /// История гостя — новые сверху.
  Stream<List<WalletOp>> opsStream(String uid, {int limit = 50}) => _ops
      .where('clientUid', isEqualTo: uid)
      .limit(200)
      .snapshots()
      .map((s) => (s.docs.map(WalletOp.fromDoc).toList()..sort((a, b) => b.createdAt.compareTo(a.createdAt))).take(limit).toList());

  /// Должники — больший долг выше.
  Stream<List<ClientProfile>> debtorsStream() => _clients
      .where('debtBalance', isGreaterThan: 0)
      .snapshots()
      .map((s) => s.docs.map(ClientProfile.fromDoc).toList()..sort((a, b) => b.debtBalance.compareTo(a.debtBalance)));

  /// Гости с депозитом — больший выше.
  Stream<List<ClientProfile>> depositorsStream() => _clients
      .where('depositBalance', isGreaterThan: 0)
      .snapshots()
      .map((s) => s.docs.map(ClientProfile.fromDoc).toList()..sort((a, b) => b.depositBalance.compareTo(a.depositBalance)));

  Future<String?> _openShiftId() async =>
      ((await AppScope.col('meta').doc('shiftState').get()).data()?['openShiftId'] ?? '').toString();

  /// Чек на кассе до записи денег: касса не приняла — ничего не пишем.
  /// Возвращает текст для кассира про чек.
  Future<String> _fiscal(FiscalReceipt receipt, String what) async {
    if (!kassaService.isAvailable) return 'чек не пробивался — онлайн-касса не подключена';
    final res = await FiscalQueue.send(receipt);
    if (!res.success && !res.queued) {
      throw StateError('Касса не пробила чек «$what»: ${res.errorMessage ?? 'ошибка кассы'}. Ничего не записано.');
    }
    return res.queued ? 'чек «$what» в очереди — уйдёт, когда появится связь с кассой' : 'чек «$what» пробит';
  }

  static double _r2(double v) => (v * 100).roundToDouble() / 100;

  void _cashOp(Transaction tx, String shiftId, CashOpType type, double amount, String comment, String by, String byId) {
    final ref = AppScope.col('cashOps').doc();
    tx.set(
        ref,
        CashOp(
          id: ref.id,
          shiftId: shiftId,
          type: type,
          amount: amount,
          comment: comment,
          employeeName: by,
          employeeId: byId,
          createdAt: DateTime.now(),
        ).toMap());
  }

  Map<String, dynamic> _op(String uid, String kind, double amount,
          {String method = '', String sessionId = '', String tableName = '', String note = '', String by = ''}) =>
      {
        'clientUid': uid,
        'kind': kind,
        'amount': amount,
        if (method.isNotEmpty) 'method': method,
        if (sessionId.isNotEmpty) 'sessionId': sessionId,
        if (tableName.isNotEmpty) 'tableName': tableName,
        if (note.isNotEmpty) 'note': note,
        if (by.isNotEmpty) 'by': by,
        if (AppScope.tenantId != null) 'tenantId': AppScope.tenantId,
        'createdAt': Timestamp.fromDate(DateTime.now()),
      };

  Future<String?> _needShift(String method) async {
    if (method != 'cash') return null;
    final id = await _openShiftId();
    if (id == null || id.isEmpty) throw StateError('Смена не открыта — откройте смену, чтобы принять или выдать наличные');
    return id;
  }

  /// Гость вносит депозит.
  Future<String> depositIn({
    required String clientUid,
    required double amount,
    required String method,
    String contact = '',
    String by = '',
    String byId = '',
  }) async {
    final sum = _r2(amount);
    if (clientUid.isEmpty) throw StateError('Выберите гостя');
    if (sum <= 0) throw StateError('Укажите сумму');
    if (sum > 1000000) throw StateError('Слишком большая сумма');
    final shiftId = await _needShift(method);
    final ms = DateTime.now().millisecondsSinceEpoch;
    final note = await _fiscal(depositReceipt(id: 'wal-$clientUid-in$ms', amount: sum, pay: method, contact: contact), 'аванс');
    await AppDb.instance.runTransaction((tx) async {
      final ref = _clients.doc(clientUid);
      final snap = await tx.get(ref);
      if (!snap.exists) throw StateError('Гость не найден');
      tx.update(ref, {'depositBalance': FieldValue.increment(sum), 'walletAt': Timestamp.now()});
      tx.set(_ops.doc(), _op(clientUid, 'deposit_in', sum, method: method, by: by));
      if (shiftId != null) _cashOp(tx, shiftId, CashOpType.deposit, sum, 'Депозит гостя', by, byId);
    });
    return note;
  }

  /// Возвращаем гостю депозит (весь или часть).
  Future<String> depositRefund({
    required String clientUid,
    required double amount,
    required String method,
    String contact = '',
    String by = '',
    String byId = '',
  }) async {
    final sum = _r2(amount);
    if (sum <= 0) throw StateError('Укажите сумму');
    final snap = await _clients.doc(clientUid).get();
    final balance = ((snap.data()?['depositBalance'] ?? 0) as num).toDouble();
    if (sum > balance + 0.004) throw StateError('На депозите только ${_rub(balance)}');
    final shiftId = await _needShift(method);
    final ms = DateTime.now().millisecondsSinceEpoch;
    final note = await _fiscal(
        depositReceipt(id: 'wal-$clientUid-ret$ms', amount: sum, pay: method, contact: contact, refund: true), 'возврат аванса');
    await AppDb.instance.runTransaction((tx) async {
      final ref = _clients.doc(clientUid);
      final cur = await tx.get(ref);
      final have = ((cur.data()?['depositBalance'] ?? 0) as num).toDouble();
      final take = sum > have ? have : sum;
      tx.update(ref, {'depositBalance': _r2(have - take), 'walletAt': Timestamp.now()});
      tx.set(_ops.doc(), _op(clientUid, 'deposit_refund', take, method: method, by: by));
      if (shiftId != null) _cashOp(tx, shiftId, CashOpType.payout, take, 'Возврат депозита гостю', by, byId);
    });
    return note;
  }

  /// Гость гасит долг (весь или часть) — отдельно или вместе со счётом.
  Future<String> repayDebt({
    required String clientUid,
    required double amount,
    required String method,
    String sessionId = '',
    String contact = '',
    String by = '',
    String byId = '',
  }) async {
    final sum = _r2(amount);
    if (sum <= 0) throw StateError('Укажите сумму');
    final snap = await _clients.doc(clientUid).get();
    final debt = ((snap.data()?['debtBalance'] ?? 0) as num).toDouble();
    if (debt <= 0.004) throw StateError('У гостя нет долга');
    if (sum > debt + 0.004) throw StateError('Долг гостя — ${_rub(debt)}, больше погасить нельзя');
    final shiftId = await _needShift(method);
    final ms = DateTime.now().millisecondsSinceEpoch;
    final id = sessionId.isEmpty ? 'wal-$clientUid-pay$ms' : 'wal-$sessionId-debt';
    final note = await _fiscal(debtRepayReceipt(id: id, amount: sum, pay: method, contact: contact), 'оплата кредита');
    await AppDb.instance.runTransaction((tx) async {
      final ref = _clients.doc(clientUid);
      final cur = await tx.get(ref);
      final have = ((cur.data()?['debtBalance'] ?? 0) as num).toDouble();
      final take = sum > have ? have : sum;
      final left = _r2(have - take);
      tx.update(ref, {
        'debtBalance': left,
        if (left <= 0.004) 'debtSince': FieldValue.delete(),
        'walletAt': Timestamp.now(),
      });
      tx.set(_ops.doc(), _op(clientUid, 'debt_repay', take, method: method, sessionId: sessionId, by: by));
      if (shiftId != null) _cashOp(tx, shiftId, CashOpType.deposit, take, 'Погашение долга гостя', by, byId);
    });
    return note;
  }

  /// После закрытия чека: списать депозит и записать долг. Повтор с тем
  /// же чеком ничего не меняет (номера операций — от чека).
  Future<void> applyCheck({
    required String clientUid,
    required String sessionId,
    String tableName = '',
    double deposit = 0,
    double debt = 0,
    String by = '',
  }) async {
    if (clientUid.isEmpty || (deposit <= 0.004 && debt <= 0.004)) return;
    await AppDb.instance.runTransaction((tx) async {
      final ref = _clients.doc(clientUid);
      final depRef = _ops.doc('${sessionId}_dep');
      final debtRef = _ops.doc('${sessionId}_debt');
      final cur = await tx.get(ref);
      final depDone = deposit > 0.004 && (await tx.get(depRef)).exists;
      final debtDone = debt > 0.004 && (await tx.get(debtRef)).exists;
      final upd = <String, dynamic>{'walletAt': Timestamp.now()};
      if (deposit > 0.004 && !depDone) {
        final have = ((cur.data()?['depositBalance'] ?? 0) as num).toDouble();
        upd['depositBalance'] = _r2(have - deposit);
        tx.set(depRef, _op(clientUid, 'deposit_spend', _r2(deposit), sessionId: sessionId, tableName: tableName, by: by));
      }
      if (debt > 0.004 && !debtDone) {
        final had = ((cur.data()?['debtBalance'] ?? 0) as num).toDouble();
        upd['debtBalance'] = _r2(had + debt);
        if (had <= 0.004) upd['debtSince'] = Timestamp.now();
        tx.set(debtRef, _op(clientUid, 'debt_give', _r2(debt), sessionId: sessionId, tableName: tableName, by: by));
      }
      if (upd.length > 1) tx.update(ref, upd);
    });
  }

  /// Записать долг вручную — например, старый долг «из тетради» до ZalPOS.
  /// Продажи здесь нет, поэтому и кассового чека нет; лимит не проверяется
  /// (администратор уже подтвердил PIN).
  Future<void> addManualDebt({required String clientUid, required double amount, String note = '', String by = ''}) async {
    final sum = _r2(amount);
    if (sum <= 0) throw StateError('Укажите сумму');
    await AppDb.instance.runTransaction((tx) async {
      final ref = _clients.doc(clientUid);
      final cur = await tx.get(ref);
      final had = ((cur.data()?['debtBalance'] ?? 0) as num).toDouble();
      tx.update(ref, {
        'debtBalance': _r2(had + sum),
        if (had <= 0.004) 'debtSince': Timestamp.now(),
        'walletAt': Timestamp.now(),
      });
      tx.set(_ops.doc(), _op(clientUid, 'debt_manual', sum, note: note.trim(), by: by));
    });
  }

  /// Списать долг без оплаты (простили, ошибка). Без чека: денег нет.
  Future<void> writeOffDebt({required String clientUid, required double amount, String note = '', String by = ''}) async {
    final sum = _r2(amount);
    if (sum <= 0) throw StateError('Укажите сумму');
    await AppDb.instance.runTransaction((tx) async {
      final ref = _clients.doc(clientUid);
      final cur = await tx.get(ref);
      final have = ((cur.data()?['debtBalance'] ?? 0) as num).toDouble();
      if (have <= 0.004) throw StateError('У гостя нет долга');
      final take = sum > have ? have : sum;
      final left = _r2(have - take);
      tx.update(ref, {
        'debtBalance': left,
        if (left <= 0.004) 'debtSince': FieldValue.delete(),
        'walletAt': Timestamp.now(),
      });
      tx.set(_ops.doc(), _op(clientUid, 'debt_writeoff', _r2(take), note: note.trim(), by: by));
    });
  }

  /// Свой лимит долга гостя (null — лимит заведения).
  Future<void> setDebtLimit(String clientUid, double? limit) => _clients.doc(clientUid).update({
        'debtLimit': limit == null ? FieldValue.delete() : _r2(limit),
      });

  /// Строка истории для экрана: «Внесён депозит · наличными · Анна».
  static String describe(WalletOp op) {
    final parts = <String>[
      if (_methodLabel(op.method).isNotEmpty) _methodLabel(op.method),
      if (op.tableName.isNotEmpty) op.tableName,
      if (op.by.isNotEmpty) op.by,
    ];
    return parts.join(' · ');
  }
}

/// Депозит стола (минимальная сумма заказа): сколько не хватает до него.
double tableDepositShortfall({required double deposit, required double bill}) {
  if (deposit <= 0) return 0;
  final s = deposit - bill;
  return s > 0.004 ? (s * 100).roundToDouble() / 100 : 0;
}
