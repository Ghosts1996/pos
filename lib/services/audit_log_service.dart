import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../build_info.dart';
import '../data/server_clock.dart';
import 'app_scope.dart';
import 'device_fingerprint.dart';
import '../models/session_model.dart';
import 'people_directory.dart';
import '../utils/money.dart';

/// Журнал действий на кассе.
///
/// Пишем то, что потом спрашивают при разборе смены: удаление позиции из
/// чека, закрытие без оплаты, возврат, ручная скидка, изменение таймера,
/// правка склада. Читает только админ (см. firestore.rules).
///
/// Журнал не заменяет фискальные документы — он про «кто и когда»,
/// а не про налоговую отчётность.
class AuditLogService {
  AuditLogService._();
  static final AuditLogService instance = AuditLogService._();


  /// Номер устройства для видеоконтроля (pos_terminal_id): читается один раз
  /// в фоне, запись журнала его не ждёт.
  static String _device = '';
  static bool _deviceAsked = false;

  /// Время действия (SaaS): по часам сервера, если касса с ним сверялась, —
  /// иначе по часам устройства. Запись без связи уходит позже, но с этим
  /// временем: видеоконтроль ищет запись камеры именно на нём.
  static DateTime nowForLog() => (kSaasMode ? ServerClock.now() : null) ?? DateTime.now();

  /// Универсальная запись. [action] — короткий код, [details] — что именно.
  Future<void> log({
    required String action,
    required String employeeName,
    String sessionId = '',
    String tableName = '',
    double amount = 0,
    Map<String, dynamic> details = const {},
    String employeeId = '',
  }) async {
    try {
      final at = nowForLog();
      if (kSaasMode && !_deviceAsked) {
        _deviceAsked = true;
        unawaited(DeviceFingerprint.get().then((v) => _device = (v ?? '').substring(0, (v ?? '').length.clamp(0, 16)), onError: (Object _) {}));
      }
      // Без await: запись сразу ложится в память устройства, а без связи
      // ответ сервера пришёл бы только после её возвращения — кассир ждал бы.
      unawaited(AppScope.col('auditLog').add({
        'action': action,
        'employeeName': Pd.who(employeeName, id: employeeId),
        'sessionId': sessionId,
        'tableName': tableName,
        'amount': amount,
        'details': {
          ...details,
          if (kSaasMode && _device.isNotEmpty) 'deviceId': _device,
          if (kSaasMode && employeeId.isNotEmpty) 'employeeId': employeeId,
        },
        'createdAt': Timestamp.fromDate(at),
        if (kSaasMode) 'occurredAt': at.millisecondsSinceEpoch,
      }).then((_) {}, onError: (Object _) {}));
    } catch (_) {
      // Журнал не должен ломать основную операцию кассира.
    }
  }

  /// Набранный заказ очищен без чека (SaaS, Vision AI: PHANTOM_SALE).
  /// [openSec] — сколько секунд заказ был набран, [items] — позиций.
  Future<void> cartCleared({
    required String employeeName,
    required String sessionId,
    required double sum,
    required int openSec,
    required int items,
    String tableName = '',
    String tableId = '',
    String how = '',
    String employeeId = '',
  }) =>
      log(
        action: 'cart_cleared',
        employeeName: employeeName,
        employeeId: employeeId,
        sessionId: sessionId,
        tableName: tableName,
        amount: sum,
        details: {'openSec': openSec, 'items': items, 'tableId': tableId, if (how.isNotEmpty) 'how': how},
      );

  /// Сумма убранного из чека, пока в нём ещё что-то есть (SaaS): когда
  /// чек опустеет, это — «заказ очищен без чека» (PHANTOM_SALE).
  static final Map<String, double> _removedSum = {};

  /// Позицию убрали из чека [before] (SaaS). Чек опустел — пишем
  /// cart_cleared: сколько было убрано и сколько секунд чек был открыт.
  /// Только память и одна запись журнала — касса не ждёт.
  void noteRemoval(SessionModel before, OrderItem line, int qty, {required String employeeName, String employeeId = '', String how = 'remove'}) {
    if (!kSaasMode || before.training) return;
    final key = before.id;
    _removedSum[key] = (_removedSum[key] ?? 0) + line.price * qty;
    if (_removedSum.length > 200) _removedSum.remove(_removedSum.keys.first);
    final left = before.orderItems.fold<int>(0, (s, i) => s + i.qty) - qty;
    if (left > 0) return;
    final sum = _removedSum.remove(key) ?? 0;
    final openSec = nowForLog().difference(before.startTime).inSeconds;
    unawaited(cartCleared(
      employeeName: employeeName,
      employeeId: employeeId,
      sessionId: before.id,
      sum: double.parse(sum.toStringAsFixed(2)),
      openSec: openSec < 0 ? 0 : openSec,
      items: before.orderItems.length,
      tableName: before.tableName,
      tableId: before.tableId,
      how: how,
    ));
  }

  /// Денежный ящик открыт (SaaS). [reason]: cash_sale — наличная продажа,
  /// refund — возврат, manual — кнопкой без продажи (подозрительно).
  Future<void> drawerOpened({required String employeeName, required String reason, String sessionId = '', String employeeId = ''}) => log(
        action: 'drawer_opened',
        employeeName: employeeName,
        employeeId: employeeId,
        sessionId: sessionId,
        details: {'reason': reason},
      );

  // ---- Готовые обёртки под конкретные события ----

  Future<void> orderItemRemoved({
    required String employeeName,
    required String sessionId,
    required String itemName,
    required int qty,
    required double sum,
    String tableName = '',
    bool afterPrecheck = false,
    String tableId = '',
    String reason = '',
    String employeeId = '',
    bool draft = false,
  }) =>
      log(
        action: 'order_item_removed',
        employeeName: employeeName,
        employeeId: kSaasMode ? employeeId : '',
        sessionId: sessionId,
        tableName: tableName,
        amount: sum,
        details: {
          'item': itemName,
          'qty': qty,
          if (reason.isNotEmpty) 'reason': reason,
          if (afterPrecheck) 'afterPrecheck': true,
          // Ещё не отправлено в цех — официант поправил набор, это не отмена.
          if (kSaasMode && draft) 'draft': true,
          if (tableId.isNotEmpty) 'tableId': tableId,
        },
      );

  Future<void> closedWithoutPayment({
    required String employeeName,
    required String sessionId,
    required String tableName,
    required double sum,
    String reason = '',
  }) =>
      log(
        action: 'closed_without_payment',
        employeeName: employeeName,
        sessionId: sessionId,
        tableName: tableName,
        amount: sum,
        details: {'reason': reason},
      );

  Future<void> discountApplied({
    required String employeeName,
    required String sessionId,
    required double percent,
    String cardNumber = '',
    double amount = 0,
    String kind = '',
    String tableName = '',
  }) =>
      log(
        action: 'discount_applied',
        employeeName: employeeName,
        sessionId: sessionId,
        tableName: tableName,
        amount: amount,
        details: {'percent': percent, 'card': cardNumber, if (kind.isNotEmpty) 'kind': kind},
      );

  Future<void> refunded({
    required String employeeName,
    required String sessionId,
    required double sum,
    String tableName = '',
    String employeeId = '',
  }) =>
      log(
        action: 'refund',
        employeeName: employeeName,
        employeeId: employeeId,
        sessionId: sessionId,
        tableName: tableName,
        amount: sum,
      );

  /// Таймер стола: [minutes] < 0 — уменьшили, [reset] — поставили время
  /// раньше прежнего вручную.
  Future<void> timerChanged({
    required String employeeName,
    required String sessionId,
    required int minutes,
    bool reset = false,
    String tableName = '',
    String tableId = '',
  }) =>
      log(
        action: 'timer_changed',
        employeeName: employeeName,
        sessionId: sessionId,
        tableName: tableName,
        details: {'minutes': minutes, if (reset) 'reset': true, if (tableId.isNotEmpty) 'tableId': tableId},
      );

  Future<void> inventoryAdjusted({
    required String employeeName,
    required String itemName,
    required double delta,
    String reason = '',
  }) =>
      log(
        action: 'inventory_adjusted',
        employeeName: employeeName,
        amount: delta,
        details: {'item': itemName, 'reason': reason},
      );

  /// Отмены позиций за период: (сколько штук, на какую сумму). null —
  /// журнал недоступен (его читает только администратор).
  Future<(int, double)?> voidsBetween(DateTime from, DateTime to) async {
    try {
      final snap = await AppScope.col('auditLog')
          .where('createdAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
          .where('createdAt', isLessThan: Timestamp.fromDate(to))
          .get();
      var count = 0;
      var sum = 0.0;
      for (final d in snap.docs) {
        if (d.data()['action'] != 'order_item_voided') continue;
        count++;
        sum += (d.data()['amount'] as num?)?.toDouble() ?? 0;
      }
      return (count, sum);
    } catch (_) {
      return null;
    }
  }

  /// Лента журнала за период — для экрана админа и для ИИ-контролёра.
  Stream<QuerySnapshot<Map<String, dynamic>>> stream({int limit = 200}) => AppScope.col('auditLog')
      .orderBy('createdAt', descending: true)
      .limit(limit)
      .snapshots();

  Future<String> snapshotForAi({int days = 7}) async {
    final from = DateTime.now().subtract(Duration(days: days));
    final snap = await AppScope.col('auditLog')
        .where('createdAt', isGreaterThan: Timestamp.fromDate(from))
        .get();
    if (snap.docs.isEmpty) return 'Событий в журнале нет.';

    final byAction = <String, int>{};
    final bySum = <String, double>{};
    for (final d in snap.docs) {
      final data = d.data();
      final key = '${data['action']} / ${data['employeeName']}';
      byAction[key] = (byAction[key] ?? 0) + 1;
      bySum[key] = (bySum[key] ?? 0) + ((data['amount'] ?? 0) as num).toDouble();
    }
    return byAction.entries
        .map((e) => '- ${e.key}: ${e.value} раз, на ${rub(bySum[e.key]!)}')
        .join('\n');
  }
}
