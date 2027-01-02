import 'dart:convert';
import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'app_scope.dart';
import 'chestny_znak_service.dart';
import 'delivery_fiscal_service.dart' show deliverySaleReceipt;
import 'keg_service.dart';
import 'piot_service.dart' show czHoreca;
import 'people_directory.dart';
import 'signals/signal_hub.dart';
import '../utils/courses.dart';
import '../utils/weighed.dart';
import '../utils/time_cafe.dart';
import '../utils/bill_merge.dart';
import '../utils/money.dart';
import '../utils/table_deposit.dart';
import 'wallet_service.dart';
import '../utils/service_charge.dart';
import '../utils/parse.dart';
import '../utils/pin_hash.dart';
import '../utils/shared_stream.dart';
import '../utils/shift_crew.dart';
import 'package:uuid/uuid.dart';
import '../models/delivery_status.dart';
import '../models/table_model.dart';
import '../models/hall_label.dart';
import '../models/hall_wall.dart';
import '../models/session_model.dart';
import '../models/menu_models.dart';
import '../models/payroll_adjustment.dart';
import '../models/discount_card.dart';
import '../models/employee.dart';
import '../models/pay_terms.dart';
import '../models/shift_model.dart';
import '../models/cash_op.dart';
import '../models/staff_shift_model.dart';
import '../models/inventory_models.dart';
import '../utils/constants.dart';
import 'venue_service.dart';
import 'tips_service.dart';
import 'table_key_service.dart';
import '../utils/shift_time.dart';
import '../utils/promo_policy.dart';
import '../utils/part_refund.dart';
import '../utils/fiscal_part.dart';
import '../models/fiscal_receipt.dart';
import '../utils/sale_kind.dart';
import '../utils/hourly.dart';
import '../utils/happy_price.dart';
import '../utils/kitchen_mode.dart';
import 'printer_service.dart' show stationHasPrinter;
import 'audit_log_service.dart';
import 'net_status.dart';
import '../utils/guest_items.dart';
import '../utils/loyalty_refund.dart';
import '../utils/recipe_math.dart';
import '../utils/stock_codes.dart';
import '../utils/revision.dart';
import '../utils/stock_zones.dart';
import '../utils/checkout_checks.dart';
import '../utils/reopen_check.dart';
import '../utils/z_report.dart';
import '../utils/streams.dart';
import '../models/client_models.dart';
import 'guest_link_service.dart';
import '../build_info.dart';
import 'pin_pepper.dart';
import 'gateway_cache_service.dart';
import '../data/app_db.dart';
import '../data/local_engine.dart' show WriteGuard;
import '../data/local_firestore.dart';
import '../data/server_clock.dart';
import '../utils/stock_expiry.dart';
import '../utils/stock_processing.dart';
import '../utils/typed_code.dart';
import 'web/web_pin.dart';

/// На сколько частей можно разделить счёт одного стола (SaaS).
const kMaxSplitChecks = 12;

/// Единая точка доступа к Firestore. Простая, без лишней абстракции.
class FirestoreService {
  final _db = AppDb.instance;
  final _uuid = const Uuid();

  // Подписки, которые экраны берут прямо в build, — общие (см.
  // SharedStreams): одна и та же ссылка на поток, пока он кому-то нужен,
  // поэтому перерисовка экрана не переподписывается на базу.
  static final _tablesS = SharedStreams<List<TableModel>>();
  static final _tableS = SharedStreams<TableModel?>();
  static final _wallsS = SharedStreams<List<HallWall>>();
  static final _labelsS = SharedStreams<List<HallLabel>>();
  static final _sessionS = SharedStreams<SessionModel?>();
  static final _activeSessionsS = SharedStreams<List<SessionModel>>();
  static final _openChecksS = SharedStreams<List<SessionModel>>();
  static final _openShiftS = SharedStreams<ShiftModel?>();
  static final _openStaffShiftS = SharedStreams<StaffShiftModel?>();
  static final _openStaffShiftsS = SharedStreams<List<StaffShiftModel>>();
  static final _inventoryItemsS = SharedStreams<List<InventoryItem>>();
  static final _inventoryItemS = SharedStreams<InventoryItem?>();
  static final _openInventoryCountS = SharedStreams<InventoryCount?>();
  static final _menuCatS = SharedStreams<List<MenuCategory>>();
  static final _menuItemS = SharedStreams<List<MenuItem>>();

  /// Ключ общей подписки — с заведением: у другого заведения другие данные.
  static String _k([String id = '']) => '${AppScope.tenantId ?? '-'}|$id';

  // ---------- СТОЛЫ ----------
  Stream<List<TableModel>> tablesStream() => _tablesS.get(
      _k(),
      () => AppScope.col('tables').snapshots().map(
          (snap) => snap.docs.where((d) => d.id != TableModel.takeawayId).map((d) => TableModel.fromDoc(d)).toList()));

  /// Служебный стол заказов с собой и доставки — создаётся при первом заказе.
  Future<TableModel> ensureTakeawayTable() async {
    final ref = AppScope.col('tables').doc(TableModel.takeawayId);
    DocumentSnapshot<Map<String, dynamic>>? snap;
    try {
      snap = await ref.get(NetStatus.online.value ? null : const GetOptions(source: Source.cache));
    } catch (_) {
      snap = null; // нет ни связи, ни копии в памяти — создадим заново
    }
    if (snap != null && snap.exists) return TableModel.fromDoc(snap);
    final table = TableModel(
      id: TableModel.takeawayId,
      name: 'С собой и доставка',
      x: 0,
      y: 0,
      seats: 0,
      maxOpenSessions: 200,
    );
    // merge и без списка чеков: если стол уже есть на сервере, а в памяти
    // устройства его нет, открытые заказы не затрутся.
    final write = ref.set({
      'name': table.name,
      'x': 0,
      'y': 0,
      'seats': 0,
      'maxOpenSessions': table.maxOpenSessions,
    }, SetOptions(merge: true));
    if (NetStatus.online.value) {
      await write;
    } else {
      unawaited(write.catchError((Object _) {}));
    }
    return table;
  }

  /// Следующий шаг заказа с собой/доставки (см. DeliveryFlow). Со связью —
  /// транзакцией: если тот же шаг уже нажали в Telegram или на другой
  /// кассе, второй раз он не пройдёт. Без связи — по копии на устройстве.
  Future<void> setDeliveryStatus(String sessionId, String to,
      {String courierName = '', String courierPhone = ''}) async {
    final ref = AppScope.col('sessions').doc(sessionId);
    // Курьер и его номер — в справочник в РФ (в Firestore — только пока
    // заведение не переключено, см. People).
    if (courierName.isNotEmpty || courierPhone.isNotEmpty || to == 'done') {
      unawaited(People.instance.put('delivery', sessionId, extra: {
        if (courierName.isNotEmpty) 'courierName': courierName,
        if (courierPhone.isNotEmpty) 'courierPhone': courierPhone,
        if (to == 'done') 'courierPhone': null,
      }));
    }
    Map<String, dynamic> patch() => {
          'deliveryStatus': to,
          'deliveryStatusAt': Timestamp.fromDate(DateTime.now()),
          if (Pd.mirror && courierName.isNotEmpty) 'courierName': courierName,
          if (Pd.mirror && courierPhone.isNotEmpty) 'courierPhone': courierPhone,
          // Без имени: Telegram-бот и кассы видят, что курьер назначен.
          if (courierName.isNotEmpty) 'courierSet': true,
          // Номер курьера нужен гостю, только пока заказ в пути.
          if (to == 'done') 'courierPhone': FieldValue.delete(),
          // Выдан/доставлен — из списка «в работе» уходит (неоплаченный
          // остаётся видным как открытый чек, пока его не закроют).
          if (to == 'done') 'deliveryOpen': false,
          // Чек полного расчёта (если заказ оплачен заранее) касса пробьёт
          // сама — delivery_fiscal_service.dart.
          if (kSaasMode && to == 'done') 'fiscalNeed': true,
        };
    void check(Map<String, dynamic>? data) {
      if (data == null) throw StateError('Заказ не найден');
      final type = (data['orderType'] ?? '').toString();
      if (!DeliveryFlow.canMove(type, data['deliveryStatus'] as String?, to)) {
        throw StateError(
            'Статус уже изменили: сейчас «${DeliveryFlow.label(type, data['deliveryStatus'] as String?)}»');
      }
    }

    if (NetStatus.online.value) {
      try {
        await _db.runTransaction((tx) async {
          check((await tx.get(ref)).data());
          tx.update(ref, patch());
        });
        return;
      } on FirebaseException catch (e) {
        if (e.code != 'unavailable') rethrow;
        NetStatus.reportFailure();
      }
    }
    check((await ref.get(const GetOptions(source: Source.cache))).data());
    await _write(ref.update(patch()));
  }

  /// Заказы с собой и доставка в работе: открытые чеки служебного стола и
  /// уже оплаченные, но ещё не выданные (чек закрыт при оплате онлайн или
  /// на стойке, а заказ ещё готовят или везут). Брошенные дольше суток не
  /// показываем.
  Stream<List<SessionModel>> takeawaySessionsStream() {
    final col = AppScope.col('sessions').where('tableId', isEqualTo: TableModel.takeawayId);
    return combineLatest2(
      col.where('status', isEqualTo: 'active').snapshots(),
      col.where('deliveryOpen', isEqualTo: true).snapshots(),
      (QuerySnapshot<Map<String, dynamic>> active, QuerySnapshot<Map<String, dynamic>> open) {
        final byId = <String, SessionModel>{};
        for (final d in [...active.docs, ...open.docs]) {
          byId[d.id] = SessionModel.fromDoc(d);
        }
        final dayAgo = DateTime.now().subtract(const Duration(hours: 24));
        return byId.values
            .where(
                (s) => s.status == 'active' || (s.status == 'closed' && s.deliveryOpen && s.startTime.isAfter(dayAgo)))
            .toList()
          ..sort((a, b) => a.startTime.compareTo(b.startTime));
      },
    );
  }

  /// Гость оформил заказ в приложении, сотрудник позвонил и подтверждает:
  /// позиции встают в чек (цены — из меню), статус — «Принят».
  /// Возвращает позиции заказа, которые сейчас в стоп-листе.
  Future<List<String>> acceptAppOrder(SessionModel session,
      {required String employeeName, String employeeId = ''}) async {
    final stopped = <String>{};
    final link = GuestLinkService();
    final pending = await AppScope.col('guestOrders')
        .where('sessionId', isEqualTo: session.id)
        .where('status', isEqualTo: 'new')
        .get();
    for (final d in pending.docs) {
      stopped.addAll(await link.acceptGuestOrder(GuestOrder.fromDoc(d), employeeName, employeeId: employeeId));
    }
    final fresh = (await AppScope.col('sessions').doc(session.id).get()).data();
    if (DeliveryFlow.normalize(session.orderType, fresh?['deliveryStatus'] as String?) == 'new') {
      await setDeliveryStatus(session.id, 'accepted');
    }
    return stopped.toList();
  }

  /// Отмена заказа с собой/доставки: чек уходит из работы, новые позиции
  /// гостя отклоняются, гость видит причину. Деньги, уже оплаченные онлайн,
  /// возвращаются в кабинете банка — касса предупреждает об этом.
  Future<void> cancelDeliveryOrder(String sessionId, {required String reason, required String employeeName}) async {
    _requireOnline('Отменить заказ');
    final ref = AppScope.col('sessions').doc(sessionId);
    final tableRef = AppScope.col('tables').doc(TableModel.takeawayId);
    final pending = await AppScope.col('guestOrders')
        .where('sessionId', isEqualTo: sessionId)
        .where('status', isEqualTo: 'new')
        .get();
    final problem = await _db.runTransaction<String?>((tx) async {
      final data = (await tx.get(ref)).data();
      if (data == null) return 'Заказ не найден';
      final type = (data['orderType'] ?? '').toString();
      // Агрегатор уже отменил, а чек остался открытым — его можно убрать.
      final left = kSaasMode && data['deliveryStatus'] == 'cancelled' && (data['status'] ?? 'active') == 'active';
      if (!left && !DeliveryFlow.canCancel(type, data['deliveryStatus'] as String?)) {
        return 'Заказ уже ${DeliveryFlow.label(type, data['deliveryStatus'] as String?).toLowerCase()}';
      }
      final table = (await tx.get(tableRef)).data();
      final now = Timestamp.fromDate(DateTime.now());
      final wasActive = (data['status'] ?? 'active') == 'active';
      tx.update(ref, {
        'deliveryStatus': 'cancelled',
        'deliveryStatusAt': now,
        'deliveryOpen': false,
        'cancelReason': reason,
        'cancelledBy': Pd.who(employeeName),
        'cancelledAt': now,
        'courierPhone': FieldValue.delete(),
        if (wasActive) 'status': 'cancelled',
        if (wasActive) 'closedAt': now,
        // Предоплату пробили чеком — касса сама пробьёт его возврат.
        if (kSaasMode) 'fiscalNeed': true,
      });
      if (wasActive && table != null) {
        final ids = ((table['activeSessionIds'] ?? []) as List).map((e) => e.toString()).toList()..removeWhere((e) => e == sessionId);
        tx.update(tableRef, {'activeSessionIds': ids, 'status': ids.isEmpty ? 'free' : 'occupied'});
      }
      for (final d in pending.docs) {
        tx.update(d.reference, {
          'status': 'rejected',
          'rejectReason': reason,
          'handledAt': now,
          'handledBy': Pd.who(employeeName),
        });
      }
      return null;
    });
    if (problem != null) throw StateError(problem);
    unawaited(People.instance.put('delivery', sessionId, extra: {'courierPhone': null}));
  }

  Future<void> addTable(TableModel table) async {
    await AppScope.col('tables').doc(table.id).set(table.toMap());
    // Секрет стола для QR-наклейки (см. TableKeyService).
    try {
      await TableKeyService.instance.ensureKey(table.id);
    } catch (_) {
      // Выпустится при следующем входе на кассу (ensureKeys).
    }
  }

  /// Кабинка (SaaS): цена часа стола; 0 — обычный стол.
  Future<void> setTableHourlyPrice(String tableId, double price) =>
      AppScope.col('tables').doc(tableId).update({'hourlyPrice': price > 0 ? price : FieldValue.delete()});

  Future<void> updateTable(TableModel table) {
    return AppScope.col('tables').doc(table.id).update(table.toMap());
  }

  /// Настройки стола из редактора зала — только свои поля, чтобы не
  /// затереть чеки, открытые, пока был открыт редактор.
  Future<void> updateTableSettings(
    String tableId, {
    required String name,
    required int seats,
    required String shape,
    int rotation = 0,
    required int maxOpenSessions,
    required String zone,
  }) {
    return AppScope.col('tables').doc(tableId).update({
      'name': name,
      'seats': seats,
      'shape': shape,
      'rotation': rotation,
      'maxOpenSessions': maxOpenSessions,
      'zone': zone,
    });
  }

  /// Переносит столы в зону [zone] одной записью — так переименовывают зону
  /// («Без зоны» → «Основной зал») или сливают две в одну.
  Future<void> setTablesZone(List<String> tableIds, String zone) async {
    for (var i = 0; i < tableIds.length; i += 400) {
      final batch = _db.batch();
      for (final id in tableIds.skip(i).take(400)) {
        batch.update(AppScope.col('tables').doc(id), {'zone': zone});
      }
      await batch.commit();
    }
  }

  // ---------- СТЕНЫ ЗАЛА ----------

  /// Стены всех зон (см. HallWall). Нет доступа (правила ещё не обновлены)
  /// — схема просто без стен, а не ошибка на весь зал.
  Stream<List<HallWall>> hallWallsStream() => _wallsS.get(
      _k(),
      () => AppScope.col('hallWalls')
          .snapshots()
          .map((snap) => snap.docs.map(HallWall.fromDoc).where((w) => w.isValid).take(HallWall.maxCount).toList())
          .transform(StreamTransformer.fromHandlers(handleError: (e, st, sink) => sink.add(const <HallWall>[]))));

  /// Id новой стены — известен сразу, до ответа базы: «Отменить» может
  /// убрать стену, даже пока она сохраняется.
  String newHallWallId() => AppScope.col('hallWalls').doc().id;

  Future<void> saveHallWall(String id, HallWall wall) =>
      AppScope.col('hallWalls').doc(id).set({...wall.toMap(), 'createdAt': FieldValue.serverTimestamp()});

  Future<void> deleteHallWall(String id) => AppScope.col('hallWalls').doc(id).delete();

  /// Подписи на схеме (см. HallLabel). Нет доступа — схема без подписей.
  Stream<List<HallLabel>> hallLabelsStream() => _labelsS.get(
      _k(),
      () => AppScope.col('hallLabels')
          .snapshots()
          .map((snap) => snap.docs.map(HallLabel.fromDoc).where((l) => l.isValid).take(HallLabel.maxCount).toList())
          .transform(StreamTransformer.fromHandlers(handleError: (e, st, sink) => sink.add(const <HallLabel>[]))));

  String newHallLabelId() => AppScope.col('hallLabels').doc().id;

  Future<void> saveHallLabel(HallLabel label) =>
      AppScope.col('hallLabels').doc(label.id).set({...label.toMap(), 'createdAt': FieldValue.serverTimestamp()});

  Future<void> deleteHallLabel(String id) => AppScope.col('hallLabels').doc(id).delete();

  /// Стены и подписи зоны [from] переезжают в зону [to] (переименование
  /// зоны); с [to] == null — удаляются вместе с зоной.
  Future<void> moveHallDrawing(String from, String? to) async {
    for (final name in const ['hallWalls', 'hallLabels']) {
      final snap = await AppScope.col(name).where('zone', isEqualTo: from).get();
      for (var i = 0; i < snap.docs.length; i += 400) {
        final batch = _db.batch();
        for (final d in snap.docs.skip(i).take(400)) {
          to == null ? batch.delete(d.reference) : batch.update(d.reference, {'zone': to});
        }
        await batch.commit();
      }
    }
  }

  Future<void> updateTablePosition(String tableId, double x, double y) {
    return AppScope.col('tables').doc(tableId).update({'x': x, 'y': y});
  }

  /// Поворот стола вместе с новым положением (центр остаётся на месте).
  Future<void> updateTableLayout(String tableId, {required int rotation, required double x, required double y}) {
    return AppScope.col('tables').doc(tableId).update({'rotation': rotation, 'x': x, 'y': y});
  }

  Future<void> deleteTable(String tableId) async {
    await AppScope.col('tables').doc(tableId).delete();
    await TableKeyService.instance.remove(tableId);
  }

  /// Стрим ОДНОГО стола по id. В отличие от [tablesStream] не тянет всю
  /// коллекцию столов — используется на экране конкретного стола, чтобы
  /// открытие/изменение любого другого стола в зале не вызывало лишних
  /// перестроений и сетевого трафика на этом экране.
  Stream<TableModel?> tableStream(String tableId) => _tableS.get(_k(tableId),
      () => AppScope.col('tables').doc(tableId).snapshots().map((doc) => doc.exists ? TableModel.fromDoc(doc) : null));

  String newTableId() => _uuid.v4();

  /// Пересадка гостя с открытым чеком на другой стол. Чек тот же, меняются
  /// tableId и activeSessionIds обоих столов — одной транзакцией, чтобы чек
  /// не «потерялся» между столами.
  ///
  /// [TableFullException] — на целевом столе уже максимум чеков.
  Future<void> moveSessionToTable({
    required String sessionId,
    required String fromTableId,
    required String toTableId,
  }) async {
    if (fromTableId == toTableId) return;
    _requireOnline('Пересадить гостей');

    final sessionRef = AppScope.col('sessions').doc(sessionId);
    final fromRef = AppScope.col('tables').doc(fromTableId);
    final toRef = AppScope.col('tables').doc(toTableId);

    await _db.runTransaction((tx) async {
      // Пока кассир выбирал стол, чек могли закрыть или уже пересадить с
      // другого устройства — тогда переносить нечего.
      final session = (await tx.get(sessionRef)).data();
      if (session == null || session['status'] != 'active' || session['tableId'] != fromTableId) {
        throw StateError('Чек уже закрыт или пересажен');
      }

      final toSnap = await tx.get(toRef);
      final toData = toSnap.data();
      final toIds = ((toData?['activeSessionIds'] ?? []) as List).map((e) => e.toString()).toList();
      final toMax = (toData?['maxOpenSessions'] as num?)?.toInt() ?? 2;
      if (toIds.length >= toMax) {
        throw TableFullException(toMax);
      }

      final fromSnap = await tx.get(fromRef);
      final fromData = fromSnap.data();
      final fromIds = ((fromData?['activeSessionIds'] ?? []) as List).map((e) => e.toString()).toList();
      fromIds.remove(sessionId);

      final toName = (toData?['name'] as String?) ?? '';
      toIds.add(sessionId);

      List<OrderItem>? items;
      if (kSaasMode && (session['orderType'] ?? '').toString().isEmpty) {
        final list = _openCheckItems(session);
        final price = (toData?['hourlyPrice'] as num?)?.toDouble() ?? 0;
        if (HourlyLines.moved(list, toName: toName, toPrice: price)) {
          ServiceCharge.syncItems(list, session);
          items = list;
        }
      }
      tx.update(sessionRef, {
        'tableId': toTableId,
        'tableName': toName,
        if (items != null) 'orderItems': items.map((e) => e.toMap()).toList(),
      });
      tx.update(fromRef, {
        'activeSessionIds': fromIds,
        'status': fromIds.isEmpty ? 'free' : 'occupied',
      });
      tx.update(toRef, {'activeSessionIds': toIds, 'status': 'occupied'});
    });

    // Занятость обоих столов пересчитываем после транзакции: внутри неё
    // нельзя прочитать чужие чеки запросом, а для busyUntil нужен максимум
    // plannedEnd по всем чекам стола.
    await syncTableBusyUntil(fromTableId);
    await syncTableBusyUntil(toTableId);

    // Гость, сидящий на этом чеке через приложение, пересаживается вместе
    // с ним: по activeTableId приложение зовёт персонал, и вызов уходил бы
    // к пустому столу, за которым гостя уже нет.
    try {
      final bound = await AppScope.loyaltyCol('clients').where('activeSessionId', isEqualTo: sessionId).get();
      for (final d in bound.docs) {
        await d.reference.update({'activeTableId': toTableId});
      }
    } catch (_) {
      // Не критично: приложение гостя берёт стол из самого чека, а
      // профиль поправится при следующей привязке.
    }
  }

  /// Пересчитывает [TableModel.busyUntil] — до какого момента стол занят.
  ///
  /// Приложению гостя sessions читать нельзя (чужие счета), а карточку
  /// стола — можно, поэтому занятость для брони и очереди живёт на столе и
  /// её ведёт касса. Ошибки проглатываем: поле вспомогательное.
  /// Действия, которым нужен сервер (переносят позиции между чеками
  /// атомарно): без связи сразу понятная ошибка вместо долгого ожидания.
  static void _requireOnline(String what) {
    // Свой сервер данных: транзакции выполняются и без связи (по памяти
    // устройства), а при конфликте пересчитываются, когда связь вернётся.
    if (!NetStatus.online.value && !AppDb.isLocal) {
      throw StateError('$what можно, когда вернётся интернет. Заказы и оплата работают и без него.');
    }
  }

  /// Запись без связи не ждём: подтверждение сервера придёт, только когда
  /// интернет вернётся, а память устройства и экран обновляются сразу.
  static Future<void> _write(Future<void> w) {
    if (NetStatus.online.value) return w;
    unawaited(w.catchError((Object _) {}));
    return Future.value();
  }

  Future<void> syncTableBusyUntil(String tableId) {
    if (tableId.isEmpty) return Future.value();
    // По одному на стол: счёт открыли и тут же закрыли — более ранняя сводка
    // не должна записаться последней.
    final next = (_busySync[tableId] ?? Future.value()).then((_) => _syncBusyNow(tableId));
    _busySync[tableId] = next;
    return next.whenComplete(() {
      if (identical(_busySync[tableId], next)) _busySync.remove(tableId);
    });
  }

  static final _busySync = <String, Future<void>>{};

  Future<void> _syncBusyNow(String tableId) async {
    try {
      final snap = await AppScope.col('sessions')
          .where('tableId', isEqualTo: tableId)
          .where('status', isEqualTo: 'active')
          .get(NetStatus.online.value ? null : const GetOptions(source: Source.cache));

      DateTime? maxEnd;
      final checks = <Map<String, dynamic>>[];
      for (final doc in snap.docs) {
        final data = doc.data();
        final ts = data['plannedEnd'];
        if (ts is Timestamp) {
          final end = ts.toDate();
          if (maxEnd == null || end.isAfter(maxEnd)) maxEnd = end;
        }
        // Витрина открытых чеков стола для гостевого приложения: по ней
        // гость выбирает СВОЙ чек, когда за столом их несколько. Читать
        // коллекцию sessions ему нельзя, а карточку стола — можно, поэтому
        // краткая сводка живёт здесь. Ни позиций, ни сумм: только чем один
        // чек отличается от другого — подпись кассира и время открытия.
        final started = data['startTime'];
        checks.add({
          'id': doc.id,
          'label': asText(data['guestTag']),
          'openedAt': started is Timestamp ? started : null,
        });
      }
      checks.sort((a, b) {
        final x = a['openedAt'], y = b['openedAt'];
        if (x is! Timestamp || y is! Timestamp) return 0;
        return x.compareTo(y);
      });

      await _write(AppScope.col('tables').doc(tableId).update({
        'busyUntil': maxEnd == null ? null : Timestamp.fromDate(maxEnd),
        'openChecks': checks,
      }));
    } catch (_) {
      // Денормализация — не критичный путь.
    }
  }

  // ---------- СЕССИИ (ЧЕКИ) ----------
  Stream<SessionModel?> sessionStream(String sessionId) => _sessionS.get(
      _k(sessionId),
      () => AppScope.col('sessions')
          .doc(sessionId)
          .snapshots()
          .map((doc) => doc.exists ? SessionModel.fromDoc(doc) : null));

  /// Все сейчас открытые чеки конкретного стола, отсортированные по времени
  /// открытия. Запрос состоит из двух равенств (tableId, status) — Firestore
  /// умеет объединять такие простые условия без ручного составного
  /// индекса, поэтому сортировку делаем на клиенте, а не в самом запросе.
  Stream<List<SessionModel>> activeSessionsStream(String tableId) => _activeSessionsS.get(
      _k(tableId),
      () => AppScope.col('sessions')
              .where('tableId', isEqualTo: tableId)
              .where('status', isEqualTo: 'active')
              .snapshots()
              .map((snap) {
            final list = snap.docs.map((d) => SessionModel.fromDoc(d)).toList();
            list.sort((a, b) => a.startTime.compareTo(b.startTime));
            return list;
          }));

  /// Открыть новый чек за столом (Старт / доп. чек / Перезабивка после
  /// закрытия). Обёрнуто в транзакцию: читает актуальный список открытых
  /// чеков стола и лимит maxOpenSessions — если лимит уже достигнут (в т.ч.
  /// из-за одновременного нажатия "Начать" на двух устройствах), бросает
  /// TableFullException вместо дублирующего/лишнего счёта.
  Future<String> openSession({
    required TableModel table,
    required String employeeName,
    String employeeId = '',
    int durationMinutes = AppConstants.defaultSessionMinutes,
    String guestTag = '',
    int guests = 0,
    String? tableName,
    String orderType = '',
    String customerPhone = '',
    String deliveryAddress = '',
    String customerName = '',
    String? sessionId,
    bool numbered = false,
  }) async {
    final tableRef = AppScope.col('tables').doc(table.id);
    final sessionRef = AppScope.col('sessions').doc(sessionId);
    // Счётчик заказов с собой и доставки — общий с заказами из приложения
    // (saas-gateway/guest-delivery.js), поэтому номера не повторяются.
    final counterRef = AppScope.col('settings').doc('orderCounter');
    final now = DateTime.now();

    // Новый чек и стол: [write] получает свежие данные стола и пишет через
    // [set]/[update] — транзакцией со связью или пакетом в память без неё.
    void build(
        Map<String, dynamic>? data,
        void Function(DocumentReference<Map<String, dynamic>>, Map<String, dynamic>) set,
        void Function(DocumentReference<Map<String, dynamic>>, Map<String, dynamic>) update,
        [int orderNo = 0]) {
      final ids = ((data?['activeSessionIds'] ?? []) as List).map((e) => e.toString()).toList();
      final maxOpen = (data?['maxOpenSessions'] as num?)?.toInt() ?? table.maxOpenSessions;

      if (ids.length >= maxOpen) {
        throw TableFullException(maxOpen);
      }

      final session = SessionModel(
        id: sessionRef.id,
        tableId: table.id,
        tableName: tableName ?? table.name,
        employeeName: employeeName,
        employeeId: employeeId,
        startTime: now,
        plannedEnd: now.add(Duration(minutes: durationMinutes)),
        guestTag: guestTag,
        guests: guests,
        orderType: orderType,
        customerPhone: customerPhone,
        deliveryAddress: deliveryAddress,
        customerName: customerName,
        orderNo: orderNo,
      );
      final sessionMap = session.toMap();
      // Кабинка (SaaS, «Почасовая оплата»): время за столом платное — строка
      // «Время · стол» с ценой часа сразу в счёте, дальше часы растут сами.
      final cabinPrice = (data?['hourlyPrice'] as num?)?.toDouble() ?? table.hourlyPrice;
      if (HourlyLines.cabinApplies(hourlyPrice: cabinPrice, orderType: orderType)) {
        sessionMap['orderItems'] = [HourlyLines.cabinLine(tableName ?? table.name, cabinPrice).toMap()];
      }
      set(sessionRef, sessionMap);

      ids.add(sessionRef.id);
      // busyUntil держим не меньше конца самого позднего чека стола:
      // на столе может быть открыто несколько счетов.
      final prevBusy = data?['busyUntil'];
      final prevEnd = prevBusy is Timestamp ? prevBusy.toDate() : null;
      final newEnd = session.plannedEnd;
      update(tableRef, {
        'activeSessionIds': ids,
        'status': 'occupied',
        'busyUntil': Timestamp.fromDate(prevEnd != null && prevEnd.isAfter(newEnd) ? prevEnd : newEnd),
      });
    }

    var offline = !NetStatus.online.value;
    if (!offline) {
      try {
        await _db.runTransaction((tx) async {
          var tableData = (await tx.get(tableRef)).data();
          // Стол «помнит» уже закрытый чек (закрыли без связи, или два
          // устройства закрыли одновременно) — такой чек не считается
          // открытым: иначе стол навсегда «занят» и новый чек не открыть.
          if (kSaasMode && tableData != null) tableData = await _withoutStaleChecks(tx, tableData);
          var orderNo = 0;
          if (numbered) {
            final last = asNum((await tx.get(counterRef)).data()?['last'])?.toInt() ?? 0;
            orderNo = last + 1;
            tx.set(counterRef, {'last': orderNo}, SetOptions(merge: true));
          }
          build(tableData, tx.set, tx.update, orderNo);
        });
      } on FirebaseException catch (e) {
        if (e.code != 'unavailable') rethrow;
        NetStatus.reportFailure();
        offline = true;
      }
    }
    if (offline) {
      // Без связи: стол из памяти устройства, запись уйдёт на сервер сама.
      final cached = await tableRef.get(const GetOptions(source: Source.cache));
      final batch = _db.batch();
      build(cached.data(), batch.set, batch.update);
      unawaited(batch.commit().catchError((Object _) {}));
      unawaited(syncTableBusyUntil(table.id).catchError((Object _) {}));
      return sessionRef.id;
    }

    // Витрину открытых чеков собираем после транзакции: внутри неё нельзя
    // прочитать запросом остальные чеки стола.
    final synced = syncTableBusyUntil(table.id);
    // Счёт уже открыт — экран не ждёт (SaaS).
    kSaasMode ? unawaited(synced.catchError((Object _) {})) : await synced;
    return sessionRef.id;
  }

  /// Разделить счёт: выбранные позиции уходят в новый отдельный чек за тем
  /// же столом — гости платят каждый за своё.
  ///
  /// [moveQty] — сколько штук каждой строки перенести; ключ строки —
  /// [splitKey] (позиция, название и цена: одна и та же позиция меню могла
  /// попасть в чек по разной цене). Всё в одной транзакции: позиции не
  /// могут ни потеряться, ни задвоиться, а лимит чеков на стол
  /// (maxOpenSessions) проверяется по свежим данным. Время и скидка у
  /// нового чека — как у исходного: компания та же.
  Future<String> splitOffItems({
    required String sessionId,
    required String tableId,
    required Map<String, int> moveQty,
    required String employeeName,
    String employeeId = '',
    String guestTag = '',
  }) async {
    _requireOnline('Разделить счёт');
    final fromRef = AppScope.col('sessions').doc(sessionId);
    final tableRef = AppScope.col('tables').doc(tableId);
    final newRef = AppScope.col('sessions').doc();

    var gone = const <String, int>{}, stay = const <String, int>{};
    await _db.runTransaction((tx) async {
      final fromSnap = await tx.get(fromRef);
      final tableSnap = await tx.get(tableRef);
      if (!fromSnap.exists) throw StateError('Чек не найден');
      final from = SessionModel.fromDoc(fromSnap);
      if (from.status != 'active') throw StateError('Этот чек уже закрыт');

      var tdata = tableSnap.data() ?? const <String, dynamic>{};
      if (kSaasMode) tdata = await _withoutStaleChecks(tx, tdata, keep: sessionId);
      final ids = ((tdata['activeSessionIds'] ?? []) as List).map((e) => e.toString()).toList();
      final maxOpen = (tdata['maxOpenSessions'] as num?)?.toInt() ?? 2;
      // Лимит стола — для чужих компаний. Свой счёт делим и сверх него.
      final limit = kSaasMode && maxOpen < kMaxSplitChecks ? kMaxSplitChecks : maxOpen;
      if (ids.length >= limit) throw TableFullException(limit);

      final left = Map<String, int>.from(moveQty);
      final keep = <OrderItem>[];
      final moved = <OrderItem>[];
      for (final item in from.orderItems) {
        final key = splitKey(item);
        final want = left[key] ?? 0;
        final take = want <= 0 ? 0 : (want >= item.qty ? item.qty : want);
        if (take > 0) {
          final (out, rest) = item.split(take);
          moved.add(out);
          left[key] = want - take;
          if (rest != null) keep.add(rest);
        } else {
          keep.add(item);
        }
      }
      if (moved.isEmpty) throw StateError('Нечего переносить — заказ уже изменился');
      if (from.billReceipt != null) throw StateError(kBillIssued);
      final raw = fromSnap.data()!;
      if (kSaasMode) {
        // Процент и депозит стола у каждого счёта свои — их посчитает касса.
        moved.removeWhere((i) => ServiceCharge.isLine(i) || TableDeposit.isLine(i));
        if (moved.isEmpty) throw StateError('Эта строка считается сама — выберите блюда или напитки');
        // Гость уже заплатил онлайн: в его счёте должно остаться на эту сумму.
        double sum(List<OrderItem> l) => billAfterDiscount(
            total: l.fold(0.0, (a, i) => a + i.total), promoBase: PromoPolicy.promoBase(l), percent: from.discountPercent);
        final paid = from.guestPaidTotal;
        if (paid > 0.004 && sum(from.orderItems) > paid - 0.004 && sum(keep) < paid - 0.004) {
          throw StateError('Гость уже оплатил онлайн ${rub(paid)} — '
              'оставьте в этом счёте позиций не меньше чем на эту сумму');
        }
      }

      final split = SessionModel(
        id: newRef.id,
        tableId: from.tableId,
        tableName: from.tableName,
        employeeName: employeeName,
        employeeId: employeeId,
        guestTag: guestTag,
        startTime: from.startTime,
        plannedEnd: from.plannedEnd,
        discountCardId: from.discountCardId,
        discountPercent: from.discountPercent,
        orderItems: moved,
        training: kSaasMode && from.training,
      );
      final part = split.toMap();
      if (kSaasMode) {
        // Компания та же: учебный счёт остаётся учебным, отказ от процента —
        // отказом, депозит стола — один на всех (см. syncTableDepositLine).
        part['splitFrom'] = (raw['splitFrom'] ?? '').toString().isEmpty ? sessionId : raw['splitFrom'];
        if (from.serviceOff) part['serviceOff'] = true;
        final company = raw['companyGuests'] is num ? raw['companyGuests'] : from.guests;
        if (company is num && company > 0) part['companyGuests'] = company;
        ServiceCharge.syncItems(moved, part);
        ServiceCharge.syncItems(keep, raw);
        part['orderItems'] = moved.map((e) => e.toMap()).toList();
      }
      gone = qtyByItem(moved);
      stay = qtyByItem(keep);
      tx.set(newRef, part);
      tx.update(fromRef, {'orderItems': keep.map((e) => e.toMap()).toList()});
      ids.add(newRef.id);
      tx.update(tableRef, {'activeSessionIds': ids, 'status': 'occupied'});
    });

    await ChestnyZnakService().followItems(sessionId, newRef.id, moved: gone, kept: stay).catchError((Object _) {});
    await syncTableBusyUntil(tableId);
    return newRef.id;
  }

  /// Присоединить к счёту [intoId] другой открытый счёт [fromId] (SaaS): все
  /// его позиции переходят сюда, а сам он закрывается пустым. Одной
  /// транзакцией: ни потерять, ни задвоить позиции нельзя.
  Future<void> mergeSessions({required String intoId, required String fromId, String employeeName = ''}) async {
    _requireOnline('Объединить счета');
    final intoRef = AppScope.col('sessions').doc(intoId), fromRef = AppScope.col('sessions').doc(fromId);
    var fromTable = '', intoTable = '', fromName = '';
    var moved = 0.0;
    var gone = const <String, int>{};
    await _db.runTransaction((tx) async {
      final intoSnap = await tx.get(intoRef), fromSnap = await tx.get(fromRef);
      if (!intoSnap.exists || !fromSnap.exists) throw StateError('Счёт не найден — возможно, его уже закрыли');
      final into = SessionModel.fromDoc(intoSnap), from = SessionModel.fromDoc(fromSnap);
      final problem = BillMerge.problem(into, from);
      if (problem != null) throw StateError(problem);
      fromTable = from.tableId;
      intoTable = into.tableId;
      fromName = from.tableName;
      moved = from.totalWithDiscount;
      gone = qtyByItem(from.orderItems);
      final tableRef = AppScope.col('tables').doc(from.tableId);
      final table = from.tableId.isEmpty ? null : (await tx.get(tableRef)).data();

      final same = into.tableId == from.tableId;
      final items = BillMerge.items(into.orderItems, from.orderItems, sameTable: same);
      final raw = {...intoSnap.data()!};
      // Гостей складываем, только если это не часть того же счёта: там
      // компания уже посчитана целиком.
      String rootOf(DocumentSnapshot<Map<String, dynamic>> d) {
        final r = (d.data()?['splitFrom'] ?? '').toString();
        return r.isEmpty ? d.id : r;
      }

      final guests = rootOf(intoSnap) == rootOf(fromSnap)
          ? (into.guests > from.guests ? into.guests : from.guests)
          : into.guests + from.guests;
      if (guests > 0) raw['guests'] = guests.clamp(0, 99);
      ServiceCharge.syncItems(items, raw);
      tx.update(intoRef, {
        'orderItems': items.map((e) => e.toMap()).toList(),
        if (guests > 0) 'guests': guests.clamp(0, 99),
      });
      tx.update(fromRef, {
        'status': 'cancelled',
        'closedAt': Timestamp.fromDate(DateTime.now()),
        'cancelReason': 'Объединён с другим счётом',
        'mergedInto': intoId,
        'orderItems': const <Object>[],
      });
      if (table != null) {
        final ids = [for (final e in asList(table['activeSessionIds'])) if ('$e' != fromId) '$e'];
        tx.update(tableRef, {'activeSessionIds': ids, 'status': ids.isEmpty ? 'free' : 'occupied'});
      }
    });
    await ChestnyZnakService().followItems(fromId, intoId, moved: gone).catchError((Object _) {});
    // Чаевые, которые гость уже попросил добавить к счёту, едут следом.
    try {
      final tips = await AppScope.col('tips').where('sessionId', isEqualTo: fromId).get();
      for (final d in tips.docs) {
        if (d.data()['status'] == 'pending') await d.reference.update({'sessionId': intoId});
      }
    } catch (_) {}
    // Бонусы, списанные в счёт влитого чека и не оплаченные, — обратно гостю.
    await GuestLinkService().releaseBonuses(fromId).catchError((Object _) => 0.0);
    await _releaseGuests(fromId);
    await syncTableBusyUntil(fromTable);
    if (intoTable != fromTable) await syncTableBusyUntil(intoTable);
    unawaited(AuditLogService.instance.log(
        action: 'checks_merged', employeeName: employeeName, sessionId: intoId, tableName: fromName, amount: moved));
  }

  /// Маркированный товар в счёте без отсканированного кода: «Кола 0,5 × 2».
  /// Такая бутылка уйдёт в кассовый чек без «Честного знака».
  Future<List<String>> unscannedMarked(SessionModel s) async =>
      [for (final n in await marksNeeded(s)) '${n.item.name} × ${n.left}'];

  /// То же — какие позиции и сколько кодов ещё отсканировать. В режиме
  /// общепита код нужен один раз на товар — чтобы касса знала его номер.
  Future<List<({MenuItem item, int left})>> marksNeeded(SessionModel s) async {
    final marked = await _markedItems(s);
    if (marked.isEmpty) return const [];
    final qty = qtyByItem(s.orderItems);
    final kegs = await KegService.instance.onTap();
    final codes = <String, int>{};
    for (final c in await ChestnyZnakService().codesForReceiptDetailed(s.id, qty: qty)) {
      codes[c.menuItemId] = (codes[c.menuItemId] ?? 0) + 1;
    }
    return [
      for (final (m, gtin) in marked)
        if (kegForItem(kegs, m.id) == null && (czHoreca ? gtin.isEmpty && !codes.containsKey(m.id) : qty[m.id]! > (codes[m.id] ?? 0)))
          (item: m, left: qty[m.id]! - (codes[m.id] ?? 0)),
    ];
  }

  /// Код товара (14 цифр) маркированных позиций счёта — для чека.
  Future<Map<String, String>> gtinsOf(SessionModel s) async => {
        for (final (m, gtin) in await _markedItems(s))
          if (gtin.isNotEmpty) m.id: gtin,
      };

  Future<List<(MenuItem, String)>> _markedItems(SessionModel s) async {
    final ids = qtyByItem(s.orderItems).keys.where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return const [];
    final menu = await menuItemsByIds(ids);
    final linked = [for (final m in menu.values) if (m.inventoryItemId.isNotEmpty && !m.byWeight) m];
    if (linked.isEmpty) return const [];
    final stock = await _stockByIds({for (final m in linked) m.inventoryItemId});
    return [
      for (final m in linked)
        if (stock[m.inventoryItemId] case final InventoryItem p? when p.isMarked && p.unit == InventoryUnit.pcs) (m, unitGtin(p)),
    ];
  }

  /// Ключ строки заказа для [splitOffItems].
  static String splitKey(OrderItem i) => '${i.lineId}|${i.name}|${i.price}';

  /// Перезабивка — сброс таймера на новые 1.5ч (или заданную длительность).
  /// [tableId] нужен, чтобы обновить денормализованную занятость стола —
  /// см. [syncTableBusyUntil].
  Future<void> refillSession(String sessionId,
      {int durationMinutes = AppConstants.defaultSessionMinutes, String tableId = ''}) async {
    final now = DateTime.now();
    await _write(AppScope.col('sessions').doc(sessionId).update({
      'plannedEnd': Timestamp.fromDate(now.add(Duration(minutes: durationMinutes))),
      'refillCount': FieldValue.increment(1),
      'refillHistory': FieldValue.arrayUnion([
        {'time': Timestamp.fromDate(now)}
      ]),
    }));
    await syncTableBusyUntil(tableId);
  }

  /// Установить/сменить подпись чека — кто сидит за столом (гость, номер
  /// компании и т.п.). Пустая строка убирает подпись.
  Future<void> setGuestTag(String sessionId, String tag, {String tableId = ''}) async {
    await _write(AppScope.col('sessions').doc(sessionId).update({'guestTag': tag}));
    // Подпись — то, по чему гость узнаёт свой чек в списке за столом,
    // поэтому витрину открытых чеков надо обновить сразу.
    await syncTableBusyUntil(tableId);
  }

  /// Обновить/продлить таймер на N минут (может быть отрицательным)
  Future<void> extendSession(String sessionId, DateTime currentPlannedEnd, int minutes, {String tableId = ''}) async {
    final newEnd = currentPlannedEnd.add(Duration(minutes: minutes));
    await _write(AppScope.col('sessions').doc(sessionId).update({
      'plannedEnd': Timestamp.fromDate(newEnd),
    }));
    await syncTableBusyUntil(tableId);
  }

  /// Установить таймер на конкретное время вручную
  Future<void> setSessionEnd(String sessionId, DateTime newEnd, {String tableId = ''}) async {
    await _write(AppScope.col('sessions').doc(sessionId).update({
      'plannedEnd': Timestamp.fromDate(newEnd),
    }));
    await syncTableBusyUntil(tableId);
  }

  /// Добавить позицию в заказ. Если такая позиция меню (по menuItemId) уже
  /// есть в счёте — увеличивает её количество, а не создаёт вторую строку.
  /// Обёрнуто в транзакцию, чтобы два одновременных нажатия "Добавить" не
  /// перезаписали друг друга.
  ///
  /// [employeeId] — кто добавляет (сотрудник, вошедший по PIN): по нему
  /// кальянщику и бармену идёт процент с их позиций (PayrollSales).
  ///
  /// [mods] — выбранные модификаторы: строка с другими модификаторами —
  /// отдельная строка, цена — с доплатами (MenuItem.priceWith).
  Future<void> addOrderItem(String sessionId, MenuItem menuItem,
      {int qty = 1, String employeeId = '', List<String> mods = const [], double weightKg = 0}) async {
    final chosen = [for (final o in menuItem.optionsNamed(mods)) o.name];
    // Весовой товар (SaaS): вес — в строке, цена строки = за кг × вес.
    final weighed = weightKg > 0;
    if (weighed) chosen.add(weightLabel(weightKg));
    // «Счастливые часы»: цена строки — на момент заказа.
    final happy = HappyPrices.ruleFor(menuItem);
    if (happy != null) chosen.add(HappyPrices.markOf(happy));
    double priced(double p) => happy == null ? p : HappyPrices.cut(p, happy.discountPercent);
    final lineId = OrderItem.lineIdOf(menuItem.id, chosen);
    // Кальян/табак — по флагу позиции, её названию или категории («Кальяны»):
    // на такие позиции не действуют скидки и бонусы (PromoPolicy).
    var noPromo = PromoPolicy.menuTobacco(menuItem);
    var catName = '';
    var catKind = '';
    if (menuItem.categoryId.isNotEmpty) {
      try {
        final cat = await _quickGet(AppScope.col('menuCategories').doc(menuItem.categoryId));
        catName = (cat.data()?['name'] ?? '').toString();
        catKind = SaleKind.normalize(cat.data()?['kind'] as String?);
        if (!noPromo) noPromo = PromoPolicy.looksTobacco(catName);
      } catch (_) {}
    }
    final kind = noPromo
        ? SaleKind.hookah
        : SaleKind.forMenuItem(
            tobacco: menuItem.tobacco, itemName: menuItem.name, categoryKind: catKind, categoryName: catName);
    // Услуга (SaaS): категория «Услуги» или почасовая позиция — без кухни.
    final hourly = kSaasMode && HourlySettings.enabled && menuItem.hourly;
    final service = kSaasMode && (hourly || kind == SaleKind.service);
    // «На кухню — только по кнопке»: новые штуки ждут, пока официант не
    // отправит заказ (услуги на кухню не идут вовсе).
    // Нет принтера у цеха — позиция сразу уходит в работу, без напоминания.
    final draft = kSaasMode && kitchenByButton && !service && stationHasPrinter(kind);
    await _editCheckItems(sessionId, quick: true, (items) {
      final idx = items.indexWhere((i) => i.lineId == lineId);
      if (hourly && idx >= 0) {
        // Почасовая уже идёт: часы прибавляются сами, второй раз не ставим.
        return false;
      }
      if (idx >= 0) {
        final next = items[idx].plus(qty, employeeId: employeeId);
        items[idx] = service ? HourlyLines.served(next) : (draft ? next.withDraft(next.draft + qty) : next);
      } else {
        final line = OrderItem(
          menuItemId: menuItem.id,
          name: menuItem.name,
          price: weighed ? weighedPrice(priced(menuItem.priceWith(chosen)), weightKg) : priced(menuItem.priceWith(chosen)),
          mods: chosen,
          qty: hourly ? 1 : qty,
          noPromo: noPromo,
          kind: kind,
          by: employeeId.isEmpty ? const {} : {employeeId: hourly ? 1 : qty},
          since: hourly ? HourlyLines.now() : DateTime.now(),
          hourly: hourly,
          draft: draft ? qty : 0,
        );
        items.add(service ? HourlyLines.served(line) : line);
      }
      return true;
    });
    if (service || draft) return;
    SignalHub.instance.itemAdded(sessionId,
        station: kind,
        lineId: lineId,
        name: chosen.isEmpty ? menuItem.name : '${menuItem.name} (${chosen.join(', ')})',
        qty: qty);
  }

  /// Готовые строки в открытый счёт (бой посуды): такая же, с той же ценой, —
  /// прибавляется к прежней.
  Future<void> addReadyLines(String sessionId, List<OrderItem> lines) => _editCheckItems(sessionId, (items) {
        for (final l in lines) {
          final k = items.indexWhere((i) => i.lineId == l.lineId && i.price == l.price);
          k < 0 ? items.add(l) : items[k] = HourlyLines.served(items[k].plus(l.qty, employeeId: l.by.keys.firstOrNull ?? ''));
        }
        return true;
      });

  /// Тайм-кафе: строка «Время в тайм-кафе» по времени за столом и числу
  /// гостей. Уже есть — пересчитываем её же (см. TimeCafe.line).
  Future<void> setTimeCafeLine(String sessionId, Duration sat, int guests, {double? perGuest}) async {
    await _editCheckItems(sessionId, (items) {
      items.removeWhere((i) => i.menuItemId == TimeCafe.lineId);
      items.add(TimeCafe.line(sat, guests, perGuest: perGuest));
      return true;
    });
    // За сколько гостей платят время — столько и за столом.
    unawaited(
        AppScope.col('sessions').doc(sessionId).update({'guests': guests < 1 ? 1 : guests}).catchError((Object _) {}));
  }

  /// Сколько гостей за столом. Время тайм-кафе в счёте пересчитывается на
  /// новое число гостей: по тарифу — заново, сумма «вручную» — та же за
  /// гостя.
  Future<void> setGuests(SessionModel s, int guests) async {
    final n = guests.clamp(1, 99);
    final saved = AppScope.col('sessions').doc(s.id).update({'guests': n}).catchError((Object _) {});
    // Процент за обслуживание «от N гостей»: пересчёт — после записи числа гостей.
    if (ServiceCharge.ready && ServiceCharge.minGuests > 0 && NetStatus.online.value) {
      await saved.timeout(const Duration(seconds: 8), onTimeout: () {});
    } else {
      unawaited(saved);
    }
    if (!TimeCafe.hasLine(s)) {
      if (ServiceCharge.ready) await syncServiceLine(s.id);
      return;
    }
    await _editCheckItems(s.id, (items) {
      final i = items.indexWhere((x) => x.menuItemId == TimeCafe.lineId);
      if (i < 0 || items[i].qty == n) return false;
      final old = items[i];
      items[i] = old.name.endsWith(' · вручную')
          ? OrderItem(
              menuItemId: old.menuItemId,
              name: old.name,
              price: old.price,
              qty: n,
              kind: old.kind,
              ready: n,
              sent: n,
              accepted: n,
              served: n,
              since: old.since)
          : TimeCafe.line(TimeCafe.sat(s.startTime), n);
      return true;
    });
  }

  /// Позиции от гостя по текущему меню — см. [priceGuestItems].
  Future<List<OrderItem>> menuPricedItems(List<OrderItem> items,
      {bool skipWeighed = kSaasMode, bool skipUnavailable = kSaasMode, DateTime? happyAt}) async {
    final ids = items.map((i) => i.menuItemId).where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return const [];
    final docs = await Future.wait(ids.map((id) => AppScope.col('menuItems').doc(id).get()));
    final menu = {
      for (final d in docs)
        if (d.exists) d.id: MenuItem.fromDoc(d)
    };
    final catIds = menu.values.map((m) => m.categoryId).where((id) => id.isNotEmpty).toSet();
    final cats = await Future.wait(catIds.map((id) => AppScope.col('menuCategories').doc(id).get()));
    final categoryNames = {for (final c in cats) c.id: (c.data()?['name'] ?? '').toString()};
    final categoryKinds = {for (final c in cats) c.id: SaleKind.normalize(c.data()?['kind'] as String?)};
    return priceGuestItems(items, menu,
        categoryNames: categoryNames,
        categoryKinds: categoryKinds,
        skipWeighed: skipWeighed,
        skipUnavailable: skipUnavailable,
        happyAt: happyAt);
  }

  /// Какие из позиций сейчас в стоп-листе.
  Future<List<String>> stoppedNames(List<OrderItem> items) async {
    final ids = {for (final i in items) if (i.menuItemId.isNotEmpty) i.menuItemId};
    final docs = await Future.wait(ids.map((id) => AppScope.col('menuItems').doc(id).get()));
    return [
      for (final d in docs)
        if (d.exists && d.data()?['available'] == false) '${d.data()?['name'] ?? ''}',
    ];
  }

  /// Изменить количество позиции в заказе на delta (может быть отрицательным).
  /// Если количество опускается до 0 или ниже — позиция удаляется из счёта.
  /// [lineId] — ключ строки (OrderItem.lineId).
  Future<void> changeOrderItemQty(String sessionId, String lineId, int delta, {String employeeId = ''}) async {
    if (delta > 0 && await _addAtNewPrice(sessionId, lineId, delta, employeeId)) return;
    await _changeQty(sessionId, lineId, delta, employeeId);
  }

  /// «+» у строки, когда «Счастливые часы» начались или кончились: ещё одна
  /// штука — по цене на сейчас, отдельной строкой. true — добавили так.
  Future<bool> _addAtNewPrice(String sessionId, String lineId, int qty, String employeeId) async {
    if (!kSaasMode) return false;
    final parts = lineId.split('|');
    final mods = parts.skip(1).toList();
    final marks = mods.where(HappyPrices.isMark).toList();
    if (marks.isEmpty && HappyPrices.active().isEmpty) return false;
    if (parts.first.isEmpty || parts.first.startsWith('zalpos_') || weightKgOf(mods) > 0) return false;
    try {
      final d = await _quickGet(AppScope.col('menuItems').doc(parts.first)).timeout(const Duration(seconds: 5));
      if (!d.exists) return false;
      final item = MenuItem.fromDoc(d);
      final rule = HappyPrices.ruleFor(item);
      if ((rule == null ? '' : HappyPrices.markOf(rule)) == (marks.isEmpty ? '' : marks.first)) return false;
      await addOrderItem(sessionId, item, qty: qty, employeeId: employeeId, mods: HappyPrices.withoutMark(mods));
      return true;
    } on TimeoutException {
      return false;
    }
  }

  Future<void> _changeQty(String sessionId, String lineId, int delta, String employeeId) =>
      _editCheckItems(sessionId, quick: true, (items) {
        final idx = items.indexWhere((i) => i.lineId == lineId);
        if (idx < 0) return false;
        // «+1» к уже заказанному — тоже новый заказ для цеха.
        final waits = kSaasMode &&
            (HourlyLines.isService(items[idx]) || (kitchenByButton && stationHasPrinter(items[idx].effectiveKind)));
        if (delta > 0 && items[idx].menuItemId.isNotEmpty && !waits) {
          SignalHub.instance.itemAdded(sessionId,
              station: items[idx].effectiveKind, lineId: lineId, name: items[idx].displayName, qty: delta);
        }
        final newQty = items[idx].qty + delta;
        if (newQty <= 0) {
          items.removeAt(idx);
        } else {
          final was = items[idx];
          var next = delta > 0
              ? was.plus(delta, employeeId: employeeId)
              : was.minus(-delta, employeeId: employeeId);
          if (kSaasMode && delta > 0) {
            if (HourlyLines.isService(was)) {
              // Услугу не готовят: и вторая сразу «отдана», на кухне не висит.
              next = HourlyLines.served(next);
            } else if (kitchenByButton && stationHasPrinter(was.effectiveKind)) {
              // «На кухню — только по кнопке»: «+1» ждёт её так же, как новое.
              next = next.withDraft(was.draft + delta);
            }
          }
          items[idx] = next;
        }
        return true;
      });

  /// «На кухню» (SaaS, режим «только по кнопке»): ждущие кнопки штуки
  /// уходят в работу — их видит экран «Кухня и бар», на них печатается
  /// бегунок. Возвращает, сколько штук ушло.
  Future<int> releaseDrafts(String sessionId) async {
    final out = <OrderItem>[];
    await _editCheckItems(sessionId, (items) {
      out.clear();
      for (var k = 0; k < items.length; k++) {
        if (items[k].draft <= 0) continue;
        out.add(items[k]);
        items[k] = items[k].released();
      }
      return out.isNotEmpty;
    });
    for (final i in out) {
      if (i.hold) continue;
      SignalHub.instance
          .itemAdded(sessionId, station: i.effectiveKind, lineId: i.lineId, name: i.displayName, qty: i.draft);
    }
    return out.fold<int>(0, (a, i) => a + i.draft);
  }

  /// Экран «Кухня и бар»: отметить строки чека готовыми целиком.
  Future<void> markItemsReady(String sessionId, Set<String> lineIds) async {
    var changed = false;
    await _editCheckItems(sessionId, quick: true, (items) {
      for (var k = 0; k < items.length; k++) {
        if (lineIds.contains(items[k].lineId) && items[k].pending > 0) {
          items[k] = items[k].markReady();
          changed = true;
        }
      }
      return changed;
    });
    // Официанту — «можно выносить»: по Wi‑Fi заведения, на реле и часы.
    if (changed) unawaited(SignalHub.instance.dishReady(sessionId, lineIds).catchError((Object _) {}));
  }

  /// Кухня (бар, кальянщик) приняла новые штуки в работу — у официанта
  /// они становятся «готовится».
  Future<void> markItemsAccepted(String sessionId, Set<String> lineIds) => _editCheckItems(sessionId, quick: true, (items) {
        var changed = false;
        for (var k = 0; k < items.length; k++) {
          if (lineIds.contains(items[k].lineId) && items[k].fresh > 0) {
            items[k] = items[k].markAccepted();
            changed = true;
          }
        }
        return changed;
      });

  /// Готовое отдали гостю: «Подано» у официанта или «Выдано» на раздаче.
  Future<void> markItemsServed(String sessionId, Set<String> lineIds) => _editCheckItems(sessionId, quick: true, (items) {
        var changed = false;
        for (var k = 0; k < items.length; k++) {
          if (lineIds.contains(items[k].lineId) && items[k].toServe > 0) {
            items[k] = items[k].markServed();
            changed = true;
          }
        }
        return changed;
      });

  /// «Подано» прямо в счёте (SaaS): строки уже у гостя, даже если на кухне не
  /// нажимали «Готово». [onlyReady] — отметить только готовое.
  Future<void> markItemsGiven(String sessionId, Set<String> lineIds, {bool onlyReady = false}) =>
      _editCheckItems(sessionId, quick: true, (items) {
        var changed = false;
        for (var k = 0; k < items.length; k++) {
          if (!lineIds.contains(items[k].lineId)) continue;
          final next = onlyReady ? items[k].markServed() : items[k].markGiven();
          if (identical(next, items[k])) continue;
          items[k] = next;
          changed = true;
        }
        return changed;
      });

  /// Отметку «подано» сняли — нажали не ту строку.
  Future<void> unmarkItemGiven(String sessionId, String lineId) =>
      _editLine(sessionId, lineId, (i) => i.unmarkGiven());

  /// Бегунок напечатан: [sentQty] — сколько штук каждой строки (lineId →
  /// количество) было в строке на момент печати. Добавленное за это время
  /// останется неотправленным и уйдёт следующим бегунком.
  Future<void> markItemsSent(String sessionId, Map<String, int> sentQty) async {
    if (sentQty.isEmpty) return;
    await _editCheckItems(sessionId, (items) {
      var changed = false;
      for (var k = 0; k < items.length; k++) {
        final count = sentQty[items[k].lineId];
        if (count == null || count <= items[k].sent) continue;
        items[k] = items[k].markSent(count);
        changed = true;
      }
      return changed;
    });
  }

  /// Все открытые чеки заведения — для экрана «Кухня и бар».
  Stream<List<SessionModel>> openChecksStream() => _openChecksS.get(
      'all',
      () => AppScope.col('sessions')
          .where('status', isEqualTo: 'active')
          .snapshots()
          .map((snap) => snap.docs.map((d) => SessionModel.fromDoc(d)).toList()));

  /// Открытые счета — разово (перед закрытием смены).
  Future<List<SessionModel>> openChecksOnce() async {
    final snap = await AppScope.col('sessions').where('status', isEqualTo: 'active').get();
    return snap.docs.map((d) => SessionModel.fromDoc(d)).toList();
  }

  /// Пожелание к строке заказа («без льда», «покрепче»). Пусто — убрать.
  Future<void> setOrderItemNote(String sessionId, String lineId, String note) =>
      _editLine(sessionId, lineId, (i) => i.withNote(note));

  /// «Подать позже» для строки ([hold] = true) или вернуть её в работу.
  Future<void> setOrderItemHold(String sessionId, String lineId, bool hold) =>
      _editLine(sessionId, lineId, (i) => i.withHold(hold));

  /// «Подать»: все отложенные строки счёта уходят на кухню и бар.
  Future<void> fireHeldItems(String sessionId) => _editCheckItems(sessionId, (items) {
        if (!items.any((i) => i.hold)) return false;
        for (var k = 0; k < items.length; k++) {
          items[k] = items[k].withHold(false);
        }
        return true;
      });

  /// Курс подачи строки (SaaS): 0 — сразу, 2, 3… — ждёт «Подать курс».
  Future<void> setOrderItemCourse(String sessionId, String lineId, int course) =>
      _editLine(sessionId, lineId, (i) => i.withCourse(course));

  /// «Подать курс»: на кухню уходит самый ранний отложенный курс (отложенное
  /// без номера курса — как «второй»). Возвращает номер поданного курса.
  Future<int> fireNextCourse(String sessionId) async {
    var fired = 0;
    await _editCheckItems(sessionId, (items) {
      final next = nextHeldCourse(items);
      if (next == null) return false;
      fired = next;
      for (var k = 0; k < items.length; k++) {
        final i = items[k];
        // «Подать» — команда официанта: курс уходит на кухню весь, и то,
        // что ждало кнопки «На кухню», тоже.
        if (i.hold && courseOf(i) == next) items[k] = i.withHold(false).released();
      }
      return true;
    });
    return fired;
  }

  /// Полностью убрать позицию из заказа независимо от количества.
  Future<void> removeOrderItem(String sessionId, String lineId) => _editCheckItems(sessionId, quick: true, (items) {
        final before = items.length;
        items.removeWhere((i) => i.lineId == lineId);
        return items.length != before;
      });

  /// Справочник (раздел, блюдо) — из памяти устройства, не дожидаясь сервера.
  static Future<DocumentSnapshot<Map<String, dynamic>>> _quickGet(DocumentReference<Map<String, dynamic>> ref) async {
    if (kSaasMode) {
      try {
        return await ref.get(const GetOptions(source: Source.cache));
      } on FirebaseException {
        // Ещё не читали — спросим сервер.
      }
    }
    return ref.get();
  }

  Future<void> _editLine(String sessionId, String lineId, OrderItem Function(OrderItem) change) =>
      _editCheckItems(sessionId, quick: true, (items) {
        final idx = items.indexWhere((i) => i.lineId == lineId);
        if (idx < 0) return false;
        items[idx] = change(items[idx]);
        return true;
      });

  /// Правка строк открытого чека. Есть связь — транзакцией (два планшета
  /// не перезапишут друг друга). Нет связи — по копии чека в памяти
  /// устройства: экран обновляется сразу, а запись уйдёт на сервер сама,
  /// когда интернет вернётся. Сервис не останавливается.
  /// [edit] меняет список и возвращает true, если есть что сохранить.
  /// [quick] — обычное нажатие официанта (SaaS): счёт на экране меняется
  /// сразу, сервер сверяет вслед. Изменила другая касса — [edit] повторится по
  /// данным сервера. Там, где от итога зависит печать, — без него: бегунок
  /// с двух касс не должен выйти дважды.
  Future<void> _editCheckItems(String sessionId, bool Function(List<OrderItem> items) edit, {bool quick = false}) async {
    final ref = AppScope.col('sessions').doc(sessionId);
    var was = const <String, int>{}, now = const <String, int>{};
    // Убрали упаковку с кодом «Честного знака» — код снова свободен.
    void freeCodes() {
      final less = {for (final e in was.entries) if ((now[e.key] ?? 0) < e.value) e.key: now[e.key] ?? 0};
      if (kSaasMode && less.isNotEmpty) unawaited(ChestnyZnakService().release(sessionId, less).catchError((Object _) {}));
    }

    Future<void> write(Transaction tx) async {
      final data = (await tx.get(ref)).data();
      if (data == null) return;
      final items = _openCheckItems(data);
      was = qtyByItem(items);
      // Процент за обслуживание (SaaS) пересчитывается вместе со счётом.
      final changed = edit(items) | HourlyLines.sync(items) | ServiceCharge.syncItems(items, data);
      now = qtyByItem(items);
      if (changed) tx.update(ref, {'orderItems': items.map((e) => e.toMap()).toList()});
    }

    final db = _db;
    if (kSaasMode && quick && db is LocalFirestore) {
      try {
        await db.runTransactionOffline(write);
        freeCodes();
        return;
      } on FirebaseException catch (e) {
        // Счёта нет в памяти устройства — обычным путём, с сервера.
        if (e.code != 'unavailable') rethrow;
      }
    }
    if (NetStatus.online.value) {
      try {
        await _db.runTransaction(write);
        freeCodes();
        return;
      } on FirebaseException catch (e) {
        if (e.code != 'unavailable') rethrow;
        NetStatus.reportFailure();
      }
    }
    final snap = await ref.get(const GetOptions(source: Source.cache));
    final data = snap.data();
    if (data == null) throw StateError('Чека нет в памяти устройства — дождитесь связи');
    final items = _openCheckItems(data);
    was = qtyByItem(items);
    if (!(edit(items) | HourlyLines.sync(items) | ServiceCharge.syncItems(items, data))) return;
    // Без await: без сети подтверждение сервера придёт только после её
    // возвращения, а локальная копия обновляется сразу.
    unawaited(ref.update({'orderItems': items.map((e) => e.toMap()).toList()}).catchError((Object _) {}));
    now = qtyByItem(items);
    freeCodes();
  }

  /// Позиции чека, который ещё можно править. Закрытый чек уже оплачен и
  /// попал в отчёты, а правила Firestore персоналу его правку не запрещают —
  /// с другого устройства кассир мог закрыть его секунду назад.
  static List<OrderItem> _openCheckItems(Map<String, dynamic> data) {
    if ((data['status'] ?? 'active') != 'active') {
      throw StateError('Этот чек уже закрыт');
    }
    return ((data['orderItems'] ?? []) as List)
        .map((e) => OrderItem.fromMap(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  Future<void> applyDiscountCard(String sessionId, DiscountCard? card) async {
    await _write(AppScope.col('sessions').doc(sessionId).update({
      'discountCardId': card?.id,
      'discountPercent': card?.discountPercent ?? 0,
    }));
    // Процент за обслуживание считается со счёта со скидкой.
    if (ServiceCharge.ready) unawaited(syncServiceLine(sessionId).catchError((Object _) {}));
  }

  /// Кабинка: начать счёт времени в уже открытом счёте (стол сделали
  /// кабинкой или включили функцию, когда гости уже сидели).
  Future<void> startCabinTime(String sessionId, TableModel table) => _editCheckItems(sessionId, (items) {
        if (table.hourlyPrice <= 0 || items.any((i) => i.menuItemId == HourlyLines.cabinLineId)) return false;
        items.insert(0, HourlyLines.cabinLine(table.name, table.hourlyPrice));
        return true;
      });

  /// Остановить счёт времени у почасовой строки (гости ушли из кабинки).
  Future<void> stopHourly(String sessionId, String lineId) =>
      _editCheckItems(sessionId, (items) => HourlyLines.stop(items, lineId));

  /// Почасовые услуги (SaaS): раз в минуту касса смотрит открытые счета и,
  /// если у кабинки начался следующий час, добавляет его в счёт. Несколько
  /// касс делают это одной транзакцией — час не задвоится.
  static Timer? _hourlyTimer;
  void startHourlyTicker() {
    if (!kSaasMode || _hourlyTimer != null) return;
    _hourlyTimer = Timer.periodic(const Duration(minutes: 1), (_) => unawaited(_hourlyTick()));
  }

  Future<void> _hourlyTick() async {
    try {
      final now = HourlyLines.now();
      for (final s in await openChecksOnce().timeout(const Duration(seconds: 20))) {
        final due = HourlyLines.nextDue(s.orderItems);
        if (due != null && !due.isAfter(now)) await syncServiceLine(s.id);
      }
    } catch (_) {
      // Нет связи — попробуем через минуту; перед предчеком и оплатой часы
      // всё равно пересчитываются.
    }
  }

  /// Привести строку «Обслуживание N %» в чеке в порядок (SaaS): перед
  /// предчеком и оплатой, после смены скидки или числа гостей.
  Future<void> syncServiceLine(String sessionId) async {
    if (!kSaasMode) return;
    await _editCheckItems(sessionId, (_) => false);
  }

  /// Депозит стола (SaaS): перед оплатой поставить/убрать строку недобора.
  /// Возвращает депозит стола (0 — нет депозита или функция выключена).
  /// Сколько та же компания заказала в других частях разделённого счёта:
  /// депозит стола один на всех, а не на каждую часть.
  Future<double> _spentByCompany(String sessionId, String splitFrom) async {
    final root = splitFrom.isEmpty ? sessionId : splitFrom;
    final parts = (await AppScope.col('sessions').where('splitFrom', isEqualTo: root).get()).docs.toList();
    final docs = <String, Map<String, dynamic>>{for (final d in parts) d.id: d.data()};
    if (root != sessionId && docs.isNotEmpty) {
      final first = await AppScope.col('sessions').doc(root).get();
      if (first.exists) docs[root] = first.data()!;
    }
    var sum = 0.0;
    docs.forEach((id, d) {
      if (id == sessionId || d['refunded'] == true || !const ['active', 'closed'].contains(d['status'])) return;
      final items = [for (final i in asList(d['orderItems'])) OrderItem.fromMap(Map<String, dynamic>.from(i as Map))];
      sum += TableDeposit.orderedOf(items, clampPercent(d['discountPercent']));
      // Недобор, который эта часть уже оплатила.
      for (final i in items) {
        if (TableDeposit.isLine(i)) sum += i.total;
      }
    });
    return toKop(sum);
  }

  Future<double> syncTableDepositLine(String sessionId, String tableId) async {
    if (!kSaasMode || !WalletSettings.tableDepositOn || tableId.isEmpty) return 0;
    double deposit = 0;
    try {
      deposit = ((await AppScope.col('tables').doc(tableId).get()).data()?['deposit'] as num?)?.toDouble() ?? 0;
    } catch (_) {
      return 0;
    }
    // Скидка чека уменьшает зачтённую сумму: депозит — это сколько гость платит.
    var disc = 0.0;
    try {
      final data = (await AppScope.col('sessions').doc(sessionId).get()).data() ?? const {};
      disc = clampPercent(data['discountPercent']);
      if (deposit > 0) {
        final spent = await _spentByCompany(sessionId, (data['splitFrom'] ?? '').toString());
        deposit = deposit > spent ? toKop(deposit - spent) : 0;
      }
    } catch (_) {}
    await _editCheckItems(
        sessionId,
        (items) => TableDeposit.syncList(items,
            deposit: deposit, burn: WalletSettings.tableDepositBurn, discountPercent: disc));
    return deposit;
  }

  /// Гость отказался от процента за обслуживание (или кассир вернул его):
  /// отметка в чеке и сразу пересчёт строки.
  Future<void> setServiceOff(String sessionId, bool off) async {
    final ref = AppScope.col('sessions').doc(sessionId);
    if (NetStatus.online.value) {
      await ref.update({'serviceOff': off});
    } else {
      unawaited(ref.update({'serviceOff': off}).catchError((Object _) {}));
    }
    await syncServiceLine(sessionId);
  }

  /// Экран оплаты гостя: закрывает чек с разбивкой суммы по способам оплаты,
  /// убирает его из списка открытых чеков стола, и автоматически списывает
  /// со склада позиции, привязанные к проданным пунктам меню.
  ///
  /// [expectedTotal] — сумма счёта, которую видел кассир. Пока был открыт
  /// экран оплаты, с другого планшета могли добавить позиции или принять
  /// заказ гостя: тогда чек не закрываем, иначе в нём остались бы
  /// неоплаченные позиции.
  ///
  /// [loyaltyClientUid] — гость из приложения, сидевший на этом чеке: по
  /// нему возврат отменит начисленный кешбэк (см. [refundSession]), а
  /// удаление данных гостя найдёт чеки с его именем в подписи.
  ///
  /// Возвращает false, если чек уже закрыли с другого устройства: тогда
  /// оплата этим вызовом не записана, и ни бонусы, ни фискальный чек по
  /// ней проводить нельзя.
  Future<bool> closeSessionWithPayment(
    String sessionId,
    String tableId, {
    required double cash,
    required double card,
    double terminal = 0,
    String terminalBank = '',
    required double comp,
    double aggregator = 0,
    String aggregatorId = '',
    String aggregatorName = '',
    double aggregatorCommission = 0,
    double deposit = 0,
    double debt = 0,
    double bonusSpent = 0,
    String guestContact = '',
    bool closedWithoutPayment = false,
    bool receiptPrinted = false,
    bool fiscalReceiptPrinted = false,
    List<OrderItem> orderItems = const [],
    String employeeName = '',
    Map<String, String> tipsPaidVia = const {},
    double tipsCash = 0,
    double tipsCard = 0,
    List<String> tipsCancelled = const [],
    double? expectedTotal,
    double? seenDiscountPercent,
    String loyaltyClientUid = '',
    bool training = false,
  }) async {
    // Учебный чек стажёра (только SaaS): закрывается как обычно, но без
    // списания склада; фискальный чек и бонусы не делает экран оплаты.
    final isTraining = kSaasMode && training;
    // 1. Закрываем чек. Транзакция с проверкой статуса делает закрытие
    //    идемпотентным: повторное «Оплатить» после сбоя сети не спишет
    //    склад второй раз.
    final sessionRef = AppScope.col('sessions').doc(sessionId);
    final closeId = AppScope.col('sessions').doc().id;
    // Без связи чек закрывается по копии в памяти устройства, а оплата
    // уходит на сервер сама, когда интернет вернётся (см. _editCheckItems).
    var offline = !NetStatus.online.value;
    // Транзакция читает чек с сервера, а экран показывал его вместе с ещё
    // не отправленными правками этого планшета (слабая сеть): без ожидания
    // только что добавленная позиция выглядела бы как «счёт изменился».
    if (!offline) {
      try {
        await _db.waitForPendingWrites().timeout(const Duration(seconds: 8));
      } on TimeoutException {
        NetStatus.reportFailure();
        offline = true;
      } catch (_) {
        // Платформа без ожидания записей — проверит сама транзакция.
      }
    }
    final closeData = <String, dynamic>{
      'status': 'closed',
      'closedAt': Timestamp.fromDate(DateTime.now()),
      'paymentCash': cash,
      'paymentCard': card,
      'paymentTerminal': terminal,
      // Через какой банк прошёл терминал — для сверки поступлений.
      if (terminal > 0 && terminalBank.isNotEmpty) 'terminalBank': terminalBank,
      'paymentComp': comp,
      // Агрегатор доставки — отдельной строкой: деньги придут от него позже.
      if (aggregator > 0) 'paymentAggregator': aggregator,
      if (aggregator > 0) 'aggregator': aggregatorId,
      if (aggregator > 0) 'aggregatorName': aggregatorName,
      if (aggregator > 0) 'aggregatorCommission': aggregatorCommission,
      // Депозит и долг гостя (SaaS) — свои строки: не живые деньги смены.
      if (deposit > 0) 'paymentDeposit': deposit,
      if (debt > 0) 'paymentDebt': debt,
      // Сколько из «за счёт заведения» — бонусы гостя: они ушли в оплату.
      if (bonusSpent > 0) 'bonusSpent': bonusSpent,
      if (Pd.mirror) 'guestContact': guestContact,
      'closedWithoutPayment': closedWithoutPayment,
      'receiptPrinted': receiptPrinted,
      'fiscalReceiptPrinted': fiscalReceiptPrinted,
      'tipsCash': tipsCash,
      'tipsCard': tipsCard,
      if (loyaltyClientUid.isNotEmpty) 'loyaltyClientUid': loyaltyClientUid,
      if (isTraining) 'training': true,
      // Кто закрыл: ответ сервера потерялся, а чек уже закрыт этим же
      // нажатием, — это не «закрыли на другой кассе».
      if (kSaasMode) 'closeId': closeId,
    };
    // Телефон или email для электронного чека — в справочник в РФ.
    if (guestContact.isNotEmpty) {
      unawaited(People.instance.put('session', sessionId, extra: {'guestContact': guestContact}));
    }
    final tipNow = Timestamp.fromDate(DateTime.now());
    final tipUpdates = <DocumentReference<Map<String, dynamic>>, Map<String, dynamic>>{
      for (final e in tipsPaidVia.entries)
        AppScope.col('tips').doc(e.key): {'status': 'paid', 'paidAt': tipNow, 'paidVia': e.value},
      for (final id in tipsCancelled) AppScope.col('tips').doc(id): {'status': 'cancelled', 'cancelledAt': tipNow},
    };
    // Склад (SaaS) — в той же записи, что и закрытие: чек закрыт — продукты
    // списаны, ровно один раз; касса выключилась посреди оплаты или ответ
    // сервера потерялся — ни потери, ни двойного списания. Состав — тот, что
    // в чеке на самом деле, а не только на экране. Не удалось подготовить
    // (нет связи с меню, продукт удалили) — чек закрывается с отметкой
    // stockDone: false, и склад дочитывает [finishPendingStock].
    _StockWrites? sale;
    String? saleOf;
    var withStock = kSaasMode && !isTraining;
    Future<_StockWrites?> stockFor(List<OrderItem> items) async {
      if (!withStock || items.isEmpty) return null;
      final sign = items.map((i) => '${i.menuItemId}|${i.qty}|${i.mods.join(',')}').join('\n');
      if (saleOf != sign) {
        saleOf = sign;
        sale = null;
        try {
          sale = await _stockWrites(items, employeeName, cacheOnly: !NetStatus.online.value)
              .timeout(const Duration(seconds: 10));
        } catch (e) {
          debugPrint('closeSessionWithPayment: склад по чеку $sessionId позже: $e');
        }
        if ((sale?.writes.length ?? 0) > 400) sale = null;
      }
      return sale;
    }

    Map<String, dynamic> closing(_StockWrites? stock, List<OrderItem> items) =>
        {...closeData, if (kSaasMode) 'stockDone': isTraining || items.isEmpty || stock != null};

    SessionModel? changed;
    _CloseOutcome check(DocumentSnapshot<Map<String, dynamic>> snap) {
      if ((snap.data()?['status'] as String?) == 'closed') return _CloseOutcome.alreadyClosed;
      if (expectedTotal != null && snap.exists) {
        final actual = SessionModel.fromDoc(snap);
        if ((actual.totalWithDiscount - expectedTotal).abs() > 0.009) {
          changed = actual;
          return _CloseOutcome.billChanged;
        }
      }
      return _CloseOutcome.closed;
    }

    // Кассир уже увидел «оплачено»: дальше транзакцию повторяет только очередь
    // записей (связь вернулась, данные успели измениться).
    var accepted = false;
    Future<_CloseOutcome> close(Transaction tx) async {
      final snap = await tx.get(sessionRef);
      if (kSaasMode && snap.data()?['closeId'] == closeId) return _CloseOutcome.closed; // уже записано этим нажатием
      final name = (snap.data()?['tableName'] as String?) ?? '';
      final late = 'Чек${name.isEmpty ? '' : ' «$name»'} уже закрыли на другой кассе, пока здесь не было связи: '
          'оплату с этой кассы сервер не записал. Проверьте, не заплатил ли гость дважды.';
      if (accepted && (snap.data()?['status'] as String?) == 'closed') {
        AppDb.engine?.reject(late);
        return _CloseOutcome.alreadyClosed;
      }
      if (tx is LocalTransaction) tx.guard = WriteGuard(sessionRef.path, 'status', 'closed', late);
      // Сумму сверяем, пока оплату не приняли. В повторе после связи гость уже
      // заплатил — чек закрывается с той оплатой, что взяли.
      if (!accepted) {
        final verdict = check(snap);
        if (verdict != _CloseOutcome.closed) return verdict;
      } else if (kSaasMode && expectedTotal != null && snap.exists) {
        final now = SessionModel.fromDoc(snap).totalWithDiscount;
        if ((now - expectedTotal).abs() > 0.009) {
          AppDb.engine?.reject('Счёт${name.isEmpty ? '' : ' «$name»'} закрыт на ${rub(expectedTotal)}, а пока здесь не было связи, '
              'его изменили на другом устройстве: теперь в нём ${rub(now)}. Разберитесь с гостем.');
        }
      }
      final items = snap.exists && kSaasMode ? SessionModel.fromDoc(snap).orderItems : orderItems;
      final stock = await stockFor(items);
      tx.update(sessionRef, closing(stock, items));
      // Чаевые, взятые вместе со счётом, отмечаются оплаченными в той же
      // транзакции: чек не может закрыться, а чаевые — повиснуть «к счёту»
      // (и наоборот, повторное нажатие не отметит их второй раз).
      tipUpdates.forEach(tx.update);
      stock?.inTx(tx);
      return _CloseOutcome.closed;
    }

    var outcome = _CloseOutcome.closed;
    if (!offline) {
      try {
        try {
          outcome = await _db.runTransaction<_CloseOutcome>(close);
        } on FirebaseException catch (e) {
          // Сервер не принял запись вместе со складом (продукт только что
          // удалили и т. п.) — оплату это не держит: закрываем без него.
          if (e.code == 'unavailable' || sale == null) rethrow;
          debugPrint('closeSessionWithPayment: чек $sessionId закрываем без склада: $e');
          withStock = false;
          sale = null;
          outcome = await _db.runTransaction<_CloseOutcome>(close);
        }
      } on FirebaseException catch (e) {
        if (e.code != 'unavailable') rethrow;
        NetStatus.reportFailure();
        offline = true;
      }
    }
    // Своя база (SaaS) без связи: закрытие — отложенной транзакцией вместе
    // со списанием склада. Если этот чек за время без связи закрыла другая
    // касса, сервер это увидит: повтор по его данным ничего не запишет —
    // ни оплату поверх чужой, ни второе списание склада.
    var deferredDone = false;
    final db = _db;
    final local = db is LocalFirestore ? db : null;
    if (offline && local != null && kSaasMode) {
      try {
        outcome = await local.runTransactionOffline<_CloseOutcome>(close);
        deferredDone = true;
      } on FirebaseException catch (e) {
        // Чека нет в памяти устройства — как раньше, простой записью.
        if (e.code != 'unavailable') rethrow;
      }
    }
    accepted = true;
    if (offline && !deferredDone) {
      outcome = check(await sessionRef.get(const GetOptions(source: Source.cache)));
      if (outcome == _CloseOutcome.closed) {
        // Чека нет в памяти устройства — склад спишет [finishPendingStock].
        final batch = _db.batch()..update(sessionRef, closing(null, orderItems));
        tipUpdates.forEach(batch.update);
        unawaited(batch.commit().catchError((Object _) {}));
      }
    }
    // Бросаем после транзакции: в вебе исключение изнутри неё теряет текст.
    if (outcome == _CloseOutcome.billChanged) {
      final actual = changed;
      throw StateError(actual == null
          ? 'Чек изменился, пока была открыта оплата — откройте оплату заново'
          : describeBillChange(
              seen: orderItems,
              seenTotal: expectedTotal ?? 0,
              actual: actual.orderItems,
              actualTotal: actual.totalWithDiscount,
              seenDiscount: seenDiscountPercent ?? actual.discountPercent,
              actualDiscount: actual.discountPercent,
            ));
    }
    final alreadyClosed = outcome == _CloseOutcome.alreadyClosed;

    // 2. Убираем сессию из стола
    final tableRef = AppScope.col('tables').doc(tableId);
    Map<String, dynamic> freed(Map<String, dynamic>? data) {
      final ids = ((data?['activeSessionIds'] ?? []) as List).map((e) => e.toString()).toList()..removeWhere((e) => e == sessionId);
      return {'activeSessionIds': ids, 'status': ids.isEmpty ? 'free' : 'occupied'};
    }

    if (offline) {
      var tableDone = false;
      if (deferredDone && local != null) {
        // Тоже отложенной транзакцией: если за это время на стол открыли
        // новый чек, после связи список чеков стола пересчитается по серверу,
        // а не затрёт его копией с этого устройства.
        try {
          await local.runTransactionOffline((tx) async {
            final doc = await tx.get(tableRef);
            tx.update(tableRef, freed(doc.data()));
          });
          tableDone = true;
        } catch (_) {}
      }
      if (!tableDone) {
        try {
          final doc =
              await tableRef.get(const GetOptions(source: Source.cache)).catchError((Object _) => tableRef.get());
          unawaited(tableRef.update(freed(doc.data())).catchError((Object _) {}));
        } catch (_) {
          // Стола нет в памяти устройства (вынос, доставка, зал не открывали):
          // чек уже закрыт и оплата записана — ошибка здесь заставила бы
          // кассира провести оплату ещё раз. Стол поправит repairStaleTables.
        }
      }
      // Остальное — после возвращения связи, не задерживая кассира. Склад —
      // в самой транзакции закрытия или в [finishPendingStock].
      unawaited(_afterClose(sessionId, tableId, alreadyClosed || kSaasMode || isTraining, orderItems, employeeName)
          .catchError((Object _) {}));
      return !alreadyClosed;
    }
    // Чек уже закрыт и оплата записана: сбой дальше (стол, склад) — не
    // повод говорить кассиру «оплата не прошла» и проводить её второй раз.
    try {
      Future<void> free(Transaction tx) async {
        final doc = await tx.get(tableRef);
        tx.update(tableRef, freed(doc.data()));
      }

      var quick = false;
      if (kSaasMode && local != null) {
        // Стол на экране свободен сразу, сервер сверяет вслед.
        try {
          await local.runTransactionOffline(free);
          quick = true;
        } on FirebaseException catch (e) {
          if (e.code != 'unavailable') rethrow; // стола нет в памяти устройства
        }
      }
      if (!quick) await _db.runTransaction(free);
    } catch (e) {
      // Стол не освободился (его нет, сбой) — склад и остальное всё равно
      // делаем: раньше продажа тогда не списывалась со склада вовсе.
      debugPrint('closeSessionWithPayment: чек $sessionId закрыт, стол не обновлён: $e');
    }
    if (kSaasMode && !alreadyClosed && !isTraining) {
      final done = sale;
      if (done == null) {
        await _finishSaleStock(sessionId, employeeName: employeeName).catchError((Object _) => false);
      } else if (done.levels.isNotEmpty) {
        // Стоп-лист — удобство: кассира не держит.
        unawaited(syncStopLists(done.levels).catchError((Object _) {}));
      }
    }
    try {
      final after = _afterClose(sessionId, tableId, alreadyClosed || kSaasMode || isTraining, orderItems, employeeName);
      // Витрина стола и отвязка гостя кассира не держат: оплата уже записана.
      kSaasMode ? unawaited(after.catchError((Object _) {})) : await after;
    } catch (e) {
      debugPrint('closeSessionWithPayment: чек $sessionId закрыт, но после закрытия ошибка: $e');
    }
    return !alreadyClosed;
  }

  /// Касса не пробила фискальный чек по закрытому счёту: снимаем отметку,
  /// чтобы такой чек нашли и пробили вручную.
  Future<void> markFiscalFailed(String sessionId, String error) {
    return _write(AppScope.col('sessions').doc(sessionId).update({
      'fiscalReceiptPrinted': false,
      'fiscalError': error,
    }));
  }

  Future<void> _afterClose(
      String sessionId, String tableId, bool alreadyClosed, List<OrderItem> orderItems, String employeeName) async {
    // 3. Пересчитываем занятость стола для гостевого приложения и снимаем
    //    закрепление чека за гостем: счёт закрыт, держать его незачем.
    try {
      await syncTableBusyUntil(tableId);
    } catch (_) {
      // Подсказка гостю о занятости — не повод не списать склад ниже.
    }
    await _releaseGuests(sessionId);

    // 4. Списываем склад по позициям заказа (игнорируем ошибки, чтобы не
    //    блокировать оплату при временных сбоях сети или ненастроенных связях)
    if (!alreadyClosed && orderItems.isNotEmpty) {
      await _deductInventoryForSale(orderItems, employeeName);
    }
  }

  /// Счёта больше нет: снимаем закрепление за гостем.
  Future<void> _releaseGuests(String sessionId) async {
    try {
      await AppScope.col('sessionClaims').doc(sessionId).delete();
    } catch (_) {
      // Не критично: id чека больше не повторится, запись просто устареет.
    }
    // Гость больше не за этим столом. Обычно это делает начисление кешбэка
    // (accrueBonuses), но при «закрыть без оплаты» его нет — и профиль
    // навсегда числил бы гостя за закрытым чеком: он не мог ни сесть за
    // другой стол по-человечески, ни удалить свои данные.
    try {
      final bound = await AppScope.loyaltyCol('clients').where('activeSessionId', isEqualTo: sessionId).get();
      for (final d in bound.docs) {
        await d.reference.update({
          'activeSessionId': '',
          'activeTableId': '',
          if (AppScope.chainId != null) 'activeTenantId': '',
        });
      }
    } catch (_) {
      // Не критично: приложение гостя видит, что чек закрыт.
    }
  }

  /// Чего не хватит на складе, если закрыть чек с [orderItems]: кассир
  /// узнаёт об этом до оплаты, а не по уходу остатка в минус.
  Future<List<StockShortage>> stockShortagesFor(List<OrderItem> orderItems) async {
    final (menu, stock) = await _recipeDataFor(orderItems);
    if (stock.isEmpty) return const [];
    // Продукт привязали без количества, и прихода по нему не было — остаток
    // там ни о чём, кассира из-за него не останавливаем.
    final idle = {
      for (final m in menu.values)
        if (m.bareLink && (stock[m.inventoryItemId]?.quantity ?? 0) <= 0) m.id,
    };
    return stockShortages([for (final o in orderItems) if (!idle.contains(o.menuItemId)) o], menu, stock);
  }

  /// Блюда чека (с блюдами-вариантами комбо) и нужные им позиции склада.
  Future<(Map<String, MenuItem>, Map<String, InventoryItem>)> _recipeDataFor(List<OrderItem> orderItems) async {
    final menu = await menuItemsByIds(orderItems.map((o) => o.menuItemId).where((id) => id.isNotEmpty).toSet());
    final combo = comboDishIds(orderItems, menu).difference(menu.keys.toSet());
    if (combo.isNotEmpty) menu.addAll(await menuItemsByIds(combo));
    final invIds = stockIdsFor(menu.values);
    if (invIds.isEmpty) return (menu, <String, InventoryItem>{});
    final stock = await _stockByIds(invIds);
    // Вложенные техкарты (SaaS): продукты заготовок «под заказ».
    return (menu, kSaasMode ? await withNestedStock(stock, _stockByIds) : stock);
  }

  /// Продукты на [portions] порций блюда (весового — на столько же кг), в
  /// единицах склада: списать уронённую тарелку или обед персонала. Пусто —
  /// рецепта нет. Считается так же, как списание проданного.
  Future<Map<String, double>> dishParts(MenuItem dish, double portions) async {
    final one = [OrderItem(menuItemId: dish.id, name: dish.name, price: dish.price, qty: 1)];
    final (menu, stock) = await _recipeDataFor(one);
    return {for (final d in saleDraws(one, menu, stock).values) d.inventoryItemId: tidy(d.qty * portions)};
  }

  Future<Map<String, InventoryItem>> _stockByIds(Set<String> ids) async {
    final docs = await Future.wait(ids.map((id) => AppScope.col('inventoryItems').doc(id).get()));
    return {
      for (final d in docs)
        if (d.exists) d.id: InventoryItem.fromDoc(d)
    };
  }

  /// Списывает склад по проданным строкам чека: рецепт блюда (с отходом и
  /// числом порций), простая привязка, модификаторы со своим продуктом и
  /// блюда-варианты комбо — см. [saleDraws]. По каждой позиции склада одна
  /// строка журнала на чек («Продажа: Борщ ×2, Бизнес-ланч ×1»).
  /// Ошибки по отдельным позициям не прерывают списание остальных.
  Future<void> _deductInventoryForSale(List<OrderItem> orderItems, String employeeName) =>
      _applyDraws(orderItems, employeeName, sign: -1, type: 'writeoff', reason: 'Продажа');

  /// Документы [ids] коллекции [col]: на своей базе — одним запросом.
  /// missing — о чём устройство без связи не знает (это не «удалён»).
  Future<({Map<String, DocumentSnapshot<Map<String, dynamic>>> docs, Set<String> missing})> _docsByIds(
      String col, Set<String> ids, {bool cacheOnly = false}) async {
    if (ids.isEmpty) return (docs: const <String, DocumentSnapshot<Map<String, dynamic>>>{}, missing: const <String>{});
    final refs = [for (final id in ids) AppScope.col(col).doc(id)];
    final db = _db;
    if (db is LocalFirestore) return db.getAll(refs, cacheOnly: cacheOnly);
    final docs = await Future.wait(refs.map((r) => r.get()));
    return (docs: {for (final d in docs) d.id: d}, missing: const <String>{});
  }

  /// Движения склада по строкам чека — готовыми записями для транзакции или
  /// пачки: остаток — приращением (другая касса могла продать то же самое),
  /// строка журнала и раскладка по цехам. [sign] −1 — списать, +1 — вернуть.
  /// null — меню или склад прочитать не удалось: считать не по чему.
  Future<_StockWrites?> _stockWrites(
    List<OrderItem> orderItems,
    String employeeName, {
    int sign = -1,
    String type = 'writeoff',
    String reason = 'Продажа',
    bool cacheOnly = false,
  }) async {
    var whole = true;
    Future<Map<String, T>> read<T>(
        String col, Set<String> ids, T Function(DocumentSnapshot<Map<String, dynamic>>) make) async {
      final r = await _docsByIds(col, ids, cacheOnly: cacheOnly);
      if (r.missing.isNotEmpty) whole = false;
      return {for (final d in r.docs.values) if (d.exists) d.id: make(d)};
    }

    final menu = await read(
        'menuItems', orderItems.map((o) => o.menuItemId).where((id) => id.isNotEmpty).toSet(), MenuItem.fromDoc);
    final combo = comboDishIds(orderItems, menu).difference(menu.keys.toSet());
    if (combo.isNotEmpty) menu.addAll(await read('menuItems', combo, MenuItem.fromDoc));
    var stock = await read('inventoryItems', stockIdsFor(menu.values), InventoryItem.fromDoc);
    stock = await withNestedStock(stock, (ids) => read('inventoryItems', ids, InventoryItem.fromDoc));
    if (!whole) return null;
    final now = DateTime.now();
    // Мульти-склад: сколько убрать из цехов, куда продукт переместили.
    final zones = sign < 0 && anyZones(stock.values)
        ? zoneDraws(
            orderItems,
            menu,
            stock,
            _kindOfWith(await read('menuCategories',
                menu.values.map((m) => m.categoryId).where((id) => id.isNotEmpty).toSet(), MenuCategory.fromDoc)))
        : const <String, Map<String, double>>{};
    final writes = <_StockWrite>[];
    final levels = <String, (double, InventoryUnit)>{};
    for (final d in saleDraws(orderItems, menu, stock).values) {
      final inv = stock[d.inventoryItemId]!;
      final delta = sign * d.qty;
      final after = tidy(inv.quantity + delta);
      final moveRef = AppScope.col('inventoryMovements').doc();
      writes
        ..add((AppScope.col('inventoryItems').doc(inv.id), {
          'quantity': FieldValue.increment(delta),
          'updatedAt': Timestamp.fromDate(now),
          for (final z in zoneDecrements(zones[inv.id] ?? const {}).entries) z.key: FieldValue.increment(z.value),
        }, false))
        ..add((moveRef, InventoryMovement(
          id: moveRef.id,
          itemId: inv.id,
          itemName: inv.name,
          unit: inv.unit,
          type: type,
          delta: delta,
          resultingQty: after,
          reason: '$reason: ${d.sourceText}',
          employeeName: employeeName,
          createdAt: now,
        ).toMap(), true));
      levels[inv.id] = (after, inv.unit);
    }
    return _StockWrites(writes, levels);
  }

  /// Списать склад по закрытому чеку, у которого он ещё не списан
  /// (stockDone: false). Отметка меняется в той же записи: две кассы и повтор
  /// после сбоя не спишут дважды.
  Future<bool> _finishSaleStock(String sessionId, {String employeeName = '', String reason = 'Продажа'}) async {
    final ref = AppScope.col('sessions').doc(sessionId);
    final snap = await ref.get();
    final data = snap.data();
    if (data == null || data['stockDone'] != false || data['status'] != 'closed' || data['training'] == true) return false;
    final s = SessionModel.fromDoc(snap);
    final stock = await _stockWrites(s.orderItems, employeeName.isEmpty ? s.employeeName : employeeName, reason: reason);
    if (stock == null) return false;
    final done = await _db.runTransaction<bool>((tx) async {
      if ((await tx.get(ref)).data()?['stockDone'] != false) return false;
      tx.update(ref, {'stockDone': true});
      stock.inTx(tx);
      return true;
    });
    if (done && stock.levels.isNotEmpty) await syncStopLists(stock.levels).catchError((Object _) {});
    return done;
  }

  /// Чеки, по которым деньги приняты, а склад списать не успели: касса
  /// выключилась, без связи не было меню, продукт удалили. Делает дежурное
  /// устройство ([BackgroundJobsService]). Возвращает, сколько списано.
  Future<int> finishPendingStock({int limit = 20}) async {
    final snap = await AppScope.col('sessions').where('stockDone', isEqualTo: false).limit(limit).get();
    var n = 0;
    for (final d in snap.docs) {
      final at = asDate(d.data()['closedAt']);
      // Только что закрытый чек касса сейчас списывает сама.
      if (at == null || DateTime.now().difference(at) < const Duration(minutes: 1)) continue;
      try {
        if (await _finishSaleStock(d.id)) n++;
      } catch (e) {
        debugPrint('finishPendingStock: ${d.id}: $e');
      }
    }
    return n;
  }

  /// Движения склада по строкам чека: [sign] −1 — списать, +1 — вернуть.
  /// Возвращает, сколько позиций склада затронуто.
  Future<int> _applyDraws(
    List<OrderItem> orderItems,
    String employeeName, {
    required int sign,
    required String type,
    required String reason,
  }) async {
    if (orderItems.isEmpty) return 0;
    if (kSaasMode) {
      // Одной пачкой приращений: работает и без связи, две кассы не затирают
      // остатки друг друга, запись не теряется посередине.
      try {
        final w = await _stockWrites(orderItems, employeeName, sign: sign, type: type, reason: reason);
        if (w != null) {
          if (w.writes.isEmpty) return 0;
          final batch = _db.batch();
          w.inBatch(batch);
          await settled(batch.commit(), wait: const Duration(seconds: 15));
          unawaited(syncStopLists(w.levels).catchError((Object _) {}));
          return w.levels.length;
        }
      } catch (e) {
        debugPrint('_applyDraws: пачкой не вышло, по одному продукту: $e');
      }
    }
    final Map<String, MenuItem> menu;
    final Map<String, InventoryItem> stock;
    try {
      (menu, stock) = await _recipeDataFor(orderItems);
    } catch (_) {
      return 0; // Нет связи с базой — оплату не блокируем.
    }
    final draws = saleDraws(orderItems, menu, stock).values.toList();
    if (draws.isEmpty) return 0;
    var n = 0;
    for (final draw in draws) {
      final inv = stock[draw.inventoryItemId]!;
      try {
        await adjustInventoryQuantity(
          itemId: inv.id,
          itemName: inv.name,
          unit: inv.unit,
          delta: sign * draw.qty,
          type: type,
          employeeName: employeeName,
          reason: '$reason: ${draw.sourceText}',
        );
        n++;
      } catch (_) {
        // Не блокируем оплату из-за ошибок по одной позиции склада.
      }
    }
    if (kSaasMode && n > 0 && sign < 0 && type == 'writeoff') await _takeFromWorkshops(orderItems, menu, stock);
    return n;
  }

  /// Цех позиции меню (кухня / бар / кальяны) по её разделу.
  String Function(MenuItem) _kindOfWith(Map<String, MenuCategory> cats) => (m) {
        final c = cats[m.categoryId];
        return SaleKind.forMenuItem(
            tobacco: m.tobacco, itemName: m.name, categoryKind: c?.kind ?? '', categoryName: c?.name ?? '');
      };

  /// Мульти-склад (SaaS): после списания продажи убрать проданное из цеха,
  /// куда его переместили в кабинете. Общий остаток уже списан — здесь только
  /// раскладка по местам, приращениями (другие кассы пишут туда же). Сбой не
  /// мешает оплате: в худшем случае остаток числится на основном складе.
  Future<void> _takeFromWorkshops(
      List<OrderItem> orderItems, Map<String, MenuItem> menu, Map<String, InventoryItem> stock) async {
    if (!anyZones(stock.values)) return;
    try {
      final catIds = menu.values.map((m) => m.categoryId).where((id) => id.isNotEmpty).toSet();
      final cats = <String, MenuCategory>{};
      for (final id in catIds) {
        final d = await AppScope.col('menuCategories').doc(id).get();
        if (d.exists) cats[id] = MenuCategory.fromDoc(d);
      }
      final byItem = zoneDraws(orderItems, menu, stock, _kindOfWith(cats));
      if (byItem.isEmpty) return;
      final batch = _db.batch();
      byItem.forEach((invId, kinds) {
        batch.update(AppScope.col('inventoryItems').doc(invId), {
          for (final z in zoneDecrements(kinds).entries) z.key: FieldValue.increment(z.value),
        });
      });
      await batch.commit();
    } catch (_) {
      // Раскладка по цехам — подсказка, а не учёт: оплату не задерживаем.
    }
  }

  /// Вернуть на склад продукты по возвращённому чеку — если товар вернулся
  /// целым (закрытая бутылка, банка). Повторно не возвращает.
  Future<int> restockRefundedSession(String sessionId,
      {String employeeName = '', String reason = 'Возврат чека'}) async {
    final ref = AppScope.col('sessions').doc(sessionId);
    final snap = await ref.get();
    final data = snap.data();
    if (data == null || data['refunded'] != true || data['refundRestocked'] == true || data['refundLoss'] != null) return 0;
    if (kSaasMode && (data['training'] == true || data['stockDone'] == false)) {
      // Со склада по этому чеку ничего не ушло — возвращать нечего.
      await ref.update({'refundRestocked': true, 'stockDone': true});
      return 0;
    }
    final s = SessionModel.fromDoc(snap);
    if (kSaasMode) {
      // Отметка и возврат продуктов — одной записью: повтор второй раз не вернёт.
      final w = await _stockWrites(s.orderItems, employeeName, sign: 1, type: 'refund', reason: reason);
      if (w != null) {
        final done = await _db.runTransaction<bool>((tx) async {
          final now = (await tx.get(ref)).data();
          if (now?['refunded'] != true || now?['refundRestocked'] == true) return false;
          tx.update(ref, {'refundRestocked': true});
          w.inTx(tx);
          return true;
        });
        if (done) unawaited(syncStopLists(w.levels).catchError((Object _) {}));
        return done ? w.levels.length : 0;
      }
    }
    await ref.update({'refundRestocked': true});
    return _applyDraws(s.orderItems, employeeName, sign: 1, type: 'refund', reason: reason);
  }

  /// Возврат чека, а продукты уже потрачены: остаток не меняется, но
  /// себестоимость — потеря, а не продажа (в «Прибыли» и партиях). В
  /// журнале склада — пара строк: возврат продажи и списание в брак.
  Future<bool> writeOffRefundedSession(String sessionId, {String employeeName = ''}) async {
    final ref = AppScope.col('sessions').doc(sessionId);
    final snap = await ref.get();
    final data = snap.data();
    bool open(Map<String, dynamic>? d) =>
        d != null && d['refunded'] == true && d['refundRestocked'] != true && d['refundLoss'] == null &&
        d['training'] != true && d['stockDone'] != false;
    if (!open(data)) return false;
    final items = SessionModel.fromDoc(snap).orderItems;
    final back = await _stockWrites(items, employeeName, sign: 1, type: 'refund', reason: 'Возврат чека');
    final loss = await _stockWrites(items, employeeName, reason: 'Брак, возврат чека');
    if (back == null || loss == null) return false;
    // Остаток не трогаем — только строки журнала.
    final lines = [for (final w in [...back.writes, ...loss.writes]) if (w.$3) w];
    if (lines.isEmpty) return false;
    return _db.runTransaction<bool>((tx) async {
      if (!open((await tx.get(ref)).data())) return false;
      tx.update(ref, {'refundLoss': [for (final l in lines) l.$1.id]});
      _StockWrites(lines, const {}).inTx(tx);
      return true;
    });
  }

  /// Отменили позицию, которую уже приготовили: продукты потрачены —
  /// списываем их по рецепту, иначе ревизия покажет недостачу.
  Future<int> writeOffVoidedItem(OrderItem line, {int qty = 1, String why = '', String employeeName = ''}) {
    final one = OrderItem(
      menuItemId: line.menuItemId,
      name: line.name,
      price: line.price,
      qty: qty,
      mods: line.mods,
      since: line.since,
    );
    return _applyDraws([one], employeeName,
        sign: -1, type: 'writeoff', reason: why.isEmpty ? 'Отмена позиции' : 'Отмена позиции ($why)');
  }

  /// Приготовить заготовку: продукты рецепта списываются, заготовка
  /// приходуется на [output] (в её единицах). Цена закупки заготовки
  /// пересчитывается по продуктам, если у всех есть цена.
  Future<void> producePrepared(InventoryItem given, double output, {String employeeName = ''}) async {
    if (!given.isPrepared || output <= 0) return;
    // Остаток и цена — свежие: карточку могли открыть давно.
    var prepared = given;
    if (kSaasMode) {
      try {
        prepared = (await _stockByIds({given.id}))[given.id] ?? given;
        if (!prepared.isPrepared) prepared = given;
      } catch (_) {}
    }
    final ids = {for (final c in prepared.recipe) c.inventoryItemId}..remove(prepared.id);
    var stock = await _stockByIds(ids);
    if (kSaasMode) stock = await withNestedStock(stock, _stockByIds);
    final label = 'Заготовка: ${prepared.name} ${prepared.unit.formatWithLabel(output)}';
    final draws = productionDraws(prepared, output, stock);
    final cost = preparedCostPrice(prepared, stock);
    if (kSaasMode) {
      // Всё одной пачкой приращений: продукты и заготовка проводятся вместе
      // (не бывает «продукты списались, а заготовка не пришла»), работает без
      // связи, две кассы не затирают остатки друг друга.
      final now = DateTime.now();
      final ts = Timestamp.fromDate(now);
      final batch = _db.batch();
      final levels = <String, (double, InventoryUnit)>{};
      draws.forEach((id, q) {
        final inv = stock[id]!;
        final moveRef = AppScope.col('inventoryMovements').doc();
        batch
          ..update(AppScope.col('inventoryItems').doc(id), {'quantity': FieldValue.increment(-q), 'updatedAt': ts})
          ..set(
              moveRef,
              InventoryMovement(
                id: moveRef.id,
                itemId: id,
                itemName: inv.name,
                unit: inv.unit,
                type: 'writeoff',
                delta: -q,
                resultingQty: inv.quantity - q,
                reason: label,
                employeeName: employeeName,
                createdAt: now,
              ).toMap());
        levels[id] = (inv.quantity - q, inv.unit);
      });
      // Цена заготовки — средняя между остатком и новой партией (как приход).
      final batchCost = cost ?? prepared.costPrice;
      final newCost = batchCost > 0
          ? averagedCost(have: prepared.quantity, oldCost: prepared.costPrice, output: output, batchCost: batchCost)
          : prepared.costPrice;
      final outRef = AppScope.col('inventoryMovements').doc();
      batch
        ..update(AppScope.col('inventoryItems').doc(prepared.id), {
          'quantity': FieldValue.increment(output),
          'updatedAt': ts,
          if (newCost > 0 && (newCost - prepared.costPrice).abs() > 0.005)
            'costPrice': costKop(newCost),
        })
        ..set(
            outRef,
            InventoryMovement(
              id: outRef.id,
              itemId: prepared.id,
              itemName: prepared.name,
              unit: prepared.unit,
              type: 'production',
              delta: output,
              resultingQty: prepared.quantity + output,
              reason: 'Приготовили по техкарте',
              employeeName: employeeName,
              createdAt: now,
            ).toMap()
              ..addAll({if (batchCost > 0) 'unitCost': double.parse(batchCost.toStringAsFixed(4))}));
      levels[prepared.id] = (prepared.quantity + output, prepared.unit);
      if (NetStatus.online.value) {
        await batch.commit();
      } else {
        unawaited(batch.commit().catchError((Object _) {}));
      }
      try {
        await syncStopLists(levels);
      } catch (_) {
        // Стоп-лист — удобство; движения склада уже записаны.
      }
      return;
    }
    for (final e in draws.entries) {
      final inv = stock[e.key]!;
      await adjustInventoryQuantity(
        itemId: inv.id,
        itemName: inv.name,
        unit: inv.unit,
        delta: -e.value,
        type: 'writeoff',
        employeeName: employeeName,
        reason: label,
      );
    }
    await adjustInventoryQuantity(
      itemId: prepared.id,
      itemName: prepared.name,
      unit: prepared.unit,
      delta: output,
      type: 'production',
      employeeName: employeeName,
      reason: 'Приготовили по техкарте',
      unitCost: cost ?? prepared.costPrice,
    );
    if (cost != null && (cost - prepared.costPrice).abs() > 0.005) {
      await AppScope.col('inventoryItems')
          .doc(prepared.id)
          .update({'costPrice': costKop(cost)});
    }
  }

  /// Сохранить только рецепт блюда (из вкладки «Рецепты» склада). Простая
  /// привязка к одному товару заменяется рецептом: пустой рецепт — блюдо
  /// больше не списывает склад. Выход порции (weight) не трогаем: его видит
  /// гость, а без inventoryItemId на списание он не влияет.
  Future<void> updateMenuItemRecipe(String id, List<MenuItemComponent> components, int portions) async {
    await AppScope.col('menuItems').doc(id).update({
      'components': components.map((c) => c.toMap()).toList(),
      'recipePortions': portions < 1 ? 1 : portions,
      'inventoryItemId': '',
    });
    if (kSaasMode) unawaited(_refreshAutoStop(id));
  }

  /// Сохранить рецепт заготовки.
  Future<void> updatePreparedRecipe(String id, List<MenuItemComponent> recipe, double output) =>
      AppScope.col('inventoryItems').doc(id).update({
        'recipe': recipe.map((c) => c.toMap()).toList(),
        'recipeOutput': output,
      });

  /// Возврат закрытого чека: чек остаётся в истории с пометкой и не
  /// учитывается в выручке отчётов.
  ///
  /// Если платили наличными, в той же транзакции записывается расход
  /// «Возврат наличными» в текущую смену. Если за чек гостю начисляли
  /// кешбэк, возврат его отменяет (см. [applyLoyaltyRefund]) — иначе
  /// бонусы за возвращённый чек оставались бы у гостя.
  /// true — возврат оформлен этим вызовом (а не был оформлен раньше).
  Future<bool> refundSession(String sessionId, {String employeeName = '', String employeeId = ''}) async {
    final ref = AppScope.col('sessions').doc(sessionId);
    final stateRef = AppScope.col('meta').doc('shiftState');
    // Гостя ищем до транзакции: внутри неё запросы по коллекциям нельзя.
    final uid = await _loyaltyClientOf(sessionId);
    final clientRef = uid.isEmpty ? null : AppScope.loyaltyCol('clients').doc(uid);
    final visitRef = clientRef?.collection('visits').doc(sessionId);

    return _db.runTransaction<bool>((tx) async {
      final doc = await tx.get(ref);
      final state = await tx.get(stateRef);
      final client = clientRef == null ? null : (await tx.get(clientRef)).data();
      final visit = visitRef == null ? null : (await tx.get(visitRef)).data();
      final data = doc.data();
      // Вернуть можно только оплаченный чек и только один раз.
      if (data == null || data['refunded'] == true || data['status'] != 'closed') return false;
      final update = _refundWrites(tx,
          sessionId: sessionId, data: data, shift: state.data(), uid: uid, clientRef: clientRef, client: client,
          visitRef: visitRef, visit: visit, employeeName: employeeName, employeeId: employeeId);
      tx.update(ref, update);
      return true;
    });
  }

  /// Всё, что возврат меняет в той же записи: выплата из кассы, бонусы,
  /// визит, депозит и долг гостя. → поля чека. [part] — чек из части блюд: его
  /// документа ещё нет, визит гостя остаётся.
  Map<String, dynamic> _refundWrites(
    Transaction tx, {
    required String sessionId,
    required Map<String, dynamic> data,
    required Map<String, dynamic>? shift,
    required String uid,
    required DocumentReference<Map<String, dynamic>>? clientRef,
    required Map<String, dynamic>? client,
    required DocumentReference<Map<String, dynamic>>? visitRef,
    required Map<String, dynamic>? visit,
    required String employeeName,
    required String employeeId,
    bool part = false,
  }) {
    final now = Timestamp.fromDate(DateTime.now());
    final cash = ((data['paymentCash'] ?? 0) as num).toDouble();
    final update = <String, dynamic>{
      'refunded': true,
      'refundedAt': now,
      'refundCashOut': cash > 0,
    };
    if (cash > 0) {
      final opRef = AppScope.col('cashOps').doc();
      tx.set(
          opRef,
          CashOp(
            id: opRef.id,
            shiftId: (shift?['openShiftId'] ?? '').toString(),
            type: CashOpType.refund,
            amount: cash,
            comment: '${part ? 'Возврат блюд' : 'Возврат чека'} · ${(data['tableName'] ?? '').toString()}',
            employeeName: employeeName,
            employeeId: employeeId,
            createdAt: DateTime.now(),
            sessionId: sessionId,
          ).toMap());
      update['refundCashOpId'] = opRef.id;
    }

    // Визит гостя по этому чеку — в нём ровно то, что было начислено.
    if (client != null && visit != null && visit['refunded'] != true) {
      final r = applyLoyaltyRefund(
        balance: _num(client['bonusBalance']),
        totalSpent: _num(client['totalSpent']),
        visits: _num(client['visits']).toInt(),
        earned: _num(visit['bonusEarned']),
        bonusSpent: _num(visit['bonusSpent']),
        visitTotal: _num(visit['total']),
        keepVisit: part,
      );
      tx.update(clientRef!, {'bonusBalance': r.balance, 'totalSpent': r.totalSpent, 'visits': r.visits});
      part ? tx.set(visitRef!, {...visit, 'refunded': true}) : tx.update(visitRef!, {'refunded': true});
      _bonusOp(tx, uid, sessionId, 'refund_reversal', 'refund', r.refund.taken, now);
      _bonusOp(tx, uid, sessionId, 'redeem_cancelled', 'refund', r.refund.returned, now);
      update['refundLoyalty'] = r.refund.toMap(uid);
    } else if (client != null && visit == null && _num(data['bonusSpent']) > 0) {
      // Касса выключилась между закрытием чека и записью визита: кешбэка
      // не было, но бонусы гость потратил — их возвращаем.
      final back = LoyaltyRefund(taken: 0, returned: _num(data['bonusSpent']), spent: 0, visits: 0);
      tx.update(clientRef!, {'bonusBalance': tidy(_num(client['bonusBalance']) + back.returned)});
      _bonusOp(tx, uid, sessionId, 'redeem_cancelled', 'refund', back.returned, now);
      update['refundLoyalty'] = back.toMap(uid);
    }
    // Депозит и долг гостя (SaaS): возврат чека возвращает списанное с
    // депозита и снимает долг по этому чеку.
    final dep = _num(data['paymentDeposit']);
    final debt = _num(data['paymentDebt']);
    if (kSaasMode && client != null && (dep > 0.004 || debt > 0.004) && data['walletReversed'] != true) {
      final haveDebt = _num(client['debtBalance']);
      final cut = debt > haveDebt ? haveDebt : debt;
      final left = ((haveDebt - cut) * 100).roundToDouble() / 100;
      tx.update(clientRef!, {
        if (dep > 0.004) 'depositBalance': FieldValue.increment(dep),
        if (debt > 0.004) 'debtBalance': left,
        if (debt > 0.004 && left <= 0.004) 'debtSince': FieldValue.delete(),
        'walletAt': now,
      });
      final ops = AppScope.loyaltyCol('walletOps');
      Map<String, dynamic> op(String kind, double amount) => {
            'clientUid': uid,
            'kind': kind,
            'amount': amount,
            'sessionId': sessionId,
            'tableName': (data['tableName'] ?? '').toString(),
            'note': part ? 'возврат блюд' : 'возврат чека',
            if (employeeName.isNotEmpty) 'by': employeeName,
            if (AppScope.tenantId != null) 'tenantId': AppScope.tenantId,
            'createdAt': now,
          };
      if (dep > 0.004) tx.set(ops.doc('${sessionId}_dep_back'), op('deposit_back', dep));
      if (cut > 0.004) tx.set(ops.doc('${sessionId}_debt_back'), op('debt_cancel', cut));
      update['walletReversed'] = true;
    }
    return update;
  }

  /// Вернуть отдельные блюда закрытого чека (SaaS, см. [PartRefund]):
  /// [take] — номер строки → сколько штук. Чек делится на два одной записью: в
  /// прежнем остаётся то, что гость не возвращал, возвращённое — в новом, уже
  /// возвращённом. → новый чек. Весь чек возвращает [refundSession].
  Future<SessionModel> refundPart(SessionModel s, Map<int, int> take,
      {bool cashFirst = false, String employeeName = '', String employeeId = ''}) async {
    if (!NetStatus.online.value) {
      throw StateError('Нет связи с интернетом. Вернуть часть блюд можно, когда связь появится');
    }
    final ref = AppScope.col('sessions').doc(s.id);
    final stateRef = AppScope.col('meta').doc('shiftState');
    // Склад по этому чеку ещё не списан — сначала он: потом чек уже разделён.
    await _finishSaleStock(s.id);
    final uid = await _loyaltyClientOf(s.id);
    final first = (await ref.get(const GetOptions(source: Source.server))).data();
    final sale = [for (final r in await fiscalReceiptsOf(s.id)) FiscalReceipt.fromJson(r)];
    final plan = PartRefund.plan(s, take, cashFirst: cashFirst, bonusSpent: _num(first?['bonusSpent']));
    if (plan == null) throw StateError('Выбран весь чек — оформите возврат чека целиком');

    // Какие упаковки «Честного ЗНАКа» вернули: первые по порядку — они и уйдут.
    final moved = <String, int>{}, kept = <String, int>{};
    for (final i in plan.back) {
      moved[i.menuItemId] = (moved[i.menuItemId] ?? 0) + i.qty;
    }
    for (final i in plan.keep) {
      if (moved.containsKey(i.menuItemId)) kept[i.menuItemId] = (kept[i.menuItemId] ?? 0) + i.qty;
    }
    final marks = await ChestnyZnakService().codesForReceiptDetailed(s.id,
        qty: {for (final e in moved.entries) e.key: e.value + (kept[e.key] ?? 0)});
    final codes = <String>{};
    for (final e in moved.entries) {
      codes.addAll(marks.where((m) => m.menuItemId == e.key).take(e.value).map((m) => m.code.forKkt));
    }

    final id = AppScope.col('sessions').doc().id;
    final part = s.fiscalReceiptPrinted
        ? FiscalPart.of(sale, s.orderItems, plan, backId: id, all: PartMoney.of(s), codes: codes)
        : null;
    Map<String, dynamic> receipts(List<FiscalReceipt> l) => {
          if (l.isNotEmpty) 'fiscalReceipt': l.first.toJson()..remove('buyerContact'),
          if (l.length > 1) 'fiscalReceiptMore': [for (final r in l.skip(1)) r.toJson()..remove('buyerContact')],
        };
    final clientRef = uid.isEmpty ? null : AppScope.loyaltyCol('clients').doc(uid);
    final visitRef = clientRef?.collection('visits').doc(s.id);
    final backVisitRef = clientRef?.collection('visits').doc(id);
    final backRef = AppScope.col('sessions').doc(id);

    await _db.runTransaction<void>((tx) async {
      final doc = await tx.get(ref);
      final data = doc.data();
      final state = await tx.get(stateRef);
      final client = clientRef == null ? null : (await tx.get(clientRef)).data();
      final visit = visitRef == null ? null : (await tx.get(visitRef)).data();
      if (data == null) throw StateError('Чека больше нет');
      final now = SessionModel.fromDoc(doc);
      if (now.partRefunds.any((x) => x['id'] == id)) return; // ответ потерялся, а возврат записан
      // Пока выбирали, чек вернули, переоткрыли или поделили на другой кассе.
      if (_checkPrint(now) != _checkPrint(s)) {
        throw StateError('Чек уже изменили на другом устройстве. Откройте его заново');
      }
      final at = DateTime.now();
      final whole = now.totalWithDiscount;
      Map<String, dynamic>? backVisit;
      if (client != null && visit != null && visit['refunded'] != true) {
        // Кешбэк — целыми бонусами, как его начисляют.
        final earned = (_num(visit['bonusEarned']) * plan.cashbackShare).roundToDouble();
        final total = whole > 0 ? (_num(visit['total']) * plan.backBill / whole * 100).roundToDouble() / 100 : 0.0;
        final paid = (plan.money * 100).roundToDouble() / 100;
        backVisit = {
          ...visit,
          'total': total,
          'paid': paid,
          'bonusEarned': earned,
          'bonusSpent': plan.bonusBack,
          'items': [for (final i in plan.back) {'name': i.name, 'qty': i.qty, 'price': i.price}],
        };
        double rest(String k, double v) => tidy(_num(visit[k]) - v < 0 ? 0 : _num(visit[k]) - v);
        tx.update(visitRef!, {
          'total': rest('total', total),
          'paid': rest('paid', paid),
          'bonusEarned': rest('bonusEarned', earned),
          'bonusSpent': rest('bonusSpent', plan.bonusBack),
          'items': [for (final i in plan.keep) {'name': i.name, 'qty': i.qty, 'price': i.price}],
        });
      }
      final back = <String, dynamic>{
        for (final k in _partFields)
          if (data[k] != null) k: data[k],
        ...plan.backMoney.toMap(),
        'orderItems': [for (final i in plan.back) i.toMap()],
        'discountPercent': 0,
        'refillCount': 0,
        'refillHistory': const [],
        'status': 'closed',
        'deliveryOpen': false,
        'closedWithoutPayment': false,
        'tipsCash': 0,
        'tipsCard': 0,
        if (plan.bonusBack > 0) 'bonusSpent': plan.bonusBack,
        'receiptPrinted': false,
        // Деньгами за эти блюда не платили — и возвращать через кассу нечего.
        'fiscalReceiptPrinted': s.fiscalReceiptPrinted && (part == null || part.back.isNotEmpty),
        if (part != null) ...receipts(part.back),
        'stockDone': true,
        'refundOf': s.id,
      };
      back.addAll(_refundWrites(tx,
          sessionId: id, data: back, shift: state.data(), uid: uid, clientRef: clientRef, client: client,
          visitRef: backVisitRef, visit: backVisit, employeeName: employeeName, employeeId: employeeId, part: true));
      tx.set(backRef, back);
      tx.update(ref, {
        ...plan.keepMoney.toMap(),
        'orderItems': [for (final i in plan.keep) i.toMap()],
        if (_num(data['bonusSpent']) > 0) 'bonusSpent': tidy(_num(data['bonusSpent']) - plan.bonusBack),
        if (part != null) ...{
          ...receipts(part.keep),
          if (part.keep.length < 2 && data['fiscalReceiptMore'] != null) 'fiscalReceiptMore': FieldValue.delete(),
        },
        'partRefunds': FieldValue.arrayUnion([
          {'id': id, 'sum': plan.money, 'at': Timestamp.fromDate(at), 'by': Pd.who(employeeName)},
        ]),
      });
    });
    await ChestnyZnakService().followItems(s.id, id, moved: moved, kept: kept).catchError((Object _) {});
    return SessionModel.fromDoc(await backRef.get());
  }

  /// Что переходит в чек возврата из прежнего: где, когда и кто продал.
  static const _partFields = [
    'tableId', 'tableName', 'employeeId', 'employeeName', 'startTime', 'plannedEnd', 'closedAt', 'guestTag',
    'terminalBank', 'aggregator', 'aggregatorName', 'aggregatorCommission', 'orderType', 'deliveryStatus', 'orderNo', 'source',
    'reservationId', 'loyaltyClientUid', 'discountCardId',
  ];

  /// Отпечаток чека: тот ли он, что на экране.
  static String _checkPrint(SessionModel s) => [
        s.status, s.refunded, s.discountPercent, s.partRefunds.length, PartMoney.of(s).toMap(),
        for (final i in s.orderItems) '${i.lineId}|${i.menuItemId}|${i.qty}|${i.price}',
      ].join('\n');

  /// Фискальный чек, отправленный при оплате, — по нему пробивается
  /// возврат с теми же позициями и формами оплаты. Контакт гостя не
  /// храним: это персональные данные.
  /// [more] — чеки второго юрлица (SaaS, два юрлица в заведении).
  Future<void> saveFiscalReceipt(String sessionId, Map<String, dynamic> receipt,
      {List<Map<String, dynamic>> more = const []}) {
    return _write(AppScope.col('sessions').doc(sessionId).update({
      'fiscalReceipt': {...receipt}..remove('buyerContact'),
      if (more.isNotEmpty)
        'fiscalReceiptMore': [
          for (final m in more) {...m}..remove('buyerContact')
        ],
    }));
  }

  Future<Map<String, dynamic>?> fiscalReceiptOf(String sessionId) async {
    final r = (await AppScope.col('sessions').doc(sessionId).get()).data()?['fiscalReceipt'];
    return r is Map ? Map<String, dynamic>.from(r) : null;
  }

  /// Все чеки продажи по счёту: основной и чеки второго юрлица.
  Future<List<Map<String, dynamic>>> fiscalReceiptsOf(String sessionId) async {
    final d = (await AppScope.col('sessions').doc(sessionId).get()).data() ?? const {};
    return [
      if (d['fiscalReceipt'] is Map) Map<String, dynamic>.from(d['fiscalReceipt'] as Map),
      for (final m in (d['fiscalReceiptMore'] as List? ?? const []))
        if (m is Map) Map<String, dynamic>.from(m),
      // Доставка: чек касса пробила сама, без экрана оплаты.
      if (d['fiscalReceipt'] is! Map && deliverySaleReceipt(d) != null) deliverySaleReceipt(d)!,
      // Чек пробили до оплаты, а программа закрылась раньше, чем записала итог.
      if (d['fiscalReceipt'] is! Map && d['billReceipt'] is Map && (d['billReceipt'] as Map)['unsure'] != true)
        for (final p in ((d['billReceipt'] as Map)['parts'] as List? ?? const []))
          if (p is Map) Map<String, dynamic>.from(p),
    ];
  }

  Future<void> markFiscalRefund(String sessionId, {String? error}) {
    return _write(AppScope.col('sessions').doc(sessionId).update({
      'fiscalRefundSent': error == null,
      'fiscalRefundError': error ?? FieldValue.delete(),
    }));
  }

  /// Отменить возврат чека (если оформили по ошибке) — снова учитывается
  /// в отчётах как обычный оплаченный чек, расход наличных по возврату
  /// помечается отменённым, а гостю возвращается то, что снял возврат.
  Future<void> undoRefundSession(String sessionId, {String employeeName = ''}) async {
    final ref = AppScope.col('sessions').doc(sessionId);
    var restocked = false;
    await _db.runTransaction((tx) async {
      final data = (await tx.get(ref)).data();
      // Повторная отмена второй раз начислила бы гостю бонусы.
      if (data == null || data['refunded'] != true) return;
      restocked = data['refundRestocked'] == true;
      final loyalty = data['refundLoyalty'];
      final uid = loyalty is Map ? (loyalty['uid'] as String? ?? '') : '';
      final clientRef = uid.isEmpty ? null : AppScope.loyaltyCol('clients').doc(uid);
      final visitRef = clientRef?.collection('visits').doc(sessionId);
      final client = clientRef == null ? null : (await tx.get(clientRef)).data();
      // Гость мог удалить свои данные вместе с историей визитов.
      final visitExists = visitRef != null && (await tx.get(visitRef)).exists;

      final opId = (data['refundCashOpId'] ?? '').toString();
      tx.update(ref, {
        'refunded': false,
        'refundedAt': null,
        'refundCashOut': false,
        'refundCashOpId': null,
        'refundLoyalty': FieldValue.delete(),
        'refundRestocked': FieldValue.delete(),
        'refundLoss': FieldValue.delete(),
        // Продукты вернулись на склад вместе с возвратом — списать их снова
        // (сейчас или, если касса выключится, — [finishPendingStock]).
        if (kSaasMode && restocked && data['training'] != true) 'stockDone': false,
      });
      // Потеря по возврату — снова обычная продажа: пара строк отменяется.
      for (final id in (data['refundLoss'] as List? ?? const [])) {
        final move = AppScope.col('inventoryMovements').doc('$id');
        tx is LocalTransaction ? tx.updateIfExists(move, {'cancelled': true}) : tx.update(move, {'cancelled': true});
      }
      if (opId.isNotEmpty) {
        tx.update(AppScope.col('cashOps').doc(opId), {
          'cancelled': true,
          'cancelledBy': Pd.who(employeeName),
          'cancelledAt': Timestamp.fromDate(DateTime.now()),
        });
      }

      if (client != null && loyalty is Map) {
        final refund = LoyaltyRefund.fromMap(loyalty);
        final r = undoLoyaltyRefund(
          balance: _num(client['bonusBalance']),
          totalSpent: _num(client['totalSpent']),
          visits: _num(client['visits']).toInt(),
          refund: refund,
        );
        final now = Timestamp.fromDate(DateTime.now());
        tx.update(clientRef!, {'bonusBalance': r.balance, 'totalSpent': r.totalSpent, 'visits': r.visits});
        if (visitExists) tx.update(visitRef, {'refunded': false});
        _bonusOp(tx, uid, sessionId, 'accrual', 'refund_undone', refund.taken, now);
        _bonusOp(tx, uid, sessionId, 'redeem', 'refund_undone', r.reclaimed, now);
      }
    });
    // Возврат отменили, а продукты по нему вернули на склад — снова списываем.
    if (restocked && kSaasMode) {
      await _finishSaleStock(sessionId, employeeName: employeeName, reason: 'Отмена возврата');
    } else if (restocked) {
      final s = SessionModel.fromDoc(await ref.get());
      await _applyDraws(s.orderItems, employeeName, sign: -1, type: 'writeoff', reason: 'Отмена возврата');
    }
  }

  /// Переоткрыть закрытый чек стола (Админ → «Чеки», см. [ReopenCheck]):
  /// возврат по старому чеку и новый открытый чек того же стола с теми же
  /// позициями, скидкой и гостем. Возвращает id нового чека.
  ///
  /// Склад: продукты старого чека возвращаются и спишутся заново при новой
  /// оплате — по исправленному составу. Наличные: возврат записан расходом,
  /// новая оплата придёт приходом, итог в кассе сходится. Бонусы: кешбэк
  /// старого чека снят, потраченные бонусы вернулись гостю — при новой
  /// оплате их можно списать и начислить снова.
  Future<String> reopenSession(SessionModel s, {required String employeeName, String employeeId = ''}) async {
    if (!NetStatus.online.value) {
      throw StateError('Нет связи с интернетом. Переоткрыть чек можно, когда связь вернётся');
    }
    final problem = ReopenCheck.problem(s, openShift: await currentOpenShift());
    if (problem != null) throw StateError(problem);
    final tableDoc = await AppScope.col('tables').doc(s.tableId).get();
    if (!tableDoc.exists) throw StateError('Стола «${s.tableName}» больше нет на схеме зала');
    final table = TableModel.fromDoc(tableDoc);
    final openNow = kSaasMode ? (await _liveSessionIds(table.activeSessionIds)).length : table.activeSessionIds.length;
    if (openNow >= table.maxOpenSessions) {
      throw StateError('На столе «${table.name}» уже открыто чеков: $openNow из '
          '${table.maxOpenSessions}. Закройте один из них и переоткройте чек снова');
    }
    // Гостя узнаём до возврата: возврат снимает с него кешбэк этого чека.
    final uid = s.loyaltyClientUid.isNotEmpty ? s.loyaltyClientUid : await _loyaltyClientOf(s.id);
    if (!await refundSession(s.id, employeeName: employeeName, employeeId: employeeId)) {
      throw StateError('Чек уже вернули или переоткрыли на другом устройстве');
    }
    final String newId;
    try {
      newId = await openSession(
        table: table,
        employeeName: s.employeeName,
        employeeId: s.employeeId,
        guestTag: s.guestTag,
        tableName: s.tableName,
      );
    } catch (_) {
      // Новый чек не открылся — отменяем возврат, старый чек остаётся как был.
      await undoRefundSession(s.id, employeeName: employeeName).catchError((Object _) {});
      rethrow;
    }
    final now = DateTime.now();
    final old = kSaasMode ? (await AppScope.col('sessions').doc(s.id).get()).data() ?? const {} : const {};
    await AppScope.col('sessions').doc(newId).update({
      'orderItems': ReopenCheck.items(s.orderItems).map((e) => e.toMap()).toList(),
      'discountCardId': s.discountCardId,
      'discountPercent': s.discountPercent,
      // Время за столом считается с настоящего начала визита.
      'startTime': Timestamp.fromDate(s.startTime),
      'plannedEnd': Timestamp.fromDate(s.plannedEnd.isAfter(now) ? s.plannedEnd : now.add(const Duration(minutes: 30))),
      'reopenedFrom': s.id,
      if (kSaasMode) ...{
        if (s.training) 'training': true,
        if (s.serviceOff) 'serviceOff': true,
        if (s.guests > 0) 'guests': s.guests,
        if (old['splitFrom'] != null) 'splitFrom': old['splitFrom'],
        if (old['companyGuests'] != null) 'companyGuests': old['companyGuests'],
      },
      if (uid.isNotEmpty) 'loyaltyClientUid': uid,
    });
    await AppScope.col('sessions').doc(s.id).update({
      'reopenedTo': newId,
      'reopenedAt': Timestamp.fromDate(now),
      'reopenedBy': Pd.who(employeeName),
    });
    unawaited(syncTableBusyUntil(table.id).catchError((Object _) {}));
    await restockRefundedSession(s.id, employeeName: employeeName, reason: 'Чек переоткрыт')
        .catchError((Object _) => 0);
    unawaited(AuditLogService.instance.log(
      action: 'check_reopened',
      employeeName: employeeName,
      sessionId: s.id,
      tableName: s.tableName,
      amount: s.totalWithDiscount,
      details: {'newSessionId': newId},
    ));
    return newId;
  }

  /// Гость, которому за чек начислялся кешбэк. У новых чеков он записан
  /// при оплате; у старых ищем по истории бонусов, а если кешбэка не было
  /// (одни кальяны) — по отметке bonusAccruedFor в профиле.
  Future<String> _loyaltyClientOf(String sessionId) async {
    try {
      final data = (await AppScope.col('sessions').doc(sessionId).get()).data();
      final uid = (data?['loyaltyClientUid'] as String?) ?? '';
      // Карточку могли привязать к приложению — тогда гость живёт под новым
      // номером, а история бонусов и депозита уже переписана на него.
      if (uid.isNotEmpty) {
        final here = await AppScope.loyaltyCol('clients').doc(uid).get();
        if (here.exists) return uid;
        for (final name in ['bonusOperations', if (kSaasMode) 'walletOps']) {
          final moved = await AppScope.loyaltyCol(name).where('sessionId', isEqualTo: sessionId).limit(1).get();
          final now = moved.docs.isEmpty ? '' : '${moved.docs.first.data()['clientUid'] ?? ''}';
          if (now.isNotEmpty && now != uid) return now;
        }
        return uid;
      }
      final ops = await AppScope.loyaltyCol('bonusOperations')
          .where('sessionId', isEqualTo: sessionId)
          .where('type', isEqualTo: 'accrual')
          .limit(1)
          .get();
      if (ops.docs.isNotEmpty) return (ops.docs.first.data()['clientUid'] as String?) ?? '';
      final clients =
          await AppScope.loyaltyCol('clients').where('bonusAccruedFor', isEqualTo: sessionId).limit(1).get();
      if (clients.docs.isNotEmpty) return clients.docs.first.id;
    } catch (_) {
      // Не нашли — вернём деньги без правки бонусов, чек важнее.
    }
    return '';
  }

  /// Строка в истории бонусов гостя — то, что он видит в профиле.
  static void _bonusOp(
      Transaction tx, String uid, String sessionId, String type, String reason, double amount, Timestamp at) {
    if (amount <= 0) return;
    tx.set(AppScope.loyaltyCol('bonusOperations').doc(), {
      'clientUid': uid,
      'sessionId': sessionId,
      'type': type,
      'reason': reason,
      'amount': amount,
      'createdAt': at,
    });
  }

  static double _num(Object? v) => v is num ? v.toDouble() : 0;

  /// Закрытые чеки за период [start; end) — источник данных для отчётов и
  /// X-отчёта. Специально фильтруется только по диапазону closedAt (у
  /// активных чеков это поле всегда null и они никогда сюда не попадают),
  /// поэтому запросу достаточно автоматического одиночного индекса
  /// Firestore — не нужно вручную создавать составной индекс в консоли.
  Future<List<SessionModel>> closedSessionsInRange(DateTime start, DateTime end) async {
    final snap = await AppScope.col('sessions')
        .where('closedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(start))
        .where('closedAt', isLessThan: Timestamp.fromDate(end))
        .orderBy('closedAt', descending: true)
        .get();
    // Учебные чеки стажёра (SaaS) — не выручка: в отчёты, Z, зарплату не идут.
    return snap.docs.map((d) => SessionModel.fromDoc(d)).where((s) => !(kSaasMode && s.training)).toList();
  }

  // ---------- СМЕНЫ (КАССА) ----------
  // Кассовая смена одна на заведение: открывается при входе сотрудника,
  // закрывается в X-отчёте. Все чеки, закрытые за время смены, относятся к
  // ней, даже через полночь.

  /// Текущая открытая смена, если она есть. null, если ни одна смена сейчас
  /// не открыта (например, самый первый вход в приложение или после
  /// закрытия предыдущей смены).
  Future<ShiftModel?> currentOpenShift() async {
    // Только where по status: orderBy по другому полю требует составного
    // индекса. Открытая смена всегда одна (транзакция через meta/shiftState).
    final snap = await AppScope.col('shifts').where('status', isEqualTo: 'open').limit(1).get();
    if (snap.docs.isEmpty) return null;
    return ShiftModel.fromDoc(snap.docs.first);
  }

  /// Стрим текущей открытой смены — используется, чтобы X-отчёт и другие
  /// экраны сразу видели открытие/закрытие смены без перезагрузки.
  Stream<ShiftModel?> openShiftStream() {
    // См. комментарий в currentOpenShift() — без orderBy, чтобы не требовать
    // составной индекс, из-за отсутствия которого стрим падал в ошибку
    // сразу после открытия смены и переставал обновляться.
    return _openShiftS.get(
        _k(),
        () => AppScope.col('shifts')
            .where('status', isEqualTo: 'open')
            .limit(1)
            .snapshots()
            .map((snap) => snap.docs.isEmpty ? null : ShiftModel.fromDoc(snap.docs.first))
            // Ошибку глушим: экраны остаются на последнем известном
            // состоянии смены. Firestore после ошибки закрывает
            // подписку, SharedStreams выбрасывает ключ, и следующая
            // перерисовка подпишется заново.
            .handleError((_) {}));
  }

  /// Открывает смену, если открытой нет, и возвращает её id. Указатель —
  /// в meta/shiftState: транзакции SDK читают только документы, не
  /// запросы, и так два одновременных входа не откроют две смены.
  Future<String> openShiftIfNeeded(String employeeName, {String employeeId = ''}) async {
    final stateRef = AppScope.col('meta').doc('shiftState');
    final shiftRef = AppScope.col('shifts').doc();
    final now = DateTime.now();

    final resultId = await _db.runTransaction<String>((tx) async {
      final stateDoc = await tx.get(stateRef);
      final data = stateDoc.data();
      final currentOpenId = data?['openShiftId'] as String?;

      // Указатель может остаться на закрытой смене, если закрытие прервалось
      // на середине. Проверяем саму смену: закрыта или пропала — открываем
      // новую, иначе «Открыть смену» молча ничего бы не делала.
      if (currentOpenId != null && currentOpenId.isNotEmpty) {
        final referencedShiftDoc = await tx.get(AppScope.col('shifts').doc(currentOpenId));
        final referencedData = referencedShiftDoc.data();
        final referencedStatus = referencedData?['status'] as String?;
        if (referencedShiftDoc.exists && referencedStatus == 'open') {
          return currentOpenId;
        }
        // Указатель "протух" (протухший id закрытой/удалённой смены) —
        // падаем через создание новой смены ниже.
      }

      final shift = ShiftModel(
        id: shiftRef.id,
        openedAt: now,
        openedBy: employeeName,
        openedById: employeeId,
        status: 'open',
        // Размен — то, что оставили в кассе, закрывая прошлую смену.
        openingCash: ((data?['cashLeft'] ?? 0) as num).toDouble(),
      );
      tx.set(shiftRef, shift.toMap());
      // merge: в этом же документе счётчик Z-отчётов, необнуляемый итог и
      // размен — без merge новая смена их стирала, и нумерация Z начиналась
      // снова с №1.
      tx.set(stateRef, {'openShiftId': shiftRef.id}, SetOptions(merge: true));
      return shiftRef.id;
    });

    return resultId;
  }

  /// Закрывает смену (X-отчёт) и сбрасывает указатель в meta/shiftState —
  /// одной транзакцией, чтобы указатель не остался на закрытой смене.
  ///
  /// [cash] — пересчёт кассы: сколько должно быть, сколько насчитали,
  /// сколько инкассировать и сколько оставить на размен. Инкассация
  /// записывается в эту же смену той же транзакцией.
  Future<void> closeShift(String shiftId, String employeeName, {String employeeId = '', ShiftCashClose? cash}) async {
    final now = DateTime.now();
    final shiftRef = AppScope.col('shifts').doc(shiftId);
    final stateRef = AppScope.col('meta').doc('shiftState');
    // Данные для Z-отчёта — до транзакции (внутри неё запросы нельзя). Не
    // собрались (нет связи) — смену всё равно закрываем, отчёт тогда
    // соберётся по чекам при просмотре.
    ZReportInput? zIn;
    try {
      zIn = await _zReportInput(shiftId, now);
    } catch (e) {
      debugPrint('closeShift: данные Z-отчёта не собраны: $e');
    }
    // Последний снятый Z-отчёт: номер и необнуляемый итог продолжаются от
    // него, даже если счётчик в meta/shiftState раньше затёрся.
    var prevZ = 0;
    double prevGrand = 0;
    try {
      for (final sh in await closedShifts(limit: 30)) {
        final z = sh.z;
        if (z == null || sh.id == shiftId) continue;
        if (z.number > prevZ) {
          prevZ = z.number;
          prevGrand = z.grandTotal;
        }
      }
    } catch (_) {}
    final closed = await _db.runTransaction<bool>((tx) async {
      final shiftDoc = await tx.get(shiftRef);
      final stateDoc = await tx.get(stateRef);
      // Смену уже закрыли с другого устройства (или повторное нажатие) —
      // второй раз не закрываем: иначе инкассация записалась бы дважды,
      // а размен следующей смены затёрся бы. Ошибку бросаем уже после
      // транзакции: в вебе исключение изнутри неё теряет свой текст.
      if (!shiftDoc.exists || (shiftDoc.data()?['status'] ?? 'open') != 'open') {
        return false;
      }
      final state = stateDoc.data();
      final stateZ = asNum(state?['lastZ'])?.toInt() ?? 0;
      final lastZ = stateZ >= prevZ ? stateZ : prevZ;
      final stateGrand = asNum(state?['grandTotal'])?.toDouble() ?? 0;
      final grand = stateZ >= prevZ ? stateGrand : prevGrand;
      final collectOp = cash != null && cash.collect > 0
          ? CashOp(
              id: '',
              shiftId: shiftId,
              type: CashOpType.collection,
              amount: cash.collect,
              comment: 'При закрытии смены',
              employeeName: employeeName,
              employeeId: employeeId,
              createdAt: now,
            )
          : null;
      final z = zIn == null
          ? null
          : ZReport.build(
              number: lastZ + 1,
              shift: ShiftModel.fromDoc(shiftDoc),
              closedAt: now,
              closedBy: employeeName,
              sold: zIn.sold,
              refunds: zIn.refunds,
              ops: [...zIn.ops, if (collectOp != null) collectOp],
              grandTotalBefore: grand,
              countedCash: cash?.counted,
              leftCash: cash?.leave,
              voidsCount: zIn.voidsCount,
              voidsTotal: zIn.voidsTotal,
            );
      tx.update(shiftRef, {
        if (z != null) 'zNumber': z.number,
        if (z != null) 'z': z.toMap(),
        'status': 'closed',
        'closedAt': Timestamp.fromDate(now),
        'closedBy': Pd.who(employeeName),
        if (cash != null) ...{
          'closingExpectedCash': cash.expected,
          'closingCountedCash': cash.counted,
          'closingCollected': cash.collect,
          'closingLeftCash': cash.leave,
        },
      });
      if (cash != null && cash.collect > 0) {
        final opRef = AppScope.col('cashOps').doc();
        tx.set(
            opRef,
            CashOp(
              id: opRef.id,
              shiftId: shiftId,
              type: CashOpType.collection,
              amount: cash.collect,
              comment: 'При закрытии смены',
              employeeName: employeeName,
              employeeId: employeeId,
              createdAt: now,
            ).toMap());
      }
      final data = stateDoc.data();
      tx.set(
          stateRef,
          {
            if (data?['openShiftId'] == shiftId) 'openShiftId': null,
            // Что оставили в кассе — размен следующей смены.
            if (cash != null) 'cashLeft': cash.leave,
            // Счётчик Z-отчётов и необнуляемый итог заведения.
            if (z != null) 'lastZ': z.number,
            if (z != null) 'grandTotal': z.grandTotal,
          },
          SetOptions(merge: true));
      return true;
    });
    if (!closed) throw StateError('Смена уже закрыта на другом устройстве');
  }

  Future<ZReportInput> _zReportInput(String shiftId, DateTime end) async {
    final shift = ShiftModel.fromDoc(await AppScope.col('shifts').doc(shiftId).get());
    final till = end.add(const Duration(seconds: 1));
    final results = await Future.wait([
      closedSessionsInRange(shift.openedAt, till),
      refundedSessionsInRange(shift.openedAt, till),
      cashOpsForShift(shiftId),
    ]);
    final voids = await AuditLogService.instance.voidsBetween(shift.openedAt, till);
    return ZReportInput(
      sold: results[0] as List<SessionModel>,
      refunds: results[1] as List<SessionModel>,
      ops: results[2] as List<CashOp>,
      voidsCount: voids?.$1 ?? 0,
      voidsTotal: voids?.$2 ?? 0,
    );
  }

  /// Z-отчёт закрытой смены: снимок из документа, а у смен, закрытых до
  /// Z-отчётов или без связи, — собранный по чекам (без номера).
  Future<ZReport> zReportOf(ShiftModel shift) async {
    if (shift.z != null) return shift.z!;
    final end = shift.closedAt ?? DateTime.now();
    final input = await _zReportInput(shift.id, end);
    return ZReport.build(
      number: 0,
      shift: shift,
      closedAt: end,
      closedBy: shift.closedBy ?? '',
      sold: input.sold,
      refunds: input.refunds,
      ops: input.ops,
      countedCash: shift.closingCountedCash,
      leftCash: shift.closingLeftCash,
      voidsCount: input.voidsCount,
      voidsTotal: input.voidsTotal,
    );
  }

  /// Закрытые смены с Z-отчётами — архив, свежие сверху.
  Future<List<ShiftModel>> closedShifts({int limit = 60}) async =>
      (await recentShifts(limit: limit)).where((s) => !s.isOpen).toList();

  /// Записать результат закрытия смены на ККТ в Z-отчёт смены.
  Future<void> saveZFiscal(String shiftId, ZFiscal fiscal) =>
      AppScope.col('shifts').doc(shiftId).update({'zFiscal': fiscal.toMap()});

  /// Чеки, возвращённые за период [start; end) — по дате возврата.
  Future<List<SessionModel>> refundedSessionsInRange(DateTime start, DateTime end) async {
    final snap = await AppScope.col('sessions')
        .where('refundedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(start))
        .where('refundedAt', isLessThan: Timestamp.fromDate(end))
        .get();
    return snap.docs.map((d) => SessionModel.fromDoc(d)).where((s) => !(kSaasMode && s.training)).toList();
  }

  // ---------- ЗАРПЛАТА: ПРЕМИИ, ШТРАФЫ, ВЫПЛАТЫ ----------

  Future<List<PayrollAdjustment>> payrollAdjustmentsInRange(DateTime from, DateTime to) async {
    final snap = await AppScope.col('payrollAdjustments')
        .where('at', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .where('at', isLessThan: Timestamp.fromDate(to))
        .get();
    return snap.docs.map(PayrollAdjustment.fromDoc).where((a) => !a.cancelled).toList()
      ..sort((a, b) => a.at.compareTo(b.at));
  }

  /// [cashShiftId] — выдали наличными из кассы этой смены: в «Наличных в
  /// кассе» сразу появляется выплата, и смена сходится.
  Future<void> addPayrollAdjustment(PayrollAdjustment a, {String cashShiftId = ''}) async {
    final batch = _db.batch();
    final op = cashShiftId.isEmpty ? null : AppScope.col('cashOps').doc();
    batch.set(AppScope.col('payrollAdjustments').doc(), {...a.toMap(), if (op != null) 'cashOpId': op.id});
    if (op != null) {
      batch.set(
          op,
          CashOp(
            id: op.id,
            shiftId: cashShiftId,
            type: CashOpType.payout,
            amount: a.amount,
            comment: a.type == PayrollAdjustment.advance ? 'Аванс (зарплата)' : 'Зарплата',
            employeeName: a.createdBy,
            createdAt: DateTime.now(),
          ).toMap());
    }
    await batch.commit();
  }

  Future<void> cancelPayrollAdjustment(PayrollAdjustment a, String by) async {
    final mark = {'cancelled': true, 'cancelledBy': Pd.who(by), 'cancelledAt': Timestamp.fromDate(DateTime.now())};
    final batch = _db.batch()..update(AppScope.col('payrollAdjustments').doc(a.id), mark);
    // Деньги были из кассы — возвращаются в неё.
    if (a.cashOpId.isNotEmpty) {
      final op = AppScope.col('cashOps').doc(a.cashOpId);
      if ((await op.get()).data()?['cancelled'] == false) batch.update(op, mark);
    }
    await batch.commit();
  }

  // ---------- НАЛИЧНЫЕ В КАССЕ ----------

  static final _cashOpsS = SharedStreams<List<CashOp>>();

  /// Операции с наличными смены (инкассации, внесения, выплаты, возвраты)
  /// — живые, по времени. Одно равенство — индекс не нужен.
  Stream<List<CashOp>> cashOpsStream(String shiftId) => _cashOpsS.get(
      _k(shiftId),
      () => AppScope.col('cashOps')
          .where('shiftId', isEqualTo: shiftId)
          .snapshots()
          .map((snap) => snap.docs.map(CashOp.fromDoc).toList()..sort((a, b) => a.createdAt.compareTo(b.createdAt))));

  Future<List<CashOp>> cashOpsForShift(String shiftId) async {
    final snap = await AppScope.col('cashOps').where('shiftId', isEqualTo: shiftId).get();
    return snap.docs.map(CashOp.fromDoc).toList()..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  /// Операции за период — для отчёта «по дате и времени».
  Future<List<CashOp>> cashOpsInRange(DateTime start, DateTime end) async {
    final snap = await AppScope.col('cashOps')
        .where('createdAt', isGreaterThanOrEqualTo: Timestamp.fromDate(start))
        .where('createdAt', isLessThan: Timestamp.fromDate(end))
        .get();
    return snap.docs.map(CashOp.fromDoc).toList()..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  Future<void> addCashOp(CashOp op) async {
    final ref = AppScope.col('cashOps').doc();
    await ref.set(op.toMap());
  }

  /// Ошибочную операцию не удаляем, а отменяем — она остаётся в истории.
  Future<void> cancelCashOp(String opId, String employeeName) async {
    await AppScope.col('cashOps').doc(opId).update({
      'cancelled': true,
      'cancelledBy': Pd.who(employeeName),
      'cancelledAt': Timestamp.fromDate(DateTime.now()),
    });
  }

  /// Поправить размен на начало смены (если пересчитали и там не столько).
  Future<void> setOpeningCash(String shiftId, double amount) async {
    await AppScope.col('shifts').doc(shiftId).update({'openingCash': amount});
  }

  /// Последние N смен (для просмотра прошлых смен в X-отчёте), отсортированы
  /// от самой свежей к самой старой.
  Future<List<ShiftModel>> recentShifts({int limit = 30}) async {
    final snap = await AppScope.col('shifts').orderBy('openedAt', descending: true).limit(limit).get();
    return snap.docs.map((d) => ShiftModel.fromDoc(d)).toList();
  }

  /// Закрытые (оплаченные) чеки, относящиеся к конкретной смене: всё, что
  /// было закрыто в промежутке [shift.openedAt; shift.closedAt ?? сейчас).
  /// Именно на этом строится X-отчёт — вместо календарных суток, из-за
  /// которых отчёт "пропадал" ровно в полночь, если смена ещё не закрыта.
  Future<List<SessionModel>> closedSessionsForShift(ShiftModel shift) {
    final end = shift.closedAt ?? DateTime.now().add(const Duration(minutes: 1));
    return closedSessionsInRange(shift.openedAt, end);
  }

  // ---------- ЛИЧНЫЕ СМЕНЫ СОТРУДНИКОВ (ДЛЯ ЗАРПЛАТЫ) ----------
  // Не кассовая смена: у каждого сотрудника своя, открытых может быть
  // несколько — по ним считаются отработанные часы. Указатели открытых
  // смен — map employeeId → id в meta/staffShiftState, по той же причине,
  // что и meta/shiftState.

  /// Личная смена не начинается раньше открытия заведения: пришёл заранее —
  /// часы для зарплаты считаются от открытия. Часы работы не заданы или не
  /// разобрались — время не трогаем.
  DateTime _clampToVenueOpening(DateTime now) =>
      clampShiftStartToOpening(now, VenueService.instance.cached.workingHours);

  /// Начинает личную смену сотрудника, если у него сейчас нет открытой.
  /// Если она уже открыта — просто возвращает её id, не создавая вторую.
  Future<String> clockIn(Employee employee) async {
    final stateRef = AppScope.col('meta').doc('staffShiftState');
    final shiftRef = AppScope.col('staffShifts').doc();
    // Начало ставит сервер — перевод часов планшета назад смену не
    // удлинит. До открытия заведения время в зарплату не идёт: момент
    // открытия пишем в countFrom.
    // Время нажатия по серверным часам (ServerClock): без интернета смена
    // начинается тогда, когда сотрудник нажал, а не когда вернулась связь.
    final tapped = kSaasMode ? ServerClock.startTime()?.toLocal() : null;
    final now = tapped ?? DateTime.now();
    final startedAt = _clampToVenueOpening(now);

    final id = await _db.runTransaction<String>((tx) async {
      final stateDoc = await tx.get(stateRef);
      final openByEmployee = Map<String, dynamic>.from(stateDoc.data()?['openByEmployee'] ?? {});
      final currentOpenId = openByEmployee[employee.id] as String?;

      // Как и в openShiftIfNeeded: доверяем указателю, только если смена,
      // на которую он ссылается, на самом деле ещё открыта — иначе (сеть
      // оборвалась между закрытием смены и сбросом указателя) кнопка
      // "Начать смену" молча ничего не делала бы вечно.
      if (currentOpenId != null && currentOpenId.isNotEmpty) {
        final referencedDoc = await tx.get(AppScope.col('staffShifts').doc(currentOpenId));
        final started = (referencedDoc.data()?['startedAt'] as Timestamp?)?.toDate();
        // Забытую со вчера смену не продолжаем — иначе в зарплату попадут
        // сутки. Она остаётся открытой, пока сотрудник или админ не укажет
        // время ухода (меню сотрудника и табель это подсказывают).
        if (referencedDoc.exists &&
            referencedDoc.data()?['status'] == 'open' &&
            (started == null || !isStaleShift(started))) {
          return currentOpenId;
        }
        // Забытую со вчера смену закрываем через 8 часов после начала с
        // пометкой «закрыта автоматически» — иначе у сотрудника висели бы две
        // открытые смены. Время ухода админ поправит в табеле.
        if (referencedDoc.exists && referencedDoc.data()?['status'] == 'open' && started != null) {
          final end = started.add(const Duration(hours: 8));
          tx.update(referencedDoc.reference, {
            'status': 'closed',
            'endedAt': Timestamp.fromDate(end.isAfter(now) ? now : end),
            'autoClosed': true,
          });
        }
      }

      tx.set(shiftRef, {
        'employeeId': employee.id,
        if (Pd.mirror) 'employeeName': employee.name,
        'startedAt': tapped != null ? Timestamp.fromDate(tapped) : FieldValue.serverTimestamp(),
        // Когда запись дошла до сервера: сильно позже startedAt — нажали без
        // интернета (в табеле это видно).
        if (tapped != null) 'syncedAt': FieldValue.serverTimestamp(),
        'endedAt': null,
        'status': 'open',
        'manual': false,
        if (startedAt.isAfter(now)) 'countFrom': Timestamp.fromDate(startedAt),
      });
      openByEmployee[employee.id] = shiftRef.id;
      tx.set(stateRef, {'openByEmployee': openByEmployee}, SetOptions(merge: true));
      return shiftRef.id;
    });
    // Смена уже шла (открыли до обновления) — сотрудника в списке могло не
    // быть; дописать его повторно безопасно.
    await _putTipsMember(employee, startedAt);
    return id;
  }

  /// Сотрудник появляется в списке «кому оставить чаевые» у гостя, когда
  /// начинает смену. Отдельной записью, а не в транзакции смены: если
  /// правила базы для meta/tipsTeam ещё не выложены, учёт рабочего времени
  /// не должен ломаться из-за чаевых. Расхождения чинит [syncTipsTeam].
  Future<void> _putTipsMember(Employee employee, DateTime since) async {
    try {
      await TipsService.teamRef.set({
        'members': {employee.id: TipsService.memberOf(employee, since).toMap()},
        'updatedAt': Timestamp.fromDate(DateTime.now()),
      }, SetOptions(merge: true));
    } catch (_) {}
  }

  /// Пересобирает список «кто на смене» для чаевых по открытым личным
  /// сменам. Вызывается при старте кассы: чинит смены, открытые до
  /// обновления, и убирает тех, чью смену закрыли вручную в табеле.
  Future<void> syncTipsTeam() async {
    final open = await AppScope.col('staffShifts').where('status', isEqualTo: 'open').get();
    final employees = {for (final e in await employeesOnce()) e.id: e};
    final members = <String, dynamic>{};
    for (final d in open.docs) {
      final shift = StaffShiftModel.fromDoc(d);
      final e = employees[shift.employeeId];
      if (e == null) continue;
      members[e.id] = TipsService.memberOf(e, shift.startedAt).toMap();
    }
    // set без merge: состав заменяется целиком, лишние записи уходят.
    await TipsService.teamRef.set({
      'members': members,
      'updatedAt': Timestamp.fromDate(DateTime.now()),
    });
  }

  /// Заканчивает личную смену. При обычном нажатии «Закончить смену»
  /// конец ставит сервер. [endedAt] — ручное время ухода (забыл закончить
  /// вчера, админ дозакрывает в табеле): запись помечается ручной и
  /// подписывается тем, кто правил ([editor]), — это видно в зарплате.
  Future<void> clockOut(String shiftId, String employeeId, {DateTime? endedAt, Employee? editor}) async {
    final shiftRef = AppScope.col('staffShifts').doc(shiftId);
    final stateRef = AppScope.col('meta').doc('staffShiftState');
    final manual = endedAt != null;
    // Уход — по серверным часам на момент нажатия (см. clockIn).
    final tapped = !manual && kSaasMode ? ServerClock.endTime()?.toLocal() : null;
    final wasCurrent = await _db.runTransaction<bool>((tx) async {
      final stateDoc = await tx.get(stateRef);
      tx.update(shiftRef, {
        'status': 'closed',
        'endedAt': manual
            ? Timestamp.fromDate(endedAt)
            : tapped != null
                ? Timestamp.fromDate(tapped)
                : FieldValue.serverTimestamp(),
        if (tapped != null) 'endSyncedAt': FieldValue.serverTimestamp(),
        if (manual) ...{
          'manual': true,
          'editedBy': Pd.who(editor?.name ?? '', id: editor?.id ?? ''),
          'editedById': editor?.id ?? '',
          'editedAt': FieldValue.serverTimestamp(),
        },
      });
      final openByEmployee = Map<String, dynamic>.from(stateDoc.data()?['openByEmployee'] ?? {});
      if (openByEmployee[employeeId] == shiftId) {
        openByEmployee[employeeId] = null;
        tx.set(stateRef, {'openByEmployee': openByEmployee}, SetOptions(merge: true));
        return true;
      }
      return false;
    });
    // Ушёл со смены — гость больше не видит его в выборе, кому чаевые.
    // Только если закрыли ТЕКУЩУЮ смену: админ, дозакрывающий в табеле
    // вчерашнюю забытую смену, не должен убрать того, кто работает сейчас.
    if (wasCurrent) _removeTipsMember(employeeId).ignore();
    if (manual) {
      AuditLogService.instance.log(
        action: 'staff_shift_closed_manually',
        employeeName: editor?.name ?? '',
        details: {'shiftId': shiftId, 'employeeId': employeeId, 'endedAt': endedAt.toIso8601String()},
      ).ignore();
    }
  }

  Future<void> _removeTipsMember(String employeeId) async {
    try {
      await TipsService.teamRef.set({
        'members': {employeeId: FieldValue.delete()},
        'updatedAt': Timestamp.fromDate(DateTime.now()),
      }, SetOptions(merge: true));
    } catch (_) {}
  }

  /// Стрим текущей открытой личной смены ОДНОГО сотрудника — для
  /// переключателя "Моя смена" в меню сотрудника. Два равенства (employeeId +
  /// status), без orderBy по другому полю — составной индекс не требуется.
  Stream<StaffShiftModel?> openStaffShiftStream(String employeeId) => _openStaffShiftS.get(
      _k(employeeId),
      () => AppScope.col('staffShifts')
          .where('employeeId', isEqualTo: employeeId)
          .where('status', isEqualTo: 'open')
          .limit(1)
          .snapshots()
          .map((snap) => snap.docs.isEmpty ? null : StaffShiftModel.fromDoc(snap.docs.first))
          .handleError((_) => null));

  /// Все сейчас открытые личные смены (по всем сотрудникам) — для
  /// предупреждения в "Смены сотрудников"/"Зарплата": пока смена не закрыта,
  /// в расчёт зарплаты её часы не попадают.
  Stream<List<StaffShiftModel>> openStaffShiftsStream() => _openStaffShiftsS.get(
      _k(),
      () => AppScope.col('staffShifts')
          .where('status', isEqualTo: 'open')
          .snapshots()
          .map((snap) => snap.docs.map(StaffShiftModel.fromDoc).toList()));

  /// Открытые личные смены разово — кто сейчас на смене, перед тем как
  /// закончить свою смену или закрыть смену заведения.
  Future<List<StaffShiftModel>> openStaffShiftsOnce() async {
    final snap = await AppScope.col('staffShifts').where('status', isEqualTo: 'open').get();
    return snap.docs.map(StaffShiftModel.fromDoc).toList();
  }

  /// Закрытые личные смены за [start; end) по времени закрытия — одно
  /// поле, без составного индекса. Открытые не попадают: пока смена идёт,
  /// платить не за что. Отменённые записи остаются в табеле зачёркнутыми,
  /// [includeCancelled] — для него.
  Future<List<StaffShiftModel>> closedStaffShiftsInRange(DateTime start, DateTime end,
      {bool includeCancelled = false}) async {
    final snap = await AppScope.col('staffShifts')
        .where('endedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(start))
        .where('endedAt', isLessThan: Timestamp.fromDate(end))
        .orderBy('endedAt', descending: true)
        .get();
    return snap.docs.map((d) => StaffShiftModel.fromDoc(d)).where((s) => includeCancelled || !s.cancelled).toList();
  }

  /// Все личные смены сотрудника — для проверки пересечения при ручном
  /// вводе. Их сотни за всё время, сравнить на клиенте дешевле индекса.
  Future<List<StaffShiftModel>> allStaffShiftsForEmployee(String employeeId) async {
    final snap = await AppScope.col('staffShifts').where('employeeId', isEqualTo: employeeId).get();
    return snap.docs.map((d) => StaffShiftModel.fromDoc(d)).toList();
  }

  /// Ручное добавление смены (админ восстанавливает забытую запись).
  /// Запись помечается ручной и подписывается [editor]; правка — в журнал.
  Future<void> addStaffShift(StaffShiftModel shift, {required Employee editor}) async {
    await AppScope.col('staffShifts').add({
      ...shift.toMap(),
      'manual': true,
      'editedBy': Pd.who(editor.name, id: editor.id),
      'editedById': editor.id,
      'editedAt': FieldValue.serverTimestamp(),
    });
    AuditLogService.instance.log(
      action: 'staff_shift_added',
      employeeName: editor.name,
      details: {
        'employee': Pd.who(shift.employeeName, id: shift.employeeId),
        'startedAt': shift.startedAt.toIso8601String(),
        'endedAt': shift.endedAt?.toIso8601String() ?? '',
      },
    ).ignore();
  }

  /// Правка времени смены админом. Сотрудника у записи не сменить —
  /// иначе можно было бы переписать чужие часы на себя.
  Future<void> updateStaffShift(StaffShiftModel before, StaffShiftModel after, {required Employee editor}) async {
    await AppScope.col('staffShifts').doc(before.id).update({
      'startedAt': Timestamp.fromDate(after.startedAt),
      // Начало поправили руками — считаем с него, а не с открытия заведения.
      if (before.countFrom != null && after.startedAt.difference(before.startedAt).inMinutes.abs() >= 1)
        'countFrom': FieldValue.delete(),
      'endedAt': after.endedAt != null ? Timestamp.fromDate(after.endedAt!) : null,
      'status': after.endedAt != null ? 'closed' : 'open',
      'manual': true,
      'editedBy': Pd.who(editor.name, id: editor.id),
      'editedById': editor.id,
      'editedAt': FieldValue.serverTimestamp(),
    });
    AuditLogService.instance.log(
      action: 'staff_shift_edited',
      employeeName: editor.name,
      details: {
        'employee': Pd.who(before.employeeName, id: before.employeeId),
        'before': '${before.startedAt.toIso8601String()} – ${before.endedAt?.toIso8601String() ?? ''}',
        'after': '${after.startedAt.toIso8601String()} – ${after.endedAt?.toIso8601String() ?? ''}',
      },
    ).ignore();
  }

  /// Смены не удаляются: ошибочную отменяют, запись остаётся в табеле с
  /// именем того, кто отменил.
  Future<void> cancelStaffShift(StaffShiftModel shift, {required Employee editor}) async {
    await AppScope.col('staffShifts').doc(shift.id).update({
      'cancelled': true,
      'cancelledBy': Pd.who(editor.name, id: editor.id),
      'cancelledAt': FieldValue.serverTimestamp(),
    });
    AuditLogService.instance.log(
      action: 'staff_shift_cancelled',
      employeeName: editor.name,
      details: {
        'employee': Pd.who(shift.employeeName, id: shift.employeeId),
        'startedAt': shift.startedAt.toIso8601String(),
        'endedAt': shift.endedAt?.toIso8601String() ?? '',
      },
    ).ignore();
  }

  // ---------- МЕНЮ ----------

  /// Категории меню. В SaaS, пока данные в Firebase, — из серверного кеша
  /// (обновляется раз в 5 мин) вместо прямой Firestore-подписки.
  Stream<List<MenuCategory>> categoriesStream() => _menuCatS.get(_k(), () => _menuCatSource());

  Stream<List<MenuCategory>> _menuCatSource() async* {
    final cache = GatewayCacheService.instance;
    // Кеш сервера (раз в 5 мин) — только пока данные в Firebase и он уже
    // ответил: на своём сервере данных подписка живая и лимитов нет.
    if (kSaasMode && kSaasGatewayUrl.isNotEmpty && !AppDb.isLocal && cache.loaded) {
      yield cache.menuCategories;
      yield* cache.menuCategoriesStream;
      return;
    }
    yield* AppScope.col('menuCategories')
        .orderBy('order')
        .snapshots()
        .map((snap) => snap.docs.map(MenuCategory.fromDoc).toList());
  }

  /// Позиции меню по id (для фискального чека: ставка НДС, предмет
  /// расчёта). Удалённые позиции просто отсутствуют в ответе.
  Future<Map<String, MenuItem>> menuItemsByIds(Set<String> ids) async {
    final docs = await Future.wait(ids.map((id) => AppScope.col('menuItems').doc(id).get()));
    return {
      for (final d in docs)
        if (d.exists) d.id: MenuItem.fromDoc(d)
    };
  }

  /// Позиции меню. В SaaS с настроенным шлюзом данные берутся из
  /// серверного кеша вместо прямой Firestore-подписки.
  Stream<List<MenuItem>> menuItemsStream() => _menuItemS.get(_k(), () => _menuItemSource());

  Stream<List<MenuItem>> _menuItemSource() async* {
    final cache = GatewayCacheService.instance;
    // Кеш сервера (раз в 5 мин) — только пока данные в Firebase и он уже
    // ответил: на своём сервере данных подписка живая и лимитов нет.
    if (kSaasMode && kSaasGatewayUrl.isNotEmpty && !AppDb.isLocal && cache.loaded) {
      yield cache.menuItems;
      yield* cache.menuItemsStream;
      return;
    }
    yield* AppScope.col('menuItems').snapshots().map((snap) => snap.docs.map(MenuItem.fromDoc).toList());
  }

  /// Новая категория встаёт в конец. Две одновременные «Новая категория»
  /// могут получить одинаковый order — это безвредно.
  ///
  /// [parentId] — подкатегория раздела: она берёт вид раздела (кухня, бар,
  /// лаунж-зона, услуги) — печать по цехам, проценты и запрет продажи на
  /// вынос работают как у раздела.
  Future<String> addCategory(String name, {String imageUrl = '', String parentId = ''}) async {
    final snap = await AppScope.col('menuCategories').get();
    var maxOrder = -1;
    var kind = '';
    for (final d in snap.docs) {
      final order = (d.data()['order'] as num?)?.toInt() ?? 0;
      if (order > maxOrder) maxOrder = order;
      if (parentId.isNotEmpty && d.id == parentId) kind = MenuCategory.fromDoc(d).effectiveKind;
    }
    final docRef = AppScope.col('menuCategories').doc();
    await docRef.set({
      'name': name,
      'order': maxOrder + 1,
      'imageUrl': imageUrl,
      if (parentId.isNotEmpty) 'parentId': parentId,
      if (kind.isNotEmpty) 'kind': kind,
    });
    return docRef.id;
  }

  /// Перенести категорию в раздел (подкатегория) или наверх ([parentId]
  /// пусто). В раздел — берёт его вид; у раздела с подкатегориями
  /// вкладывать нельзя (один уровень).
  Future<void> setCategoryParent(String id, String parentId) async {
    if (parentId == id) return;
    final patch = <String, dynamic>{'parentId': parentId.isEmpty ? FieldValue.delete() : parentId};
    if (parentId.isNotEmpty) {
      final p = await AppScope.col('menuCategories').doc(parentId).get();
      if (p.exists) {
        final kind = MenuCategory.fromDoc(p).effectiveKind;
        if (kind.isNotEmpty) patch['kind'] = kind;
      }
    }
    await AppScope.col('menuCategories').doc(id).update(patch);
  }

  Future<void> renameCategory(String id, String name) {
    return AppScope.col('menuCategories').doc(id).update({'name': name});
  }

  /// Что в категории (SaleKind): от этого зависят проценты кальянщику и
  /// бармену и раздельная печать чеков. Пусто — по названию категории.
  ///
  /// Подкатегории раздела получают тот же вид — цех у раздела один.
  Future<void> setCategoryKind(String id, String kind) async {
    final k = SaleKind.normalize(kind);
    final kids = await AppScope.col('menuCategories').where('parentId', isEqualTo: id).get();
    final batch = _db.batch();
    batch.update(AppScope.col('menuCategories').doc(id), {'kind': k});
    for (final d in kids.docs) {
      batch.update(d.reference, {'kind': k});
    }
    await batch.commit();
  }

  /// Сохраняет ссылку на фото-плитку категории (после загрузки через
  /// StorageService) — используется в редакторе меню и на плитках
  /// категорий у сотрудника.
  Future<void> updateCategoryImage(String id, String imageUrl) {
    return AppScope.col('menuCategories').doc(id).update({'imageUrl': imageUrl});
  }

  Future<void> reorderCategories(List<MenuCategory> orderedCategories) async {
    final batch = _db.batch();
    for (var i = 0; i < orderedCategories.length; i++) {
      batch.update(AppScope.col('menuCategories').doc(orderedCategories[i].id), {'order': i});
    }
    await batch.commit();
  }

  Future<void> deleteCategory(String id) => AppScope.col('menuCategories').doc(id).delete();

  /// Новая позиция меню; возвращает её номер (для фото).
  Future<String> addMenuItem(MenuItem item) async {
    final ref = AppScope.col('menuItems').doc();
    await settled(ref.set(item.toMap()));
    return ref.id;
  }

  /// Дождаться сервера, но не дольше [wait]: запись уже на экране и в очереди,
  /// без связи или при медленной сети форма не должна «висеть». Отказ
  /// сервера (нет прав) за это время — ошибка.
  static Future<void> settled(Future<void> write, {Duration wait = const Duration(seconds: 5)}) async {
    if (!NetStatus.online.value) {
      unawaited(write.catchError((Object _) {}));
      return;
    }
    await write.timeout(wait, onTimeout: () {});
  }

  Future<void> updateMenuItem(MenuItem item) {
    // Ручная правка снимает отметку автостоп-листа: решение за админом.
    return AppScope.col('menuItems').doc(item.id).update({
      ...item.toMap(),
      ..._clearedMenuFields(item.toMap(), MenuItem.optionalFields),
      'autoStoppedBy': FieldValue.delete(),
      'autoStopped': FieldValue.delete(),
    });
  }

  // toMap пишет часть полей только со значением: снятую галочку «Почасовая
  // оплата» или убранный процент надо стереть, иначе старое осталось бы.
  static Map<String, dynamic> _clearedMenuFields(Map<String, dynamic> map, Iterable<String> keys) =>
      {for (final k in keys) if (!map.containsKey(k)) k: FieldValue.delete()};

  /// Сохранить из карточки блюда только то, что в ней поменяли: цену, которую
  /// тем временем исправили на другой кассе или в кабинете, не затираем.
  /// Возвращает false, если менять нечего.
  Future<bool> saveMenuItemChanges(MenuItem was, MenuItem now) async {
    final a = was.toMap(), b = now.toMap();
    String enc(Object? v) => jsonEncode(v);
    final patch = <String, dynamic>{
      for (final e in b.entries)
        if (enc(a[e.key]) != enc(e.value)) e.key: e.value,
      for (final k in a.keys)
        if (!b.containsKey(k)) k: FieldValue.delete(),
    };
    if (patch.isEmpty) return false;
    // Бонус сотруднику поменяли — проданное до этой минуты считается по
    // прежнему (MenuItem.bonusAt).
    if (patch.containsKey('staffBonus') || patch.containsKey('staffBonusPct')) {
      final log = [...was.bonusWas, (DateTime.now(), was.staffBonus, was.staffBonusPct)];
      patch['bonusWas'] = [
        for (final (until, rub, pct) in log.skip(log.length > 30 ? log.length - 30 : 0))
          {'until': Timestamp.fromDate(until), 'rub': rub, 'pct': pct},
      ];
    }
    // Вкл/выкл продажи руками — решение за админом: отметку автостопа снимаем.
    if (patch.containsKey('available')) {
      patch['autoStoppedBy'] = FieldValue.delete();
      patch['autoStopped'] = FieldValue.delete();
    }
    await settled(AppScope.col('menuItems').doc(now.id).update(patch));
    const stockKeys = {'components', 'recipePortions', 'inventoryItemId', 'weight', 'weightUnit', 'byWeight'};
    if (kSaasMode && patch.keys.any(stockKeys.contains)) unawaited(_refreshAutoStop(now.id));
    return true;
  }

  /// Блюдо сняла касса (автостоп), а рецепт или привязку к складу поправили:
  /// теперь всего хватает — снова в продаже, не хватает другого продукта —
  /// отметка на нём. В стоп-лист правка карточки не отправляет: рецепты
  /// заводят и до первого прихода.
  Future<void> _refreshAutoStop(String id) async {
    try {
      final ref = AppScope.col('menuItems').doc(id);
      final data = (await ref.get()).data();
      if (data == null || data['available'] != false || (data['autoStoppedBy'] ?? '').toString().isEmpty) return;
      final stock = {
        for (final d in (await AppScope.col('inventoryItems').get()).docs) d.id: InventoryItem.fromDoc(d),
      };
      final short = shortProduct(MenuItem.fromMap({...data, 'id': id}), stock);
      await ref.update(
          short == null ? {'available': true, 'autoStoppedBy': FieldValue.delete()} : {'autoStoppedBy': short});
    } catch (_) {
      // Без связи — следующий приход или продажа пересчитают сами.
    }
  }

  /// Продаётся позиция или в стоп-листе — одним полем.
  Future<void> setMenuItemAvailable(String id, bool available) => AppScope.col('menuItems')
      .doc(id)
      .update({
        'available': available,
        'autoStoppedBy': FieldValue.delete(),
        // Отметка прежних версий: с ней блюдо, снятое руками, вернулось бы само.
        'autoStopped': FieldValue.delete(),
      });

  /// Сохраняет фото конкретного блюда/позиции меню.
  Future<void> updateMenuItemImage(String id, String imageUrl) {
    return AppScope.col('menuItems').doc(id).update({'imageUrl': imageUrl});
  }

  Future<void> deleteMenuItem(String id) => AppScope.col('menuItems').doc(id).delete();

  // ---------- СКИДОЧНЫЕ КАРТЫ ----------
  Stream<List<DiscountCard>> discountCardsStream() {
    return AppScope.col('discountCards')
        .snapshots()
        .map((snap) => snap.docs.map((d) => DiscountCard.fromDoc(d)).toList());
  }

  // Имя гостя и заметка — сначала в справочник (на этой кассе сразу,
  // на сервер в РФ — из очереди), затем документ: в режиме mirror toMap()
  // берёт их уже из справочника, и очищенная заметка не вернётся.
  Future<void> addDiscountCard(DiscountCard card) async {
    final ref = AppScope.col('discountCards').doc();
    await _putCardPd(ref.id, card);
    final saved = DiscountCard(
      id: ref.id,
      cardNumber: card.cardNumber,
      guestName: card.enteredGuestName,
      discountPercent: card.discountPercent,
      notes: card.enteredNotes,
      active: card.active,
    );
    await ref.set(saved.toMap());
  }

  Future<void> updateDiscountCard(DiscountCard card) async {
    await _putCardPd(card.id, card);
    await AppScope.col('discountCards').doc(card.id).update(card.toMap());
  }

  // Карту сохраняют только из редактора — в нём все поля, и пустое значит
  // «стёрли».
  Future<void> _putCardPd(String id, DiscountCard card) =>
      People.instance.put('card', id, name: card.enteredGuestName, extra: {'notes': card.enteredNotes});

  Future<void> setDiscountCardActive(String id, bool active) {
    return AppScope.col('discountCards').doc(id).update({'active': active});
  }

  Future<void> deleteDiscountCard(String id) => AppScope.col('discountCards').doc(id).delete();

  /// Ищет только среди активных карт — деактивированную карту сотрудник
  /// применить не сможет, даже зная номер.
  Future<DiscountCard?> findCardByNumber(String number) async {
    // Номер — как завели карту; не нашлась — те же буквы другой раскладкой.
    for (final n in {number.trim(), typedCode(number)}) {
      final snap = await AppScope.col('discountCards')
          .where('cardNumber', isEqualTo: n)
          .where('active', isEqualTo: true)
          .limit(1)
          .getSure();
      if (snap.docs.isNotEmpty) return DiscountCard.fromDoc(snap.docs.first);
    }
    return null;
  }

  // ---------- СОТРУДНИКИ ----------
  static final _employeesS = SharedStreams<List<Employee>>();

  /// Общая подписка: меню сотрудника, X-отчёт и «кто на смене» читают
  /// одну и ту же, а не открывают каждый свою.
  /// В SaaS с настроенным шлюзом данные берутся из серверного кеша.
  Stream<List<Employee>> employeesStream() => _employeesS.get(_k(), () => _employeeSource());

  Stream<List<Employee>> _employeeSource() async* {
    final cache = GatewayCacheService.instance;
    // Кеш сервера (раз в 5 мин) — только пока данные в Firebase и он уже
    // ответил: на своём сервере данных подписка живая и лимитов нет.
    if (kSaasMode && kSaasGatewayUrl.isNotEmpty && !AppDb.isLocal && cache.loaded) {
      yield cache.employees;
      yield* cache.employeesStream;
      return;
    }
    yield* AppScope.col('employees').snapshots().map((snap) => snap.docs.map(Employee.fromDoc).toList());
  }

  /// Список сотрудников разово — для отчётов. Не `employeesStream().first`:
  /// первый снимок подписки отдаётся из локального кэша, и сотрудник,
  /// заведённый на другом планшете, в «Зарплату» не попадал.
  static const _payKeys = [
    'name', 'role', 'position', 'hourlyRateEnabled', 'hourlyRate', 'shiftRateEnabled', 'shiftRate', //
    'overtimeEnabled', 'overtimeThresholdHours', 'overtimeMultiplier', 'overtimeHourRate', 'salesPercentEnabled',
    'salesPercentRate', 'checkPercentExcludesHookah', 'hookahPercentRate', 'barPercentRate', 'revenueSteps', 'payHistory',
  ];

  static Map<String, dynamic> _formerRecord(Map<String, dynamic> d) => {
        for (final k in _payKeys)
          if (d.containsKey(k)) k: d[k],
        'firedAt': FieldValue.serverTimestamp(),
      };

  /// Уволенные — для расчёта за время, которое они отработали.
  Future<List<Employee>> formerEmployeesOnce() async {
    final snap = await AppScope.col('formerEmployees').get();
    return snap.docs.map(Employee.fromDoc).toList();
  }

  Future<List<Employee>> employeesOnce() async {
    final snap = await AppScope.col('employees').get();
    return snap.docs.map((d) => Employee.fromDoc(d)).toList();
  }

  /// Кто может стоять на смене — все, кроме администраторов.
  ///
  /// Администратор заводит меню, правит цены и смотрит отчёты; в зале он не
  /// работает. Слать ему вызовы гостей и напоминания об углях незачем,
  /// поэтому в списке «кто на смене» его нет.
  Future<List<Employee>> shiftCandidates() async {
    final snap = await AppScope.col('employees').get();
    return snap.docs.map(Employee.fromDoc).where((e) => e.role != AppConstants.roleAdmin).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  /// Новый сотрудник. Его первые условия оплаты сразу пишутся в историю —
  /// с этого момента они и действуют.
  Future<void> addEmployee(Employee e, {Employee? editor}) async {
    final ref = AppScope.col('employees').doc();
    // Имя — в справочник (на сервер в РФ уходит из очереди).
    await People.instance.put('staff', ref.id, name: e.enteredName);
    await ref.set({
      ...e.toMap(),
      if (e.payTerms.configured)
        'payHistory': [
          PayChange(at: DateTime.now(), terms: e.payTerms, byId: editor?.id ?? '', byName: editor?.name ?? '').toMap(),
        ],
    });
  }

  /// Сохранить карточку. Если поменялась оплата — дописываем запись в
  /// историю: новые ставки действуют с этого момента, прошлые смены
  /// считаются по старым. Правка — в журнал действий.
  Future<void> updateEmployee(Employee e, {Employee? editor}) async {
    final ref = AppScope.col('employees').doc(e.id);
    // Новое имя — сначала в справочник: toMap() и чаевые берут его оттуда.
    if (e.enteredName.isNotEmpty) await People.instance.put('staff', e.id, name: e.enteredName);
    String? changed;
    await _db.runTransaction((tx) async {
      final snap = await tx.get(ref);
      final before = snap.exists ? Employee.fromDoc(snap) : e;
      // PIN открытым текстом в базе больше не держим.
      final update = <String, dynamic>{...e.toMap(), 'pinCode': FieldValue.delete()};
      // Сменили PIN — хеш, которого у нового PIN нет, убираем: иначе старый
      // PIN продолжал бы открывать кассу по оставшемуся хешу.
      final pinChanged = (e.pinHash.isNotEmpty && e.pinHash != before.pinHash) ||
          (e.pinHash2.isNotEmpty && e.pinHash2 != before.pinHash2);
      if (pinChanged) {
        if (e.pinHash2.isEmpty && before.pinHash2.isNotEmpty) update['pinHash2'] = FieldValue.delete();
        if (e.pinHash.isEmpty && before.pinHash.isNotEmpty) update['pinHash'] = FieldValue.delete();
      }
      if (before.payTerms != e.payTerms) {
        final history = [...before.payHistory];
        // Первая правка: записываем, как было до неё, — «с самого начала».
        // Кроме случая, когда зарплата вовсе не была настроена: тогда
        // первые условия действуют и для уже отработанных смен.
        if (history.isEmpty && before.payTerms.configured) {
          history.add(PayChange(at: PayChange.since, terms: before.payTerms));
        }
        history.add(PayChange(
          at: history.isEmpty ? PayChange.since : DateTime.now(),
          terms: e.payTerms,
          byId: editor?.id ?? '',
          byName: editor?.name ?? '',
        ));
        update['payHistory'] = history.map((c) => c.toMap()).toList();
        changed = '${before.payTerms.summary()} → ${e.payTerms.summary()}';
      }
      tx.update(ref, update);
    });
    if (changed != null) {
      AuditLogService.instance.log(
        action: 'pay_terms_changed',
        employeeName: editor?.name ?? '',
        details: {'employee': Pd.who(e.name, id: e.id), 'change': changed},
      ).ignore();
    }
  }

  /// Удаляет сотрудника. Его открытую личную смену закрываем сейчас же и
  /// убираем его из списка «кому чаевые»: иначе удалённый числился бы на
  /// смене у коллег («вы уходите не последним») и в выборе у гостя.
  Future<void> deleteEmployee(String id) async {
    final open =
        await AppScope.col('staffShifts').where('employeeId', isEqualTo: id).where('status', isEqualTo: 'open').get();
    for (final d in open.docs) {
      final since = (d.data()['startedAt'] as Timestamp?)?.toDate();
      // Забытую смену не закрываем «сейчас»: в расчёт попали бы сутки и недели.
      final stale = since != null && isStaleShift(since);
      await clockOut(d.id, id, endedAt: stale ? since.add(const Duration(hours: 8)) : null);
    }
    // Условия оплаты уволенного остаются: отработанное до увольнения ещё не
    // выплачено, и из «Зарплаты» он пропадать не должен.
    final ref = AppScope.col('employees').doc(id);
    if (kSaasMode) {
      try {
        final d = (await ref.get()).data();
        if (d != null) await AppScope.col('formerEmployees').doc(id).set(_formerRecord(d));
      } catch (_) {
        // Нет связи или старые правила — увольнению это не мешает.
      }
    }
    await ref.delete();
    await _removeTipsMember(id);
  }

  /// Сотрудник по id — по нему восстанавливается вход на планшете, где
  /// PIN уже вводили. Сам PIN на устройстве не хранится.
  Future<Employee?> employeeById(String id) async {
    if (id.isEmpty) return null;
    final doc = await AppScope.col('employees').doc(id).get();
    return doc.exists ? Employee.fromDoc(doc) : null;
  }

  /// Вход по PIN: ищем по хэшу. Старую запись с PIN открытым текстом
  /// находим по нему и сразу переводим на хэш.
  Future<Employee?> findByPin(String pin, {bool retried = false}) async {
    if (WebPin.enabled) return WebPin.find(pin);
    // SaaS: сначала хеш с секретом заведения (pinHash2), потом старый.
    await PinPepper.ensure(wait: true);
    final found = await _findByPinOnce(pin);
    if (found != null || !kSaasMode || retried) return found;
    // Не нашли. Секрет мог устареть или ещё не прийти — спросим сервер ещё
    // раз; изменился — проверяем PIN снова.
    if (await PinPepper.refresh()) return findByPin(pin, retried: true);
    if (PinHash.pepper == null || PinHash.pepper!.isEmpty) {
      // Без секрета не проверить PIN, заданные в кабинете (только pinHash2):
      // это не «неверный PIN», а нет ключа с сервера.
      final emps = await AppScope.col('employees').limit(200).get();
      final v2only = emps.docs.any((d) {
        final m = d.data();
        return (m['pinHash2'] ?? '').toString().isNotEmpty && (m['pinHash'] ?? '').toString().isEmpty;
      });
      if (v2only) throw PinKeyMissingException(PinPepper.lastError);
    }
    return null;
  }

  Future<Employee?> _findByPinOnce(String pin) async {
    final hash2 = await PinHash.of2(pin);
    if (hash2 != null) {
      final snap2 = await AppScope.col('employees').where('pinHash2', isEqualTo: hash2).limit(1).get();
      if (snap2.docs.isNotEmpty) return Employee.fromDoc(snap2.docs.first);
    }
    final hash = await PinHash.of(pin);
    final snap = await AppScope.col('employees').where('pinHash', isEqualTo: hash).limit(1).get();
    if (snap.docs.isNotEmpty) {
      final doc = snap.docs.first;
      // Вошли по старому хешу — дописываем новый (PIN сейчас известен).
      if (hash2 != null) {
        unawaited(_write(doc.reference.update({'pinHash2': hash2})).catchError((Object _) {}));
        return Employee.fromDoc(doc).copyWith(pinHash2: hash2);
      }
      return Employee.fromDoc(doc);
    }
    final legacy = await AppScope.col('employees').where('pinCode', isEqualTo: pin).limit(1).get();
    if (legacy.docs.isEmpty) return null;
    final doc = legacy.docs.first;
    final f = await PinHash.fields(pin);
    unawaited(_write(doc.reference.update({...f, 'pinCode': FieldValue.delete()})).catchError((Object _) {}));
    return Employee.fromDoc(doc).copyWith(pinHash: f['pinHash'] ?? '', pinHash2: f['pinHash2'] ?? '', pinCode: '');
  }

  /// Перевод всех PIN заведения, ещё хранящихся открытым текстом, на хэши.
  /// Вызывается при старте кассы; если таких нет — один пустой запрос.
  Future<void> migratePlainPins() async {
    try {
      final snap = await AppScope.col('employees').where('pinCode', isGreaterThan: '').get();
      for (final d in snap.docs) {
        final pin = (d.data()['pinCode'] ?? '').toString();
        if (pin.isEmpty) continue;
        await _write(d.reference.update({...await PinHash.fields(pin), 'pinCode': FieldValue.delete()}));
      }
    } catch (_) {
      // Не критично: переведём при следующем входе сотрудника.
    }
  }

  /// Проверка, что PIN ещё не занят другим сотрудником (excludeId — при
  /// редактировании существующего сотрудника, чтобы не конфликтовать с самим собой)
  Future<bool> isPinTaken(String pin, {String? excludeId}) async {
    final hash = await PinHash.of(pin);
    final hash2 = await PinHash.of2(pin);
    final snaps = await Future.wait([
      AppScope.col('employees').where('pinHash', isEqualTo: hash).get(),
      AppScope.col('employees').where('pinCode', isEqualTo: pin).get(),
      if (hash2 != null) AppScope.col('employees').where('pinHash2', isEqualTo: hash2).get(),
    ]);
    return snaps.any((s) => s.docs.any((d) => d.id != excludeId));
  }

  /// Удаляет стол, только если на нём сейчас нет открытых чеков — чтобы не
  /// потерять активный сеанс с заказом гостя.
  Future<void> deleteTableSafe(String tableId) async {
    final doc = await AppScope.col('tables').doc(tableId).get();
    final data = doc.data();
    final ids = ((data?['activeSessionIds'] ?? []) as List);
    if (data != null && (data['status'] == 'occupied' || ids.isNotEmpty)) {
      throw TableOccupiedDeleteException();
    }
    await AppScope.col('tables').doc(tableId).delete();
    await TableKeyService.instance.remove(tableId);
  }

  /// Удаляет категорию меню вместе со всеми её позициями (каскадно),
  /// чтобы не оставлять "осиротевшие" позиции без категории.
  /// Удаляет раздел вместе с его подкатегориями и всеми их позициями.
  Future<void> deleteCategoryCascade(String categoryId) async {
    final kids = await AppScope.col('menuCategories').where('parentId', isEqualTo: categoryId).get();
    final ids = [categoryId, for (final d in kids.docs) d.id];
    final batch = _db.batch();
    for (final id in ids) {
      final items = await AppScope.col('menuItems').where('categoryId', isEqualTo: id).get();
      for (final doc in items.docs) {
        batch.delete(doc.reference);
      }
      batch.delete(AppScope.col('menuCategories').doc(id));
    }
    await batch.commit();
  }

  // ---------- СКЛАД (ОСТАТКИ) ----------
  // Склад — отдельный от меню справочник: позиции меню — это то, что
  // продаётся гостю, а позиции склада — это то, что физически лежит в
  // подсобке (граммы табака, литры сиропа, банки пива, угли и т.п.).
  // Список позиций полностью произвольный и настраивается админом.

  Stream<List<InventoryItem>> inventoryItemsStream() => _inventoryItemsS.get(
      _k(),
      () => AppScope.col('inventoryItems')
          .snapshots()
          .map((snap) => snap.docs.map((d) => InventoryItem.fromDoc(d)).toList()));

  Stream<InventoryItem?> inventoryItemStream(String id) => _inventoryItemS.get(
      _k(id),
      () => AppScope.col('inventoryItems')
          .doc(id)
          .snapshots()
          .map((doc) => doc.exists ? InventoryItem.fromDoc(doc) : null));

  Future<String> addInventoryItem(InventoryItem item) async {
    final ref = await AppScope.col('inventoryItems').add(newStockItemMap(item));
    return ref.id;
  }

  /// Продукт для создания: с кодами упаковок (обычное сохранение карточки
  /// их не пишет — см. [InventoryItem.codes]).
  static Map<String, dynamic> newStockItemMap(InventoryItem item) => {
        ...item.toMap(),
        if (item.codes.isNotEmpty) 'codes': item.codes,
        if (item.codeQty.isNotEmpty) 'codeQty': item.codeQty,
      };

  /// Новый продукт склада сразу с остатком: сам продукт и строка прихода в
  /// истории — одной записью. Возвращает продукт с номером.
  Future<InventoryItem> createStockItem(InventoryItem item, {String employeeName = '', String reason = 'Начальный остаток'}) async {
    final ref = AppScope.col('inventoryItems').doc();
    final batch = _db.batch()..set(ref, newStockItemMap(item));
    if (item.quantity > 0) {
      batch.set(AppScope.col('inventoryMovements').doc(), {
        'itemId': ref.id,
        'itemName': item.name,
        'unit': item.unit.name,
        'type': 'receipt',
        'delta': item.quantity,
        'resultingQty': item.quantity,
        'reason': reason,
        if (item.costPrice > 0) 'unitCost': item.costPrice,
        'employeeName': employeeName,
        'createdAt': FieldValue.serverTimestamp(),
      });
    }
    await settled(batch.commit());
    return item.withId(ref.id);
  }

  /// Обновляет карточку позиции склада. Остаток здесь не переписывается —
  /// для этого [adjustInventoryQuantity]. Исключение — смена единицы
  /// измерения: остаток пересчитывается, иначе «500 г» стали бы «500 кг».
  /// Порог «мало на складе» приходит уже пересчитанным из формы.
  /// [only] (SaaS) — какие поля меняет форма: остальное (рецепт, цена,
  /// изменённые тем временем на другой кассе) не затирается.
  Future<void> updateInventoryItem(InventoryItem item, {Set<String>? only}) async {
    final ref = AppScope.col('inventoryItems').doc(item.id);
    final map = item.toMap()..remove('quantity');
    if (only?.contains('ware') ?? false) map['ware'] = item.ware;
    if (only != null) map.removeWhere((k, _) => k != 'updatedAt' && !only.contains(k));
    final current = await ref.get();
    final currentUnitName = current.data()?['unit'] as String?;
    if (currentUnitName != null) {
      final currentUnit = InventoryUnitX.fromName(currentUnitName);
      if (currentUnit != item.unit) {
        final currentQty = (current.data()?['quantity'] as num?)?.toDouble() ?? 0;
        map['quantity'] = tidy(currentUnit.convertTo(currentQty, item.unit));
        if (kSaasMode) {
          // Выход рецепта заготовки и остатки в цехах — в той же единице:
          // без пересчёта «выход 10 л» стал бы «10 мл».
          final output = (current.data()?['recipeOutput'] as num?)?.toDouble() ?? 0;
          if (output > 0) map['recipeOutput'] = tidy(currentUnit.convertTo(output, item.unit));
          final zones = current.data()?['zones'];
          if (zones is Map && zones.isNotEmpty) {
            map['zones'] = {
              for (final e in zones.entries)
                if (e.value is num) '${e.key}': tidy(currentUnit.convertTo((e.value as num).toDouble(), item.unit)),
            };
          }
          // «Пачка — 500 г»: в килограммах это 0,5, а не 500. Другой вид
          // единицы — прежнее количество в упаковке ничего не значит.
          final packs = current.data()?['codeQty'];
          if (packs is Map && packs.isNotEmpty) {
            map['codeQty'] = {
              if (currentUnit.compatibleWith(item.unit))
                for (final e in packs.entries)
                  if (e.value is num) '${e.key}': tidy(currentUnit.convertTo((e.value as num).toDouble(), item.unit)),
            };
          }
        }
      }
    }
    await ref.update(map);
  }

  /// Исправить цену закупки продукта (SaaS), ₽ за кг/л/шт: остаток не
  /// меняется, себестоимость блюд пересчитывается сразу. [receipt] — ошибка
  /// была в этом приходе: правим и его, прибыль считается по партиям.
  /// Без связи запись уходит в очередь.
  Future<void> setInventoryCost(
    InventoryItem item,
    double price, {
    InventoryMovement? receipt,
    bool setCurrent = true,
    required String employeeName,
  }) async {
    final v = double.parse(price.toStringAsFixed(2));
    final batch = _db.batch();
    if (setCurrent) {
      batch.update(AppScope.col('inventoryItems').doc(item.id),
          {'costPrice': v, 'updatedAt': Timestamp.fromDate(DateTime.now())});
    }
    final lot = receipt != null && receipt.canFixPrice && v > 0 ? receipt : null;
    if (lot != null) batch.update(AppScope.col('inventoryMovements').doc(lot.id), {'unitCost': v});
    if (!setCurrent && lot == null) return;
    final done = batch.commit();
    if (NetStatus.online.value) {
      await done.timeout(const Duration(seconds: 12), onTimeout: () {});
    } else {
      unawaited(done.catchError((Object _) {}));
    }
    unawaited(AuditLogService.instance.log(
      action: 'stock_price_changed',
      employeeName: employeeName,
      details: {
        'itemId': item.id,
        'item': item.name,
        'unit': item.unit.priceUnit.name,
        'from': setCurrent ? item.costPrice : lot!.unitCost,
        'to': v,
        if (lot != null) 'receipt': true,
        if (lot != null) 'receiptFrom': lot.unitCost,
      },
    ));
  }

  /// Последний приход продукта с ценой — чтобы исправить ошибку и в нём.
  Future<InventoryMovement?> lastPricedReceipt(String itemId) async {
    try {
      final snap = await AppScope.col('inventoryMovements')
          .where('itemId', isEqualTo: itemId)
          .where('type', isEqualTo: 'receipt')
          .orderBy('createdAt', descending: true)
          .limit(20)
          .get()
          .timeout(const Duration(seconds: 6));
      return snap.docs.map(InventoryMovement.fromDoc).where((m) => m.canFixPrice && m.unitCost > 0).firstOrNull;
    } catch (_) {
      return null;
    }
  }

  /// Отменить приход, списание или корректировку (SaaS): остаток меняется
  /// обратно, в журнале — обе строки с пометкой. Два устройства не отменят
  /// дважды: проверка и запись — одной транзакцией, поэтому нужна связь.
  /// Цена закупки возвращается, если после этого прихода её не меняли;
  /// priceKept — осталась как есть, её стоит проверить.
  Future<({double after, bool priceKept})> cancelInventoryMovement(InventoryMovement m, {required String employeeName}) async {
    if (!NetStatus.online.value) throw StateError('Нет связи — отменить можно, когда касса снова на связи');
    final itemRef = AppScope.col('inventoryItems').doc(m.itemId);
    final moveRef = AppScope.col('inventoryMovements').doc(m.id);
    final backRef = AppScope.col('inventoryMovements').doc('cancel_${m.id}');
    var after = 0.0;
    var kept = false;
    var unit = m.unit;
    await _db.runTransaction((tx) async {
      final moveSnap = await tx.get(moveRef);
      final itemSnap = await tx.get(itemRef);
      if (!moveSnap.exists || !itemSnap.exists) throw StateError('Продукт или эта запись уже удалены');
      final move = InventoryMovement.fromDoc(moveSnap);
      if (!move.canCancel) throw StateError('Эта запись уже отменена');
      final item = InventoryItem.fromDoc(itemSnap);
      unit = item.unit;
      final delta = -move.unit.convertTo(move.delta, item.unit);
      after = tidy(item.quantity + delta);
      final prev = (moveSnap.data()?['prevCost'] as num?)?.toDouble() ?? 0;
      double? cost;
      if (move.type == 'receipt') {
        if (prev > 0) {
          final wasAvg = averagedCost(
              have: move.resultingQty - move.delta, oldCost: prev, output: move.delta, batchCost: move.unitCost);
          if (move.unitCost > 0 && (wasAvg - item.costPrice).abs() < 0.006) cost = prev;
        }
        kept = cost == null;
      }
      final now = Timestamp.fromDate(DateTime.now());
      tx.update(itemRef, {'quantity': after, 'updatedAt': now, if (cost != null) 'costPrice': cost});
      tx.update(moveRef, {'cancelled': true, 'cancelledAt': now});
      tx.set(
          backRef,
          InventoryMovement(
            id: backRef.id,
            itemId: item.id,
            itemName: item.name,
            unit: item.unit,
            type: 'correction',
            delta: delta,
            resultingQty: after,
            reason: switch (move.type) {
              'receipt' => 'Отмена: приход',
              'writeoff' => 'Отмена: списание',
              'count' => 'Отмена: ревизия',
              _ => 'Отмена: корректировка',
            },
            employeeName: employeeName,
            createdAt: DateTime.now(),
          ).toMap()
            ..['cancelOf'] = m.id);
    });
    unawaited(AuditLogService.instance.log(
      action: 'stock_move_cancelled',
      employeeName: employeeName,
      details: {'itemId': m.itemId, 'item': m.itemName, 'type': m.type, 'qty': m.delta.abs(), 'unit': m.unit.name},
    ));
    try {
      await syncStopList(m.itemId, after, unit);
    } catch (_) {}
    return (after: after, priceKept: kept);
  }

  /// Включить/выключить отслеживание позиции — на усмотрение админа.
  /// Выключенная позиция остаётся в справочнике с историей и остатком, но
  /// пропадает из активного списка и из будущих ревизий, пока её не
  /// включат обратно.
  Future<void> setInventoryItemActive(String id, bool active) {
    return AppScope.col('inventoryItems').doc(id).update({'active': active});
  }

  Future<void> deleteInventoryItem(String id) => AppScope.col('inventoryItems').doc(id).delete();

  /// Ищет позицию склада по GTIN (штрихкод/код маркировки) — используется
  /// при сканировании на экране меню, чтобы найти, какую позицию добавить
  /// в чек. GTIN хранится в поле [InventoryItem.gtin], которое заполняется
  /// один раз при заведении позиции.
  Future<InventoryItem?> inventoryItemById(String id) async => id.isEmpty ? null : (await _stockByIds({id}))[id];

  Future<InventoryItem?> findInventoryItemByGtin(String gtin) async {
    // SaaS: штрихкод на упаковке — 13 цифр (EAN-13), в коде маркировки —
    // те же цифры с нулём впереди (GTIN-14). Ищем оба вида.
    final variants = kSaasMode ? gtinVariants(gtin) : [gtin];
    if (variants.isEmpty) return null;
    final byGtin = AppScope.col('inventoryItems').where('gtin', whereIn: variants);
    if (!kSaasMode) {
      final snap = await byGtin.limit(1).get();
      return snap.docs.isEmpty ? null : InventoryItem.fromDoc(snap.docs.first);
    }
    // Кодов у продукта бывает несколько: упаковка, короб, новая партия. А один
    // код — у двух: старый продукт отключили и завели новый. Нужен действующий.
    final found = [
      for (final d in (await byGtin.limit(10).get()).docs) InventoryItem.fromDoc(d),
      for (final d in (await AppScope.col('inventoryItems').where('codes', arrayContains: stockKeyOf(gtin)).limit(10).get()).docs)
        InventoryItem.fromDoc(d),
    ];
    return found.where((i) => i.active).firstOrNull ?? found.firstOrNull;
  }

  /// Поставщики из последних приходов — подсказка в накладной.
  Future<List<String>> recentSuppliers() async {
    try {
      final snap = await AppScope.col('inventoryMovements').orderBy('createdAt', descending: true).limit(400).get();
      final out = <String>{};
      for (final d in snap.docs) {
        final s = d.data()['supplier'];
        if (s is String && s.trim().isNotEmpty) out.add(s.trim());
      }
      return out.toList();
    } catch (_) {
      return const [];
    }
  }

  /// Запомнить за продуктом код упаковки (SaaS). [qty] — сколько продукта в
  /// ней, в единицах продукта; не указано — одна штука или объём из названия.
  /// [from] — продукт, за которым код числился по ошибке. Приращениями: две
  /// кассы, привязавшие разные коды, друг друга не затирают.
  Future<void> bindStockCode(InventoryItem item, String code, {double? qty, bool? marked, InventoryItem? from}) async {
    final key = stockKeyOf(code);
    if (key.isEmpty) return;
    final batch = _db.batch();
    batch.update(AppScope.col('inventoryItems').doc(item.id), stockCodeFields(item, key, qty: qty, marked: marked));
    if (from != null && from.id != item.id) {
      batch.update(AppScope.col('inventoryItems').doc(from.id), {
        'codes': FieldValue.arrayRemove([key]),
        'codeQty.$key': FieldValue.delete(),
        if (stockKeyOf(from.gtin) == key) 'gtin': '',
      });
    }
    await settled(batch.commit());
  }

  /// Поля записи нового кода — для [bindStockCode] и прихода одной пачкой.
  static Map<String, dynamic> stockCodeFields(InventoryItem item, String key, {double? qty, bool? marked}) => {
        'codes': FieldValue.arrayUnion([key]),
        if (qty != null && qty > 0) 'codeQty.$key': qty,
        // Старые версии кассы и сервер знают одно поле — первый штрихкод.
        if (item.gtin.trim().isEmpty && key.length == 14) 'gtin': key,
        if (marked == true && !item.isMarked) 'isMarked': true,
        'updatedAt': FieldValue.serverTimestamp(),
      };

  /// Убрать код у продукта (привязали по ошибке).
  Future<void> unbindStockCode(InventoryItem item, String key) =>
      settled(AppScope.col('inventoryItems').doc(item.id).update({
        'codes': FieldValue.arrayRemove([key]),
        'codeQty.$key': FieldValue.delete(),
        if (stockKeyOf(item.gtin) == key) 'gtin': '',
      }));

  /// Ищет позицию меню, привязанную к данной позиции склада — чтобы после
  /// сканирования штрихкода/кода маркировки добавить в чек не саму
  /// складскую позицию, а соответствующую ей позицию меню (с ценой).
  Future<MenuItem?> findMenuItemByInventoryItemId(String inventoryItemId) async {
    final snap = await AppScope.col('menuItems').where('inventoryItemId', isEqualTo: inventoryItemId).limit(1).get();
    if (snap.docs.isEmpty) return null;
    return MenuItem.fromDoc(snap.docs.first);
  }

  /// Позиции меню, которые продают именно этот продукт: привязаны к нему
  /// напрямую или весь их рецепт — он один. Блюда, где он лишь один из
  /// продуктов (кола в коктейле), сюда не входят.
  Future<List<MenuItem>> menuItemsForStock(String inventoryItemId) async {
    final snap = await AppScope.col('menuItems').get();
    final out = [
      for (final d in snap.docs)
        if (d.data()['archived'] != true) MenuItem.fromDoc(d),
    ].where((m) => m.isComposite
        ? m.components.every((c) => c.inventoryItemId == inventoryItemId)
        : m.inventoryItemId == inventoryItemId);
    return out.toList()..sort((a, b) => a.price.compareTo(b.price));
  }

  /// Меняет остаток и пишет строку в историю движений. Транзакция: два
  /// одновременных изменения с разных устройств складываются.
  Future<void> adjustInventoryQuantity({
    required String itemId,
    required String itemName,
    required InventoryUnit unit,
    required double delta,
    required String type, // receipt | writeoff | correction
    required String employeeName,
    String reason = '',
    double? unitCost,
    DateTime? expiresAt,
    bool averageCost = false,
  }) async {
    final itemRef = AppScope.col('inventoryItems').doc(itemId);
    final moveRef = AppScope.col('inventoryMovements').doc();
    var after = 0.0;
    // SaaS: приход с ценой сразу меняет и цену закупки — на среднюю с тем,
    // что уже лежит (как приход по накладной в кабинете и по фото).
    Map<String, dynamic> newCost(Map<String, dynamic>? data) {
      if (!kSaasMode || !averageCost || unitCost == null || unitCost <= 0 || delta <= 0) return const {};
      final avg = averagedCost(
          have: (data?['quantity'] as num?)?.toDouble() ?? 0,
          oldCost: (data?['costPrice'] as num?)?.toDouble() ?? 0,
          output: delta,
          batchCost: unitCost);
      return {'costPrice': costKop(avg)};
    }

    // Цена до прихода — чтобы вернуть её, если приход отменят.
    Map<String, dynamic> wasCost(Map<String, dynamic>? data) => !kSaasMode || !averageCost || delta <= 0
        ? const {}
        : {'prevCost': (data?['costPrice'] as num?)?.toDouble() ?? 0};
    // SaaS: цена прихода в строке журнала — партия для учёта по FIFO;
    // срок годности партии — «ГГГГ-ММ-ДД» (lib/utils/stock_expiry.dart).
    final costField = <String, dynamic>{
      if (kSaasMode && unitCost != null && unitCost > 0 && delta > 0)
        'unitCost': double.parse(unitCost.toStringAsFixed(4)),
      if (kSaasMode && expiresAt != null && delta > 0) 'expiresAt': ymdOf(expiresAt),
    };
    Future<void> offlineBatch() async {
      // Без связи: атомарное приращение (сервер сложит сам), остаток для
      // журнала — по памяти устройства.
      var have = 0.0;
      Map<String, dynamic>? data;
      try {
        final cached =
            await itemRef.get(const GetOptions(source: Source.cache)).catchError((Object _) => itemRef.get());
        data = cached.data();
        have = (data?['quantity'] as num?)?.toDouble() ?? 0;
      } catch (_) {}
      after = tidy(have + delta);
      final batch = _db.batch()
        ..update(itemRef, {
          'quantity': FieldValue.increment(delta),
          'updatedAt': Timestamp.fromDate(DateTime.now()),
          ...newCost(data),
        })
        ..set(
            moveRef,
            InventoryMovement(
              id: moveRef.id,
              itemId: itemId,
              itemName: itemName,
              unit: unit,
              type: type,
              delta: delta,
              resultingQty: after,
              reason: reason,
              employeeName: employeeName,
              createdAt: DateTime.now(),
            ).toMap()
              ..addAll(costField)
              ..addAll(wasCost(data)));
      unawaited(batch.commit().catchError((Object _) {}));
    }

    if (!NetStatus.online.value) return offlineBatch();
    try {
      await _oneTx(itemRef, moveRef, itemId, itemName, unit, delta, type, employeeName, reason, costField,
          (v) => after = v, newCost, wasCost);
    } on FirebaseException catch (e) {
      // Связь пропала посреди транзакции (SaaS) — записать приращением.
      if (!kSaasMode || e.code != 'unavailable') rethrow;
      NetStatus.reportFailure();
      return offlineBatch();
    }
    try {
      await syncStopList(itemId, after, unit);
    } catch (_) {
      // Стоп-лист — удобство; движение склада уже записано.
    }
  }

  Future<void> _oneTx(
    DocumentReference<Map<String, dynamic>> itemRef,
    DocumentReference<Map<String, dynamic>> moveRef,
    String itemId,
    String itemName,
    InventoryUnit unit,
    double delta,
    String type,
    String employeeName,
    String reason,
    Map<String, dynamic> costField,
    void Function(double) done,
    Map<String, dynamic> Function(Map<String, dynamic>?) newCost,
    Map<String, dynamic> Function(Map<String, dynamic>?) wasCost,
  ) async {
    var after = 0.0;
    await _db.runTransaction((tx) async {
      final snap = await tx.get(itemRef);
      final current = (snap.data()?['quantity'] as num?)?.toDouble() ?? 0;
      final result = tidy(current + delta);
      after = result;
      tx.update(itemRef, {
        'quantity': result,
        'updatedAt': Timestamp.fromDate(DateTime.now()),
        ...newCost(snap.data()),
      });
      tx.set(
        moveRef,
        InventoryMovement(
          id: moveRef.id,
          itemId: itemId,
          itemName: itemName,
          unit: unit,
          type: type,
          delta: delta,
          resultingQty: result,
          reason: reason,
          employeeName: employeeName,
          createdAt: DateTime.now(),
        ).toMap()
          ..addAll(costField)
          ..addAll(wasCost(snap.data())),
      );
    });
    done(after);
  }

  /// Акт разделки (только SaaS): сырьё уходит строкой `processing` с
  /// минусом, выходы приходят строками `processing` с плюсом и своей ценой
  /// (партии FIFO), общий [actId]. Одной пачкой приращений — так же, как
  /// перемещение в кабинете: работает и без связи, две кассы не затирают
  /// остатки друг друга. Цена закупки выхода — средняя со старым остатком.
  Future<String> processStock({
    required InventoryItem raw,
    required double take,
    required ProcessingPlan plan,
    required String employeeName,
  }) async {
    final now = DateTime.now();
    final ts = Timestamp.fromDate(now);
    final batch = _db.batch();
    final actRef = AppScope.col('inventoryMovements').doc();
    final actId = actRef.id;
    final names = plan.outputs.map((o) => o.out.name).join(', ');
    String cut(String s) => s.length > 300 ? s.substring(0, 300) : s;
    batch
      ..update(AppScope.col('inventoryItems').doc(raw.id), {'quantity': FieldValue.increment(-take), 'updatedAt': ts})
      ..set(actRef, {
        'itemId': raw.id,
        'itemName': raw.name,
        'unit': raw.unit.name,
        'type': 'processing',
        'delta': -take,
        'resultingQty': raw.quantity - take,
        'unitCost': raw.costPrice,
        'actId': actId,
        'reason': cut('Разделка: ${raw.name} → $names'),
        'wastePct': plan.wastePct,
        'employeeName': employeeName,
        'createdAt': ts,
      });
    final levels = <String, (double, InventoryUnit)>{raw.id: (raw.quantity - take, raw.unit)};
    final current = {for (final i in await inventoryItemsStream().first) i.id: i};
    for (final p in plan.outputs) {
      final o = p.out;
      var id = o.itemId;
      var resulting = o.qty;
      final it = id == null ? null : current[id];
      if (it != null) {
        final qty = o.unit.convertTo(o.qty, it.unit);
        final wasQ = inPriceUnit(it.quantity < 0 ? 0 : it.quantity, it.unit);
        final addQ = inPriceUnit(qty, it.unit);
        // Цена выхода — за кг, литр или штуку, единица внутри семейства не важна.
        final unitCost = p.unitCost;
        final cost = averagedCost(have: wasQ, oldCost: it.costPrice, output: addQ, batchCost: unitCost);
        resulting = it.quantity + qty;
        batch.update(AppScope.col('inventoryItems').doc(it.id), {
          'quantity': FieldValue.increment(qty),
          'costPrice': costKop(cost),
          'updatedAt': ts
        });
        levels[it.id] = (resulting, it.unit);
        batch.set(AppScope.col('inventoryMovements').doc(), {
          'itemId': it.id,
          'itemName': it.name,
          'unit': it.unit.name,
          'type': 'processing',
          'delta': qty,
          'resultingQty': resulting,
          'unitCost': unitCost,
          'coef': o.coef,
          'actId': actId,
          'reason': cut('Разделка из «${raw.name}»'),
          'employeeName': employeeName,
          'createdAt': ts,
        });
        continue;
      }
      final ref = AppScope.col('inventoryItems').doc();
      id = ref.id;
      batch.set(ref, {
        ...InventoryItem(
                id: id,
                name: o.name.trim(),
                category: raw.category,
                unit: o.unit,
                quantity: o.qty,
                costPrice: p.unitCost,
                note: cut('Выход разделки «${raw.name}»'))
            .toMap(),
        'updatedAt': ts,
      });
      batch.set(AppScope.col('inventoryMovements').doc(), {
        'itemId': id,
        'itemName': o.name.trim(),
        'unit': o.unit.name,
        'type': 'processing',
        'delta': o.qty,
        'resultingQty': o.qty,
        'unitCost': p.unitCost,
        'coef': o.coef,
        'actId': actId,
        'reason': cut('Разделка из «${raw.name}»'),
        'employeeName': employeeName,
        'createdAt': ts,
      });
    }
    if (!NetStatus.online.value) {
      unawaited(batch.commit().catchError((Object _) {}));
      return actId;
    }
    await batch.commit();
    try {
      await syncStopLists(levels);
    } catch (_) {}
    return actId;
  }

  /// Прошлые акты разделки (свежие первыми): сырьё и выходы с долями —
  /// чтобы в следующий раз подставить те же выходы.
  Future<List<ProcessingAct>> processingActs({int limit = 400}) async {
    final snap = await AppScope.col('inventoryMovements').where('type', isEqualTo: 'processing').limit(limit).get();
    final acts = <String, ProcessingAct>{};
    for (final d in snap.docs) {
      final m = d.data();
      final actId = m['actId'] as String?;
      if (actId == null) continue;
      final a = acts.putIfAbsent(actId, () => ProcessingAct(actId));
      final at = (m['createdAt'] as Timestamp?)?.toDate();
      if (at != null && (a.at == null || at.isAfter(a.at!))) a.at = at;
      final row = (
        itemId: (m['itemId'] ?? '') as String,
        name: (m['itemName'] ?? '') as String,
        unit: InventoryUnitX.fromName(m['unit'] as String?),
        delta: ((m['delta'] as num?) ?? 0).toDouble(),
        coef: ((m['coef'] as num?) ?? 1).toDouble(),
      );
      if (row.delta < 0) {
        a.raw = row;
      } else {
        a.outs.add(row);
      }
    }
    final list = acts.values.where((a) => a.raw != null && a.outs.isNotEmpty).toList()
      ..sort((a, b) => (b.at ?? DateTime(0)).compareTo(a.at ?? DateTime(0)));
    return list;
  }

  /// Партии со сроком годности, который кончается в 48 часов (или вышел),
  /// и позиция склада к каждой. Только SaaS; без сроков — пустой список.
  Future<List<(InventoryItem, ExpiringBatch)>> expiringStock({DateTime? now}) async {
    if (!kSaasMode) return const [];
    final t = now ?? (ServerClock.now() ?? DateTime.now());
    final dated = await AppScope.col('inventoryMovements')
        .where('expiresAt', isGreaterThanOrEqualTo: ymdOf(t.subtract(const Duration(days: 45))))
        .limit(300)
        .get();
    final ids = <String>{for (final d in dated.docs) (d.data()['itemId'] ?? '') as String}..remove('');
    if (ids.isEmpty) return const [];
    final items = {for (final i in await inventoryItemsStream().first) i.id: i};
    final moves = <ExpiryMove>[];
    final idList = ids.where(items.containsKey).toList();
    for (var i = 0; i < idList.length; i += 10) {
      final chunk = idList.sublist(i, i + 10 > idList.length ? idList.length : i + 10);
      final snap = await AppScope.col('inventoryMovements').where('itemId', whereIn: chunk).limit(1000).get();
      for (final d in snap.docs) {
        final m = d.data();
        final delta = ((m['delta'] as num?) ?? 0).toDouble();
        final at = (m['createdAt'] as Timestamp?)?.toDate();
        // Отменённый приход в срок годности не считаем (и его отмену — тоже).
        if (delta <= 0 || at == null || m['cancelled'] == true || m['cancelOf'] != null) continue;
        moves.add(
            ExpiryMove(itemId: m['itemId'] as String, delta: delta, createdAt: at, expires: parseYmd(m['expiresAt'])));
      }
    }
    final batches = expiringBatches({for (final i in items.values) i.id: i.quantity}, moves, now: t);
    return [
      for (final b in batches)
        if (items[b.itemId] != null && items[b.itemId]!.active) (items[b.itemId]!, b)
    ];
  }

  /// Несколько движений склада одной транзакцией (продажа, возврат чека):
  /// остатки, строки истории и стоп-лист — за один раз.
  Future<void> adjustInventoryMany(
    List<({InventoryItem item, double delta, String reason})> moves, {
    required String type,
    required String employeeName,
  }) async {
    if (moves.isEmpty) return;
    final now = DateTime.now();
    InventoryMovement move(({InventoryItem item, double delta, String reason}) m, String id, double after) =>
        InventoryMovement(
          id: id,
          itemId: m.item.id,
          itemName: m.item.name,
          unit: m.item.unit,
          type: type,
          delta: m.delta,
          resultingQty: after,
          reason: m.reason,
          employeeName: employeeName,
          createdAt: now,
        );
    Future<void> offlineBatch() async {
      // Без связи: атомарные приращения одной пачкой, остаток для журнала — по памяти.
      final batch = _db.batch();
      for (final m in moves) {
        final itemRef = AppScope.col('inventoryItems').doc(m.item.id);
        final moveRef = AppScope.col('inventoryMovements').doc();
        var have = m.item.quantity;
        try {
          final cached =
              await itemRef.get(const GetOptions(source: Source.cache)).catchError((Object _) => itemRef.get());
          have = (cached.data()?['quantity'] as num?)?.toDouble() ?? have;
        } catch (_) {
          // Нет в памяти — остаток для журнала по последним данным позиции.
        }
        batch
          ..update(itemRef, {'quantity': FieldValue.increment(m.delta), 'updatedAt': Timestamp.fromDate(now)})
          ..set(moveRef, move(m, moveRef.id, tidy(have + m.delta)).toMap());
      }
      unawaited(batch.commit().catchError((Object _) {}));
    }

    if (!NetStatus.online.value) return offlineBatch();
    final levels = <String, (double, InventoryUnit)>{};
    // Связь пропала посреди транзакции (SaaS: своя база копит записи сама) —
    // не терять продажу, а записать приращениями, как без связи.
    try {
      await _manyTx(moves, levels, move, now);
    } on FirebaseException catch (e) {
      if (!kSaasMode || e.code != 'unavailable') rethrow;
      NetStatus.reportFailure();
      return offlineBatch();
    }
    try {
      await syncStopLists(levels);
    } catch (_) {
      // Стоп-лист — удобство; движения склада уже записаны.
    }
  }

  Future<void> _manyTx(
    List<({InventoryItem item, double delta, String reason})> moves,
    Map<String, (double, InventoryUnit)> levels,
    InventoryMovement Function(({InventoryItem item, double delta, String reason}), String, double) move,
    DateTime now,
  ) async {
    await _db.runTransaction((tx) async {
      levels.clear();
      final current = <String, double>{};
      for (final m in moves) {
        if (current.containsKey(m.item.id)) continue;
        final snap = await tx.get(AppScope.col('inventoryItems').doc(m.item.id));
        if (!snap.exists) {
          throw FirebaseException(
              plugin: 'cloud_firestore', code: 'not-found', message: 'Нет позиции склада ${m.item.name}');
        }
        current[m.item.id] = (snap.data()?['quantity'] as num?)?.toDouble() ?? 0;
      }
      for (final m in moves) {
        final after = tidy(current[m.item.id]! + m.delta);
        current[m.item.id] = after;
        levels[m.item.id] = (after, m.item.unit);
        final moveRef = AppScope.col('inventoryMovements').doc();
        tx.set(moveRef, move(m, moveRef.id, after).toMap());
      }
      for (final e in current.entries) {
        tx.update(
            AppScope.col('inventoryItems').doc(e.key), {'quantity': e.value, 'updatedAt': Timestamp.fromDate(now)});
      }
    });
  }

  /// Автостоп-лист: продукта на складе меньше, чем на одну порцию, —
  /// блюдо пропадает из меню кассы и гостя (available = false, помечено
  /// autoStoppedBy). Пришёл приход — снятые так блюда возвращаются. Блюда,
  /// выключенные вручную, не трогаем.
  Future<void> syncStopList(String inventoryItemId, double stock, InventoryUnit unit) =>
      syncStopLists({inventoryItemId: (stock, unit)});

  /// Стоп-лист сразу по нескольким продуктам — меню читается один раз.
  Future<void> syncStopLists(Map<String, (double, InventoryUnit)> levels) async {
    if (levels.isEmpty) return;
    final menu = await AppScope.col('menuItems').get();
    // Заготовки «под заказ» (SaaS): блюдо с соусом зависит от продуктов
    // соуса, а не от остатка самого соуса (его не держат на складе).
    var mto = const <String, InventoryItem>{};
    if (kSaasMode) {
      try {
        final snap = await AppScope.col('inventoryItems').where('madeToOrder', isEqualTo: true).get();
        final found = {for (final d in snap.docs) d.id: InventoryItem.fromDoc(d)}
          ..removeWhere((_, v) => !v.expandsOnSale);
        if (found.isNotEmpty) mto = await withNestedStock(found, _stockByIds);
      } catch (_) {
        // Без заготовок — по прямым продуктам блюда, как раньше.
      }
    }
    // SaaS: пришёл один продукт, а другого всё ещё нет — блюдо остаётся в
    // стоп-листе. Остатки остальных продуктов читаем, только когда нужно.
    Map<String, InventoryItem>? rest;
    Future<String?> stillShort(MenuItem item) async {
      if (!kSaasMode) return null;
      try {
        rest ??= {for (final d in (await AppScope.col('inventoryItems').get()).docs) d.id: InventoryItem.fromDoc(d)};
      } catch (_) {
        return null;
      }
      final all = rest!;
      final share = minSaleShare(item);
      final needs = <String, double>{};
      for (final c in item.linesFor(all)) {
        final it = all[c.inventoryItemId];
        if (it == null) continue;
        final qty = c.weightUnit.convertTo(c.weight, it.unit) * share;
        if (it.expandsOnSale) {
          flattenStock(it.id, qty, all).forEach((id, q) => needs[id] = (needs[id] ?? 0) + q);
        } else {
          needs[it.id] = (needs[it.id] ?? 0) + qty;
        }
      }
      for (final e in needs.entries) {
        final it = all[e.key];
        if (it != null && !levels.containsKey(e.key) && it.quantity < e.value - 1e-6) return e.key;
      }
      return null;
    }

    final batch = _db.batch();
    var changed = false;
    for (final doc in menu.docs) {
      final item = MenuItem.fromDoc(doc);
      // На порцию — с отходом, делением на число порций рецепта и
      // раскрытыми заготовками «под заказ»; весовой товар продают, пока его
      // хоть немного есть, а не пока лежит целый килограмм.
      final share = minSaleShare(item);
      final needs = <String, double>{};
      for (final c in item.perPortion) {
        final made = mto[c.inventoryItemId];
        if (made != null && made.expandsOnSale) {
          flattenStock(made.id, c.weightUnit.convertTo(c.weight, made.unit) * share, mto).forEach((id, q) {
            needs[id] = (needs[id] ?? 0) + q;
          });
        } else {
          final unit = levels[c.inventoryItemId]?.$2 ?? c.weightUnit;
          needs[c.inventoryItemId] =
              (needs[c.inventoryItemId] ?? 0) + c.weightUnit.convertTo(c.weight, unit) * share;
        }
      }
      if (item.bareLink) {
        // Штучный товар без количества. Остаток уже в минусе — прихода по
        // нему не было, снимать блюдо с продажи не из-за чего.
        final now = levels[item.inventoryItemId];
        if (now != null && now.$2 == InventoryUnit.pcs && now.$1 >= 0) needs[item.inventoryItemId] = 1;
      }
      String? short;
      var uses = false;
      for (final e in levels.entries) {
        final need = needs[e.key];
        if (need == null) continue;
        uses = true;
        // Запас на двоичный хвост: из 0,3 л вычли две порции по 0,1 — на третью хватает.
        if (e.value.$1 < need - 1e-6) {
          short = e.key;
          break;
        }
      }
      if (!uses) continue;
      final stoppedBy = (doc.data()['autoStoppedBy'] ?? '').toString();
      // Раньше блюдо снимали по остатку самой заготовки «под заказ» —
      // теперь решают её продукты.
      final ours = levels.containsKey(stoppedBy) || (mto[stoppedBy]?.expandsOnSale ?? false);
      if (short != null && item.available) {
        batch.update(doc.reference, {'available': false, 'autoStoppedBy': short});
        changed = true;
      } else if (short != null && !item.available && ours && stoppedBy != short) {
        batch.update(doc.reference, {'autoStoppedBy': short}); // теперь не хватает другого продукта
        changed = true;
      } else if (short == null && !item.available && ours) {
        final other = await stillShort(item);
        batch.update(doc.reference,
            other == null ? {'available': true, 'autoStoppedBy': FieldValue.delete()} : {'autoStoppedBy': other});
        changed = true;
      }
    }
    if (changed) await batch.commit();
  }

  /// Данные стола без «зависших» чеков: id в activeSessionIds, чей чек уже
  /// закрыт или удалён. Читает чеки в той же транзакции (до записей).
  /// [keep] — чек, который точно открыт (его не перечитываем).
  Future<Map<String, dynamic>> _withoutStaleChecks(Transaction tx, Map<String, dynamic> data, {String? keep}) async {
    final ids = ((data['activeSessionIds'] ?? []) as List).map((e) => e.toString()).toList();
    if (ids.isEmpty) return data;
    final live = <String>[];
    for (final id in ids) {
      if (id == keep) {
        live.add(id);
        continue;
      }
      final snap = await tx.get(AppScope.col('sessions').doc(id));
      if (snap.exists && (snap.data()?['status'] as String?) == 'active') live.add(id);
    }
    if (live.length == ids.length) return data;
    debugPrint('table ${data['name'] ?? ''}: убраны закрытые чеки ${ids.where((i) => !live.contains(i)).join(',')}');
    return {...data, 'activeSessionIds': live, if (live.isEmpty) 'status': 'free'};
  }

  /// То же для посадки по брони (ReservationService.seat).
  Future<Map<String, dynamic>> withoutStaleChecks(Transaction tx, Map<String, dynamic> table) =>
      _withoutStaleChecks(tx, table);

  /// Какие из [ids] — действительно открытые чеки (вне транзакции).
  Future<List<String>> _liveSessionIds(List<String> ids) async {
    final live = <String>[];
    for (final id in ids) {
      try {
        final snap = await AppScope.col('sessions').doc(id).get();
        // Чек и стол пишутся одной транзакцией: если стол на сервере его
        // числит, а чека нет — чек удалён. Без связи судить нельзя — открыт.
        if (snap.exists ? (snap.data()?['status'] as String?) == 'active' : !NetStatus.online.value) live.add(id);
      } catch (_) {
        live.add(id);
      }
    }
    return live;
  }

  /// Самовосстановление зала (SaaS): стол числит за собой чек, который уже
  /// закрыт или удалён, — убрать его, стол освобождается. Бывает после
  /// закрытия счёта без связи или одновременного закрытия на двух кассах.
  /// [tableId] — один стол (кассир открыл «зависший» стол), иначе все.
  /// Только со связью: без неё не отличить «закрыт» от «не дошёл».
  Future<int> repairStaleTables({String? tableId}) async {
    if (!kSaasMode || !NetStatus.online.value) return 0;
    var fixed = 0;
    try {
      final docs = tableId != null
          ? [await AppScope.col('tables').doc(tableId).get()]
          : (await AppScope.col('tables').get()).docs;
      for (final doc in docs) {
        final ids = ((doc.data()?['activeSessionIds'] ?? []) as List).map((e) => e.toString()).toList();
        if (ids.isEmpty) continue;
        final live = await _liveSessionIds(ids);
        if (live.length == ids.length) continue;
        // Перепроверка и запись — одной транзакцией по свежим данным.
        final changed = await _db.runTransaction<bool>((tx) async {
          final snap = await tx.get(doc.reference);
          final data = snap.data();
          if (data == null) return false;
          final clean = await _withoutStaleChecks(tx, data);
          final before = ((data['activeSessionIds'] ?? []) as List).length;
          final after = (clean['activeSessionIds'] as List).length;
          if (after == before) return false;
          tx.update(doc.reference, {
            'activeSessionIds': clean['activeSessionIds'],
            'status': after == 0 ? 'free' : 'occupied',
          });
          return true;
        });
        if (changed) {
          fixed++;
          unawaited(syncTableBusyUntil(doc.id).catchError((Object _) {}));
        }
      }
    } catch (e) {
      debugPrint('repairStaleTables: $e');
    }
    return fixed;
  }

  /// Разовая достройка [TableModel.busyUntil] для столов, занятых до
  /// появления поля, — иначе приложение гостя считало бы их свободными.
  /// Вызывается с кассы при входе, правит только столы с открытым чеком и
  /// пустым полем.
  Future<void> backfillTablesBusyUntil() async {
    try {
      final snap = await AppScope.col('tables').get();
      for (final doc in snap.docs) {
        final data = doc.data();
        final ids = (data['activeSessionIds'] ?? []) as List;
        if (ids.isEmpty) continue;
        if (data['busyUntil'] is Timestamp) continue; // уже заполнено
        await syncTableBusyUntil(doc.id);
      }
    } catch (_) {
      // Нет прав/сети — попробуем при следующем входе.
    }
  }

  /// История движений конкретной позиции, от самого свежего к старому.
  Stream<List<InventoryMovement>> inventoryMovementsStream(String itemId, {int limit = 100}) {
    // orderBy обязателен: без него limit(100) брал первые документы по id,
    // и свежие движения не попадали в список. Индекс (itemId, createdAt DESC)
    // есть в firestore.indexes.json.
    return AppScope.col('inventoryMovements')
        .where('itemId', isEqualTo: itemId)
        .orderBy('createdAt', descending: true)
        .limit(limit)
        .snapshots()
        .map((snap) => snap.docs.map((d) => InventoryMovement.fromDoc(d)).toList());
  }

  // ---------- СКЛАД (РЕВИЗИЯ) ----------
  // Ревизия — отдельный процесс сверки: фиксируем системный остаток
  // каждой активной позиции на момент старта, затем сотрудник вводит
  // фактически посчитанное количество, а по завершении расхождения разом
  // применяются к остаткам и попадают в историю движений с типом 'count'.

  /// Стрим текущей незавершённой ревизии, если она есть — чтобы при
  /// заходе на экран сразу продолжить, а не потерять уже введённые цифры.
  Stream<InventoryCount?> openInventoryCountStream() => _openInventoryCountS.get(
      _k(),
      () => AppScope.col('inventoryCounts')
          .where('status', isEqualTo: 'in_progress')
          .limit(1)
          .snapshots()
          .map((snap) => snap.docs.isEmpty ? null : InventoryCount.fromDoc(snap.docs.first)));

  Future<InventoryCount?> currentOpenInventoryCount() async {
    final snap = await AppScope.col('inventoryCounts').where('status', isEqualTo: 'in_progress').limit(1).get();
    if (snap.docs.isEmpty) return null;
    return InventoryCount.fromDoc(snap.docs.first);
  }

  /// Начинает новую ревизию — снимает текущие остатки всех АКТИВНЫХ
  /// позиций склада как ожидаемые значения. Выключенные позиции и заготовки
  /// «под заказ» (остатка у них не бывает) в пересчёт не попадают.
  /// [where] — только эти позиции ([scope] — как это назвать); [blind] —
  /// вслепую, без остатков.
  /// Ревизия уже идёт (начали на другом устройстве) — вернём её.
  Future<String> startInventoryCount(String employeeName, {bool Function(InventoryItem)? where, List<String> scope = const [], bool blind = false}) async {
    final open = await currentOpenInventoryCount();
    if (open != null) return open.id;
    final itemsSnap = await AppScope.col('inventoryItems').where('active', isEqualTo: true).get();
    // Посуда — после продуктов, отдельной частью списка.
    final entries = [
      for (final d in itemsSnap.docs)
        if (InventoryItem.fromDoc(d) case final i
            when !i.expandsOnSale && (where == null || where(i)))
          InventoryCountEntry.of(i),
    ];
    if (entries.isEmpty) throw StateError('На складе нет позиций для пересчёта');
    // Группировка по категории и алфавиту делает лист пересчёта удобным
    // для похода по подсобке — сотрудник идёт полкой за полкой, а не
    // прыгает по случайному порядку добавления позиций в базу.
    entries.sort((a, b) {
      if (a.ware != b.ware) return a.ware ? 1 : -1;
      final catCmp = a.category.compareTo(b.category);
      return catCmp != 0 ? catCmp : a.name.compareTo(b.name);
    });

    final ref = AppScope.col('inventoryCounts').doc();
    await ref.set(InventoryCount(
      id: ref.id,
      status: 'in_progress',
      startedAt: DateTime.now(),
      startedBy: employeeName,
      entries: entries,
      blind: blind,
      scope: scope,
    ).toMap());
    return ref.id;
  }

  Stream<InventoryCount?> inventoryCountStream(String id) {
    return AppScope.col('inventoryCounts')
        .doc(id)
        .snapshots()
        .map((doc) => doc.exists ? InventoryCount.fromDoc(doc) : null);
  }

  /// Остаток по системе прямо сейчас: с сервера, нет связи — из памяти кассы.
  Future<double?> _systemQty(String itemId) async {
    final ref = AppScope.col('inventoryItems').doc(itemId);
    Map<String, dynamic>? data;
    try {
      if (NetStatus.online.value) {
        data = (await ref.get(const GetOptions(source: Source.server)).timeout(const Duration(seconds: 6))).data();
      }
    } catch (_) {}
    data ??= (await ref.get(const GetOptions(source: Source.cache))).data();
    return (data?['quantity'] as num?)?.toDouble();
  }

  /// Записывает фактически посчитанное количество для одной позиции внутри
  /// текущей ревизии. countedQty == null стирает уже введённое
  /// значение (если сотрудник хочет пересчитать позицию заново).
  ///
  /// Вместе с числом запоминается остаток по системе в этот момент: продажи
  /// после него учтутся при завершении. Момент берём до записи — без связи она
  /// уйдёт позже, и остаток к тому времени был бы другим. [addition] — досчитали
  /// ещё полку к уже посчитанному: момент остаётся первым. [item] — продукт,
  /// которого в списке не было (отсканировали новый).
  Future<void> setInventoryCountValue(String countId, String itemId, double? countedQty,
      {String expr = '', bool addition = false, InventoryItem? item}) async {
    final ref = AppScope.col('inventoryCounts').doc(countId);
    final systemNow = countedQty == null ? null : await _systemQty(itemId);
    await _db.runTransaction((tx) async {
      final doc = await tx.get(ref);
      final data = doc.data();
      if (data == null) return;
      if (data['status'] != 'in_progress') throw StateError('Эту ревизию уже завершили на другом устройстве');
      final entries = [
        for (final e in asList(data['entries'])) InventoryCountEntry.fromMap(Map<String, dynamic>.from(e as Map)),
      ];
      var idx = entries.indexWhere((e) => e.itemId == itemId);
      if (idx < 0) {
        if (item == null || countedQty == null) return;
        entries.add(InventoryCountEntry.of(item));
        idx = entries.length - 1;
      }
      final was = entries[idx];
      entries[idx] = was.copyWith(
        countedQty: countedQty,
        systemAtCount: addition && was.isCounted ? was.systemAtCount : systemNow,
        expr: expr,
        clear: countedQty == null,
      );
      tx.update(ref, {'entries': entries.map((e) => e.toMap()).toList()});
    });
  }

  /// Завершает ревизию: по каждой посчитанной позиции остаток в
  /// справочнике склада приравнивается к фактически введённому количеству,
  /// а расхождение (если оно есть) фиксируется отдельным движением типа
  /// 'count' в истории — так же прозрачно, как приход или списание.
  /// Позиции, которые никто не успел посчитать, остаются без изменений.
  ///
  /// Расхождение — это «посчитали − было по системе в ту же минуту»; всё, что
  /// продали или приняли после, в остатке остаётся.
  ///
  /// Сначала ревизия закрывается, потом частями меняются остатки: часть и
  /// отметка «сделана» — одной записью. Оборвалась связь, выключили кассу —
  /// остальное доделает [resumeInventoryCounts], дважды ничего не применится.
  Future<void> completeInventoryCount(String countId, String employeeName) async {
    // Остатки меняются от чисел сервера: без связи закрыть можно было бы по
    // устаревшей копии.
    if (kSaasMode && !NetStatus.online.value) {
      throw StateError('Провести ревизию можно, когда вернётся интернет. Посчитанное сохранено.');
    }
    final ref = AppScope.col('inventoryCounts').doc(countId);
    final mine = await _db.runTransaction<bool>((tx) async {
      final snap = await tx.get(ref);
      final d = snap.data();
      if (d == null || d['status'] != 'in_progress') return false;
      final entries = [
        for (final e in asList(d['entries'])) InventoryCountEntry.fromMap(Map<String, dynamic>.from(e as Map)),
      ];
      final t = RevisionTotals.of(entries);
      tx.update(ref, {
        'status': 'completed',
        'applied': false,
        'applyParts': 0,
        'closedAt': Timestamp.fromDate(DateTime.now()),
        'closedBy': Pd.who(employeeName),
        'result': {'short': t.short, 'over': t.over, 'counted': t.counted, 'diffs': t.diffs},
      });
      return true;
    });
    if (mine) await _applyInventoryCount(ref);
  }

  /// Ревизии, которые закрыли, но не успели провести по складу.
  Future<void> resumeInventoryCounts() async {
    final snap = await AppScope.col('inventoryCounts').where('applied', isEqualTo: false).limit(5).get();
    for (final d in snap.docs) {
      // applyParts нет — старая ревизия другой версии: её не трогаем.
      if (d.data()['status'] == 'completed' && d.data()['applyParts'] is num) await _applyInventoryCount(d.reference);
    }
  }

  static const _countPart = 100;

  Future<void> _applyInventoryCount(DocumentReference<Map<String, dynamic>> ref) async {
    final data = (await ref.get()).data() ?? const <String, dynamic>{};
    final entries = [
      for (final e in asList(data['entries'])) InventoryCountEntry.fromMap(Map<String, dynamic>.from(e as Map)),
    ].where((e) => e.isCounted).toList();
    final who = '${data['closedBy'] ?? ''}';
    final levels = <String, (double, InventoryUnit)>{};
    for (var part = 0; part * _countPart < entries.length || part == 0; part++) {
      final rows = entries.skip(part * _countPart).take(_countPart).toList();
      final last = (part + 1) * _countPart >= entries.length;
      final now = await Future.wait(rows.map((e) => AppScope.col('inventoryItems').doc(e.itemId).get()));
      await _db.runTransaction<void>((tx) async {
        final d = (await tx.get(ref)).data();
        if (d == null || d['applied'] != false || ((d['applyParts'] as num?) ?? 0) > part) return; // уже сделано
        final at = DateTime.now();
        for (final (i, e) in rows.indexed) {
          final item = now[i].exists ? InventoryItem.fromDoc(now[i]) : null;
          if (item == null) continue; // позицию удалили, пока считали
          final counted =
              inventoryCountFinalQty(counted: e.countedQty!, systemAtCount: e.systemAtCount, currentQty: item.quantity);
          final diff = tidy(counted - item.quantity);
          if (diff.abs() <= 0.0001) continue;
          // Приращением, а не записью числа: продажа, прошедшая в эту же
          // секунду, не потеряется.
          tx.update(now[i].reference, {
            'quantity': FieldValue.increment(diff),
            'updatedAt': Timestamp.fromDate(at),
            for (final z in zoneShrink(item.zones, counted).entries) 'zones.${z.key}': FieldValue.increment(-z.value),
          });
          levels[e.itemId] = (counted, item.unit);
          tx.set(
              AppScope.col('inventoryMovements').doc('cnt_${ref.id}_${e.itemId}'),
              InventoryMovement(
                id: '',
                itemId: e.itemId,
                itemName: e.name,
                unit: e.unit,
                type: 'count',
                delta: diff,
                resultingQty: counted,
                reason: 'Ревизия',
                employeeName: who,
                createdAt: at,
              ).toMap());
        }
        tx.update(ref, {'applyParts': part + 1, if (last) 'applied': true});
      });
    }
    // Нашли продукт — блюдо снова в продаже; кончился — в стоп.
    if (levels.isNotEmpty) unawaited(syncStopLists(levels).catchError((Object _) {}));
  }

  /// Отменяет ревизию без применения введённых цифр к остаткам —
  /// на случай, если пересчёт начали по ошибке или его пришлось прервать.
  Future<void> cancelInventoryCount(String countId, String employeeName) {
    return AppScope.col('inventoryCounts').doc(countId).update({
      'status': 'cancelled',
      'closedAt': Timestamp.fromDate(DateTime.now()),
      'closedBy': Pd.who(employeeName),
    });
  }

  /// Последние завершённые/отменённые ревизии — для истории.
  Future<List<InventoryCount>> recentInventoryCounts({int limit = 20}) async {
    final snap = await AppScope.col('inventoryCounts').orderBy('startedAt', descending: true).limit(limit).get();
    return snap.docs.map((d) => InventoryCount.fromDoc(d)).toList();
  }
}

/// Почему счёт нельзя разделить или объединить.
const kBillIssued = 'По этому счёту уже пробит кассовый чек. Откройте оплату и нажмите «Отменить чек», потом разделите или объедините';

enum _CloseOutcome { closed, alreadyClosed, billChanged }

/// Запись склада: документ, данные, создать (true) или изменить.
typedef _StockWrite = (DocumentReference<Map<String, dynamic>>, Map<String, dynamic>, bool);

/// Движения склада по чеку, готовые к записи, и остатки после них.
class _StockWrites {
  final List<_StockWrite> writes;
  final Map<String, (double, InventoryUnit)> levels;
  const _StockWrites(this.writes, this.levels);

  // Продукт только что удалили — его запись сервер пропустит: чек от этого
  // не должен остаться открытым, а остальные продукты — несписанными.
  void inTx(Transaction tx) {
    for (final (ref, data, create) in writes) {
      if (create) {
        tx.set(ref, data);
      } else {
        tx is LocalTransaction ? tx.updateIfExists(ref, data) : tx.update(ref, data);
      }
    }
  }

  void inBatch(WriteBatch batch) {
    for (final (ref, data, create) in writes) {
      if (create) {
        batch.set(ref, data);
      } else {
        batch is LocalWriteBatch ? batch.updateIfExists(ref, data) : batch.update(ref, data);
      }
    }
  }
}

/// Бросается при попытке открыть чек на столе, где уже открыто
/// максимально допустимое (maxOpenSessions) число чеков.
class TableFullException implements Exception {
  final int maxOpenSessions;
  TableFullException(this.maxOpenSessions);

  @override
  String toString() => maxOpenSessions <= 1
      ? 'Стол уже занят — сеанс уже открыт на другом устройстве'
      : 'На столе уже открыто максимум чеков ($maxOpenSessions) — закройте один из них';
}

class TableOccupiedDeleteException implements Exception {
  @override
  String toString() => 'Нельзя удалить стол с активным чеком — сначала закройте счёт';
}

/// Пересчёт кассы при закрытии смены (см. FirestoreService.closeShift).
class ShiftCashClose {
  /// Сколько должно было быть по учёту.
  final double expected;

  /// Сколько насчитали на самом деле.
  final double counted;

  /// Сколько забрали (инкассация при закрытии).
  final double collect;

  /// Сколько оставили на размен следующей смене.
  final double leave;

  const ShiftCashClose({required this.expected, required this.counted, required this.collect, required this.leave});
}

/// Что нужно Z-отчёту из базы: чеки, возвраты, касса и отмены смены.
class ZReportInput {
  final List<SessionModel> sold;
  final List<SessionModel> refunds;
  final List<CashOp> ops;
  final int voidsCount;
  final double voidsTotal;
  const ZReportInput(
      {required this.sold, required this.refunds, required this.ops, this.voidsCount = 0, this.voidsTotal = 0});
}

/// Касса не получила с сервера секрет PIN заведения — PIN, заданные в
/// кабинете, проверить нельзя. Это не «неверный PIN».
class PinKeyMissingException implements Exception {
  final String? reason;
  PinKeyMissingException(this.reason);
  @override
  String toString() => 'Касса ещё не получила ключ PIN-кодов с сервера'
      '${reason == null || reason!.isEmpty ? '' : ' ($reason)'}. Проверьте интернет и попробуйте снова';
}

/// Варианты одного штрихкода: как есть, GTIN-14 с нулями впереди и без
/// ведущих нулей (EAN-13/EAN-8). Пробелы и не-цифры у цифрового кода убраны.
List<String> gtinVariants(String raw) {
  final t = raw.trim();
  if (t.isEmpty) return const [];
  final digits = t.replaceAll(RegExp(r'\s'), '');
  if (!RegExp(r'^\d{8,14}$').hasMatch(digits)) return [t];
  final core = digits.replaceFirst(RegExp(r'^0+'), '');
  final out = <String>{t, digits, core, core.padLeft(13, '0'), core.padLeft(14, '0')};
  if (core.length <= 8) out.add(core.padLeft(8, '0'));
  return out.where((v) => v.isNotEmpty).toList();
}
