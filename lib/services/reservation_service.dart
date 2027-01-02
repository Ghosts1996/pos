import 'package:cloud_firestore/cloud_firestore.dart';
import '../build_info.dart';
import 'app_scope.dart';
import '../utils/happy_price.dart';
import '../utils/hourly.dart';
import '../utils/kitchen_mode.dart';
import '../utils/service_charge.dart';
import '../utils/shared_stream.dart';
import '../models/reservation_model.dart';
import '../models/venue_models.dart';
import 'venue_service.dart';
import 'firestore_service.dart';
import 'printer_service.dart';
import '../models/session_model.dart';
import '../models/table_model.dart';
import 'pii_gateway_service.dart';
import 'people_directory.dart';
import '../data/app_db.dart';

/// Работа с бронями. Один и тот же сервис используется и на кассе
/// (подтверждение/посадка), и в приложении гостя (создание/отмена своей
/// брони). Всё в реальном времени через snapshots().
class ReservationService {
  final _db = AppDb.instance;

  CollectionReference<Map<String, dynamic>> get _col => AppScope.col('reservations');

  // ---------- ЧТЕНИЕ ----------

  /// Брони на конкретный день (для экрана хостес на POS).
  static final _dayS = SharedStreams<List<ReservationModel>>();

  Stream<List<ReservationModel>> dayStream(DateTime day) {
    final from = DateTime(day.year, day.month, day.day);
    final to = from.add(const Duration(days: 1));
    // Общая подписка на день (см. SharedStreams): экран броней берёт её в
    // build и не переподписывается на каждую перерисовку.
    return _dayS.get('${AppScope.tenantId ?? '-'}|${from.toIso8601String()}', () => _dayQuery(from, to));
  }

  Stream<List<ReservationModel>> _dayQuery(DateTime from, DateTime to) {
    return _col
        .where('startTime', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .where('startTime', isLessThan: Timestamp.fromDate(to))
        .orderBy('startTime')
        .snapshots()
        .map((s) => s.docs.map(ReservationModel.fromDoc).toList());
  }

  /// Активные брони на ближайшие [hours] часов — для баннера «скоро придут»
  /// и для ИИ-агента «Хостес».
  Stream<List<ReservationModel>> upcomingStream({int hours = 12}) {
    final now = DateTime.now().subtract(const Duration(minutes: 30));
    final to = now.add(Duration(hours: hours));
    return _col
        .where('startTime', isGreaterThanOrEqualTo: Timestamp.fromDate(now))
        .where('startTime', isLessThan: Timestamp.fromDate(to))
        .orderBy('startTime')
        .snapshots()
        .map((s) => s.docs
            .map(ReservationModel.fromDoc)
            .where((r) =>
                r.status != ReservationStatus.cancelled &&
                r.status != ReservationStatus.noShow)
            .toList());
  }

  static final _nextS = SharedStreams<List<ReservationModel>>();

  /// Ближайшие активные брони от текущего момента (по дате и времени) —
  /// экран броней показывает их, когда на выбранный день броней нет.
  Stream<List<ReservationModel>> nextStream({int count = 4}) =>
      _nextS.get('${AppScope.tenantId ?? '-'}|next$count', () {
        final from = DateTime.now().subtract(const Duration(minutes: 30));
        return _col
            .where('startTime', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
            .orderBy('startTime')
            .limit(40)
            .snapshots()
            .map((s) => s.docs
                .map(ReservationModel.fromDoc)
                .where((r) => r.status != ReservationStatus.cancelled && r.status != ReservationStatus.noShow)
                .take(count)
                .toList());
      });

  /// Отменённые брони и неявки за две недели, по которым гость внёс
  /// предоплату, а вернуть её или оставить ещё не решили. Гость отменяет бронь
  /// и сам, из приложения, — касса не должна об этом молчать.
  Stream<List<ReservationModel>> prepayWaiting() => _col.where('prepaidTotal', isGreaterThan: 0).snapshots().map((s) {
        final from = DateTime.now().subtract(const Duration(days: 14));
        return s.docs.map(ReservationModel.fromDoc).where((r) => r.prepayWaits && r.startTime.isAfter(from)).toList()
          ..sort((a, b) => a.startTime.compareTo(b.startTime));
      });

  /// Брони конкретного гостя (клиентское приложение).
  static final _clientS = SharedStreams<List<ReservationModel>>();

  Stream<List<ReservationModel>> clientStream(String clientUid) => _clientS.get(
      '${AppScope.tenantId ?? '-'}|$clientUid',
      () => _col
          .where('clientUid', isEqualTo: clientUid)
          .orderBy('startTime', descending: true)
          .limit(50)
          .snapshots()
          .map((s) => s.docs.map(ReservationModel.fromDoc).toList()));

  Stream<ReservationModel?> reservationStream(String id) => _col
      .doc(id)
      .snapshots()
      .map((d) => d.exists ? ReservationModel.fromDoc(d) : null);

  // ---------- ДОСТУПНОСТЬ СЛОТОВ ----------

  /// Снимок занятости зала — один на все слоты дня.
  ///
  /// Считается и на кассе, и в приложении гостя, а гостю sessions и
  /// reservations читать нельзя (чужие счета и контакты). Поэтому источники
  /// обезличенные:
  ///   • `tables.busyUntil` — до какого момента стол занят
  ///     (FirestoreService.syncTableBusyUntil);
  ///   • `reservationSlots` — зеркало броней без персональных данных
  ///     ([_writeSlot]).
  Future<_HallSnapshot> _loadHall(DateTime around, {String exceptId = ''}) async {
    final dayFrom = around.subtract(const Duration(hours: 14));
    final dayTo = around.add(const Duration(hours: 26));

    final results = await Future.wait([
      AppScope.col('tables').get(),
      _slots
          .where('startTime', isGreaterThanOrEqualTo: Timestamp.fromDate(dayFrom))
          .where('startTime', isLessThan: Timestamp.fromDate(dayTo))
          .get(),
    ]);

    final tables = results[0].docs.map(TableModel.fromDoc).where((t) => !t.isTakeaway).toList();

    // Брони без назначенного стола тоже остаются в снимке: стол им ещё не
    // выбран, но зал они занимают, и в сводке для гостя их надо посчитать.
    // Расчёт занятости конкретных столов сам отбрасывает их по tableId.
    final reservations =
        results[1].docs.where((d) => d.id != exceptId).map(_ReservedSlot.fromDoc).where((r) => r.active).toList();

    // До какого момента стол занят живым гостем: планируемый конец плюс
    // 20 минут на уборку. Просроченный сеанс держит стол ещё час.
    final now = DateTime.now();
    final busyUntil = <String, DateTime>{};
    for (final t in tables) {
      final end = t.busyUntil;
      if (end == null) continue;
      var until = end.isBefore(now) ? now.add(const Duration(hours: 1)) : end;
      until = until.add(const Duration(minutes: 20));
      busyUntil[t.id] = until;
    }

    return _HallSnapshot(tables: tables, reservations: reservations, busyUntil: busyUntil);
  }

  /// Зеркало броней без персональных данных — единственный источник
  /// занятости столов бронями, доступный гостевому приложению.
  CollectionReference<Map<String, dynamic>> get _slots =>
      AppScope.col('reservationSlots');

  /// Создаёт/обновляет запись в зеркале. Вызывается при каждом изменении
  /// брони, которое влияет на занятость стола: создание, подтверждение,
  /// отмена, неявка, перенос времени, смена стола.
  ///
  /// В документ кладутся ТОЛЬКО обезличенные поля: стол, интервал, признак
  /// «занимает стол» и uid владельца (нужен правилам, чтобы гость не мог
  /// переписать чужую бронь). Ни имени, ни телефона, ни комментария.
  Future<void> _writeSlot({
    required String reservationId,
    required String tableId,
    required DateTime startTime,
    required int durationMinutes,
    required bool active,
    required String clientUid,
  }) async {
    try {
      await _slots.doc(reservationId).set({
        'tableId': tableId,
        'clientUid': clientUid,
        'startTime': Timestamp.fromDate(startTime),
        'endTime':
            Timestamp.fromDate(startTime.add(Duration(minutes: durationMinutes))),
        'active': active,
      }, SetOptions(merge: true));
    } catch (_) {
      // Зеркало вторично: если запись не прошла, сама бронь всё равно
      // создана и видна персоналу на POS.
    }
  }

  /// Снять блокировку стола в зеркале (отмена/неявка).
  Future<void> _releaseSlot(String reservationId) async {
    try {
      await _slots.doc(reservationId).set({'active': false}, SetOptions(merge: true));
    } catch (_) {}
  }

  /// Занятые интервалы столов на конкретный день — обезличенно, из
  /// зеркала [reservationSlots]. Используется гостевым приложением, где
  /// читать сами брони (с именами и телефонами) нельзя.
  Future<List<({String tableId, DateTime start, DateTime end})>> dayBusySlots(
      DateTime day) async {
    final from = DateTime(day.year, day.month, day.day);
    final to = from.add(const Duration(days: 1));
    final snap = await _slots
        .where('startTime', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .where('startTime', isLessThan: Timestamp.fromDate(to))
        .get();
    return snap.docs
        .map(_ReservedSlot.fromDoc)
        .where((s) => s.active && s.tableId.isNotEmpty)
        .map((s) => (tableId: s.tableId, start: s.startTime, end: s.endTime))
        .toList();
  }

  /// Достроить зеркало, если его ещё нет: разовая миграция для заведений,
  /// которые обновились с версии без `reservationSlots`. Без неё уже
  /// созданные будущие брони не держали бы стол в гостевом приложении.
  ///
  /// Дёшево и самовосстанавливаемо: читаем ближайшую будущую бронь и
  /// проверяем, есть ли для неё запись в зеркале. Есть — ничего не делаем.
  /// Вызывается с POS при входе сотрудника (у гостя нет прав читать чужие
  /// брони, поэтому там метод молча ничего не сделает).
  Future<void> ensureSlotMirror() async {
    try {
      final snap = await _col
          .where('startTime', isGreaterThanOrEqualTo: Timestamp.fromDate(DateTime.now()))
          .orderBy('startTime')
          .limit(1)
          .get();
      if (snap.docs.isEmpty) return; // будущих броней нет — нечего зеркалить
      final mirrored = await _slots.doc(snap.docs.first.id).get();
      if (mirrored.exists) return; // зеркало уже построено
      await rebuildSlotMirror();
    } catch (_) {
      // Нет прав (не POS) или нет сети — попробуем при следующем входе.
    }
  }

  /// Перестроить зеркало по существующим броням — разовая миграция для
  /// заведений, которые обновились с версии без `reservationSlots`.
  /// Запускается с POS (у гостя нет прав читать чужие брони).
  Future<int> rebuildSlotMirror() async {
    final from = DateTime.now().subtract(const Duration(days: 1));
    final snap = await _col
        .where('startTime', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .get();
    var count = 0;
    for (final doc in snap.docs) {
      final r = ReservationModel.fromDoc(doc);
      await _writeSlot(
        reservationId: r.id,
        tableId: r.tableId,
        startTime: r.startTime,
        durationMinutes: r.durationMinutes,
        active: r.status.blocksTable,
        clientUid: r.clientUid,
      );
      count++;
    }
    return count;
  }

  /// Свободные столы на интервал по уже загруженному снимку — без сети.
  List<TableModel> _freeIn(
    _HallSnapshot hall, {
    required DateTime start,
    required int durationMinutes,
    required int guestsCount,
  }) {
    final end = start.add(Duration(minutes: durationMinutes));

    final busyByReservation = hall.reservations
        .where((r) => r.overlaps(start, end) && r.tableId.isNotEmpty)
        .map((r) => r.tableId)
        .toSet();

    final free = hall.tables.where((t) {
      if (t.seats < guestsCount) return false;
      if (busyByReservation.contains(t.id)) return false;

      final occupiedUntil = hall.busyUntil[t.id];
      if (occupiedUntil != null && start.isBefore(occupiedUntil)) return false;

      return true;
    }).toList();

    // Сначала столы, которые точно будут свободны, и только потом те, чей
    // сеанс кончается незадолго до брони: их часто продлевают, и сажать
    // туда бронь стоит лишь когда других столов не осталось. Внутри каждой
    // группы — по возрастанию мест, чтобы не отдавать компании из двоих
    // человек стол на восьмерых.
    int risk(TableModel t) {
      final freeAt = hall.busyUntil[t.id];
      if (freeAt == null) return 0;
      return start.difference(freeAt) < extensionRisk ? 1 : 0;
    }

    free.sort((a, b) {
      final byRisk = risk(a).compareTo(risk(b));
      return byRisk != 0 ? byRisk : a.seats.compareTo(b.seats);
    });
    return free;
  }

  /// Занятость на интервал — только числа: свободные столы, брони на это
  /// время, занятые сейчас. Отдельно столы «впритык» — чей сеанс кончается
  /// незадолго до брони: гости часто берут перезабивку и остаются.
  Future<SlotStats> slotStats({
    required DateTime start,
    int durationMinutes = 90,
    int guestsCount = 2,
  }) async {
    final hall = await _loadHall(start);
    final end = start.add(Duration(minutes: durationMinutes));

    final overlapping =
        hall.reservations.where((r) => r.overlaps(start, end)).toList();
    final booked = overlapping
        .where((r) => r.tableId.isNotEmpty)
        .map((r) => r.tableId)
        .toSet();

    var free = 0;
    var risky = 0;
    var occupiedNow = 0;

    for (final t in hall.tables) {
      // «Сидят сейчас» — это открытые чеки стола, а не плановое время
      // окончания: у просроченного сеанса busyUntil уже в прошлом, но
      // гости-то за столом остались.
      if (t.activeSessionIds.isNotEmpty) occupiedNow++;

      if (t.seats < guestsCount) continue;
      if (booked.contains(t.id)) continue;

      // freeAt — момент, когда стол реально освободится: плановый конец
      // сеанса плюс уборка, а для просроченного сеанса — час от текущего
      // момента. Ровно то же значение использует подбор свободных столов,
      // иначе сводка и карта зала расходились бы между собой.
      final freeAt = hall.busyUntil[t.id];
      if (freeAt != null && start.isBefore(freeAt)) continue; // занят

      // Сеанс кончается меньше чем за час до брони — возможна перезабивка.
      if (freeAt != null && start.difference(freeAt) < extensionRisk) {
        risky++;
      } else {
        free++;
      }
    }

    return SlotStats(
      tablesTotal: hall.tables.length,
      freeTables: free,
      riskyTables: risky,
      bookingsAtTime: overlapping.length,
      occupiedNow: occupiedNow,
    );
  }

  /// Насколько близко к брони может кончиться чужой сеанс, чтобы стол
  /// считался «впритык». Час — типичная перезабивка плюс уборка.
  static const extensionRisk = Duration(hours: 1);

  /// Столы, свободные на интервал [start] + [durationMinutes].
  Future<List<TableModel>> availableTables({
    String exceptId = '',
    required DateTime start,
    int durationMinutes = 90,
    int guestsCount = 2,
  }) async {
    final hall = await _loadHall(start, exceptId: exceptId);
    return _freeIn(hall,
        start: start, durationMinutes: durationMinutes, guestsCount: guestsCount);
  }

  /// Доступное время на день с шагом [stepMinutes] по часам работы из
  /// профиля заведения («16:00-02:00», закрытие после полуночи
  /// поддерживается; пустая строка — выходной). Ближайший слот — не раньше
  /// чем через 30 минут.
  Future<List<DateTime>> availableSlots({
    required DateTime day,
    int durationMinutes = 90,
    int guestsCount = 2,
    int stepMinutes = 30,
  }) async {
    final profile = await VenueService.instance.load();
    final window = _workingWindow(profile, day);
    if (window == null) return const []; // выходной

    final hall = await _loadHall(window.open);

    final result = <DateTime>[];
    // Буфер на подготовку стола перед посадкой. Был 30 минут — из-за него
    // при открытии брони, скажем, в 16:11 при работе с 16:00 первый
    // доступный слот получался только в 17:00, хотя заведение уже открыто.
    // 15 минут — тот же запас, но ближе к реальному открытию.
    final earliest = DateTime.now().add(const Duration(minutes: 15));
    var cursor = window.open;

    // Бронь должна успеть закончиться до закрытия — иначе гостя выгонят
    // на середине сеанса.
    final lastStart = window.close.subtract(Duration(minutes: durationMinutes));

    while (!cursor.isAfter(lastStart)) {
      if (cursor.isAfter(earliest)) {
        final free = _freeIn(hall,
            start: cursor, durationMinutes: durationMinutes, guestsCount: guestsCount);
        if (free.isNotEmpty) result.add(cursor);
      }
      cursor = cursor.add(Duration(minutes: stepMinutes));
    }
    return result;
  }

  /// Окно работы на конкретный день: разбирает «16:00-02:00» в две даты.
  /// Время закрытия меньше времени открытия означает следующие сутки.
  ({DateTime open, DateTime close})? _workingWindow(VenueProfile profile, DateTime day) {
    final raw = profile.workingHours[day.weekday]?.trim() ?? '';
    if (raw.isEmpty) return null;

    final match = RegExp(r'(\d{1,2})[:.](\d{2})\s*[-–—]\s*(\d{1,2})[:.](\d{2})').firstMatch(raw);
    if (match == null) return null;

    final openH = int.parse(match.group(1)!);
    final openM = int.parse(match.group(2)!);
    final closeH = int.parse(match.group(3)!);
    final closeM = int.parse(match.group(4)!);

    final open = DateTime(day.year, day.month, day.day, openH, openM);
    var close = DateTime(day.year, day.month, day.day, closeH, closeM);
    if (!close.isAfter(open)) close = close.add(const Duration(days: 1));

    return (open: open, close: close);
  }

  /// Рабочий день «сейчас» для брони: после полуночи, пока ещё идёт ночная
  /// смена вчерашнего дня (16:00–02:00), — вчерашний день (на его ночь ещё
  /// можно забронировать), иначе сегодняшний. Только дата, без времени.
  Future<DateTime> currentWorkDay() async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = DateTime(now.year, now.month, now.day - 1);
    final profile = await VenueService.instance.load();
    final window = _workingWindow(profile, yesterday);
    // 15 минут на подготовку стола + хотя бы полчаса брони.
    if (window != null && now.add(const Duration(minutes: 45)).isBefore(window.close)) return yesterday;
    return today;
  }

  /// Работает ли заведение в это время — проверка перед созданием брони.
  Future<bool> isOpenAt(DateTime moment) async {
    final profile = await VenueService.instance.load();
    // Ночное время относится к предыдущему дню: 01:30 — это ещё смена,
    // начавшаяся накануне.
    for (final day in [moment, moment.subtract(const Duration(days: 1))]) {
      final window = _workingWindow(profile, day);
      if (window == null) continue;
      if (!moment.isBefore(window.open) && moment.isBefore(window.close)) return true;
    }
    return false;
  }

  // ---------- СОЗДАНИЕ / ИЗМЕНЕНИЕ ----------

  /// Номер похож на настоящий: от 10 до 15 цифр (российский или
  /// иностранный). Строже, только российский, проверяют формы гостя.
  static bool phoneLooksValid(String phone) {
    final digits = phone.replaceAll(RegExp(r'\D'), '');
    return digits.length >= 10 && digits.length <= 15;
  }

  /// Создать бронь. Если [tableId] не задан — стол подбирается автоматически
  /// из свободных на это время (самый компактный подходящий).
  ///
  /// Без номера телефона бронь не создаётся — ни гостем, ни кассой, ни
  /// ИИ-помощником: по номеру заведение подтверждает бронь и ищет
  /// опаздывающего гостя. Для гостя то же проверяют правила базы.
  Future<String> create(ReservationModel r, {bool autoAssignTable = true}) async {
    var reservation = r;

    if (!phoneLooksValid(reservation.phone)) throw ReservationPhoneException();

    // Защита от брони «в прошлое»: такие записи появлялись, если экран
    // держали открытым и время успевало пройти.
    if (reservation.startTime.isBefore(DateTime.now().add(const Duration(minutes: 5)))) {
      throw ReservationTimeException('Это время уже прошло — выберите другое.');
    }
    // Банкет может идти и вне обычных часов (закрытое мероприятие), и
    // гостей у него больше, чем мест за одним столом: стол — «главный».
    final banquet = reservation.isBanquet;
    if (!banquet && !await isOpenAt(reservation.startTime)) {
      throw ReservationTimeException('В это время заведение закрыто.');
    }

    if (autoAssignTable && reservation.tableId.isEmpty && !banquet) {
      final free = await availableTables(
        start: reservation.startTime,
        durationMinutes: reservation.durationMinutes,
        guestsCount: reservation.guestsCount,
      );
      if (free.isEmpty) {
        throw NoTablesAvailableException(reservation.startTime);
      }
      reservation = reservation.copyWith(tableId: free.first.id, tableName: free.first.name);
    } else if (reservation.tableId.isNotEmpty) {
      // Стол выбран вручную — на карте (гостем в приложении или сотрудником
      // на POS). Карта могла устареть, пока человек её листал, поэтому
      // перепроверяем прямо перед записью — иначе два гостя могут выбрать
      // один и тот же стол на одно время.
      final free = await availableTables(
        start: reservation.startTime,
        durationMinutes: reservation.durationMinutes,
        guestsCount: banquet ? 1 : reservation.guestsCount,
      );
      if (!free.any((t) => t.id == reservation.tableId)) {
        throw NoTablesAvailableException(reservation.startTime);
      }
    }

    final ref = _col.doc();
    // Имя и телефон гостя — сначала в базу в РФ, затем в Firestore (152-ФЗ).
    await PiiGatewayService().recordContact(
        kind: 'reservation', id: ref.id, name: reservation.guestName, phone: reservation.phone);
    // Записанное на сервере — сразу и в копию на устройстве.
    People.instance.remember('reservation', ref.id, name: reservation.guestName, phone: reservation.phone);
    try {
      await ref.set(reservation.toMap());
    } on FirebaseException catch (e) {
      // Другой гость нажал «Забронировать» на миг раньше (booking-clash.js).
      if (e.code == 'table-busy') throw NoTablesAvailableException(reservation.startTime);
      rethrow;
    }
    await _writeSlot(
      reservationId: ref.id,
      tableId: reservation.tableId,
      startTime: reservation.startTime,
      durationMinutes: reservation.durationMinutes,
      active: reservation.status.blocksTable,
      clientUid: reservation.clientUid,
    );
    return ref.id;
  }

  /// Изменить банкет (SaaS): гости, время, длительность, стол, меню,
  /// сумма предоплаты, пожелания. Стол перепроверяем, если сменилось время
  /// или стол. Имя и телефон — как при создании (справочник ПДн).
  Future<void> updateBanquet(ReservationModel r) async {
    if (r.tableId.isNotEmpty) {
      final free = await availableTables(start: r.startTime, durationMinutes: r.durationMinutes, guestsCount: 1);
      final slot = await _slots.doc(r.id).get();
      final sameTable = (slot.data()?['tableId'] ?? '') == r.tableId;
      final sameStart = (slot.data()?['startTime'] as Timestamp?)?.toDate() == r.startTime;
      final sameEnd = (slot.data()?['endTime'] as Timestamp?)?.toDate() ==
          r.startTime.add(Duration(minutes: r.durationMinutes));
      // Свою же бронь availableTables считает занятой — пропускаем, если
      // ни стол, ни время не менялись.
      if (!(sameTable && sameStart && sameEnd) && !free.any((t) => t.id == r.tableId)) {
        final others = await _col
            .where('tableId', isEqualTo: r.tableId)
            .where('status', whereIn: const ['new', 'confirmed'])
            .get();
        final end = r.startTime.add(Duration(minutes: r.durationMinutes));
        final clash = others.docs
            .where((d) => d.id != r.id)
            .map(ReservationModel.fromDoc)
            .any((o) => o.overlaps(r.startTime, end));
        if (clash) throw NoTablesAvailableException(r.startTime);
      }
    }
    await PiiGatewayService().recordContact(kind: 'reservation', id: r.id, name: r.guestName, phone: r.phone);
    People.instance.remember('reservation', r.id, name: r.guestName, phone: r.phone);
    await _col.doc(r.id).update({
      if (Pd.mirror) 'guestName': r.guestName,
      if (Pd.mirror) 'phone': r.phone,
      'guestsCount': r.guestsCount,
      'tableId': r.tableId,
      'tableName': r.tableName,
      'startTime': Timestamp.fromDate(r.startTime),
      'durationMinutes': r.durationMinutes,
      'comment': r.comment,
      'preOrder': r.preOrder.map((e) => e.toMap()).toList(),
      'kind': 'banquet',
      'banquetPrepay': r.banquetPrepay,
    });
    await _writeSlot(
      reservationId: r.id,
      tableId: r.tableId,
      startTime: r.startTime,
      durationMinutes: r.durationMinutes,
      active: r.status.blocksTable,
      clientUid: r.clientUid,
    );
  }

  Future<void> confirm(String id, String employeeName) => _col.doc(id).update({
        'status': ReservationStatus.confirmed.code,
        'confirmedAt': Timestamp.fromDate(DateTime.now()),
        'handledBy': Pd.who(employeeName),
      });

  /// Гость ответил на напоминание за 20 минут.
  ///
  /// «Приду» — только отметка: бронь остаётся как была, но хостес видит,
  /// что стол точно понадобится. «Не приду» — обычная отмена, стол
  /// освобождается сразу, а не через час ожидания.
  Future<void> guestConfirm(String id) =>
      AppScope.col('reservations').doc(id).update({'guestConfirmed': true});

  Future<void> cancel(String id, {String by = ''}) async {
    await _col.doc(id).update({
      'status': ReservationStatus.cancelled.code,
      'handledBy': Pd.who(by),
    });
    // Стол освобождается сразу — иначе отменённая бронь продолжала бы
    // держать слот в сетке доступности до конца своего интервала.
    await _releaseSlot(id);
  }

  Future<void> markNoShow(String id, String employeeName) async {
    await _col.doc(id).update({
      'status': ReservationStatus.noShow.code,
      'handledBy': Pd.who(employeeName),
    });
    await _releaseSlot(id);
  }

  Future<void> assignTable(String id, TableModel table) async {
    await _col.doc(id).update({
      'tableId': table.id,
      'tableName': table.name,
    });
    await _slots.doc(id).set({'tableId': table.id}, SetOptions(merge: true));
  }

  /// Перенести или поправить бронь: время, гостей, стол, комментарий. Стол на
  /// новое время занят или мал — подбираем другой. Возвращает бронь, какой она
  /// стала.
  Future<ReservationModel> change(ReservationModel r) async {
    final was = ReservationModel.fromDoc(await _col.doc(r.id).get());
    if (!was.status.blocksTable) throw ReservationTimeException('Эту бронь уже закрыли — перенести её нельзя.');
    final moved = was.startTime != r.startTime;
    if (moved) {
      if (r.startTime.isBefore(DateTime.now())) throw ReservationTimeException('Это время уже прошло — выберите другое.');
      if (!await isOpenAt(r.startTime)) throw ReservationTimeException('В это время заведение закрыто.');
    }
    var next = r;
    if (moved || was.tableId != r.tableId || r.guestsCount > was.guestsCount) {
      // Свою же бронь помехой не считаем (exceptId).
      Future<List<TableModel>> free(int guests) =>
          availableTables(start: r.startTime, durationMinutes: r.durationMinutes, guestsCount: guests, exceptId: r.id);
      final fits = await free(r.guestsCount);
      if (!fits.any((t) => t.id == r.tableId)) {
        // Стол выбрали сами — не подменяем молча, а говорим, что он занят.
        if (r.tableId.isNotEmpty && r.tableId != was.tableId) {
          throw ReservationTimeException('Стол «${r.tableName}» на это время занят или мал — выберите другой.');
        }
        if (fits.isNotEmpty) {
          next = r.copyWith(tableId: fits.first.id, tableName: fits.first.name);
        } else if (!(await free(1)).any((t) => t.id == r.tableId)) {
          throw NoTablesAvailableException(r.startTime);
        }
        // Больше столов нет, а свой свободен — остаёмся: стулья приставят.
      }
    }
    await _col.doc(r.id).update({
      'startTime': Timestamp.fromDate(next.startTime),
      'guestsCount': next.guestsCount,
      'tableId': next.tableId,
      'tableName': next.tableName,
      'comment': next.comment,
      // Гость обещал прийти к прежнему времени — о новом его ещё спросят.
      if (moved) 'guestConfirmed': false,
    });
    await _writeSlot(
      reservationId: r.id,
      tableId: next.tableId,
      startTime: next.startTime,
      durationMinutes: next.durationMinutes,
      active: true,
      clientUid: next.clientUid,
    );
    return next;
  }

  Future<void> setAiNote(String id, String note) => _col.doc(id).update({'aiNote': note});

  // ---------- ПОСАДКА ГОСТЯ ----------

  /// Посадить гостя по брони: открывает чек за столом брони, переносит
  /// предзаказ в чек и связывает бронь с сессией. Всё одной транзакцией,
  /// чтобы два администратора не открыли по брони два чека.
  ///
  /// Возвращает id созданного чека.
  Future<String> seat({
    required ReservationModel reservation,
    required String employeeName,
    String employeeId = '',
  }) async {
    if (reservation.tableId.isEmpty) {
      throw StateError('У брони не назначен стол — назначьте стол перед посадкой.');
    }

    final tableRef = AppScope.col('tables').doc(reservation.tableId);
    final sessionRef = AppScope.col('sessions').doc();
    final resRef = _col.doc(reservation.id);
    final now = DateTime.now();
    // Предзаказ пишет приложение гостя — в чек он идёт по ценам меню.
    // Меню банкета собирает персонал и оно уже оплачено — переносим как есть
    // (стоп-лист в день посадки его не урезает); весовые от гостя — нет.
    final banquet = reservation.kind == 'banquet';
    final preOrder = await FirestoreService()
        .menuPricedItems(reservation.preOrder, skipWeighed: kSaasMode && !banquet, skipUnavailable: false, happyAt: banquet ? null : HappyPrices.clock());

    await _db.runTransaction((tx) async {
      final freshRes = await tx.get(resRef);
      final resData = freshRes.data() ?? <String, dynamic>{};
      if ((resData['sessionId'] as String? ?? '').isNotEmpty) {
        throw StateError('По этой брони уже открыт чек.');
      }

      final freshTable = await tx.get(tableRef);
      var data = freshTable.data();
      if (data == null) throw StateError('Стол брони удалён из карты зала.');
      // Стол «помнит» закрытый чек — гостей это задерживать не должно.
      if (kSaasMode) data = await FirestoreService().withoutStaleChecks(tx, data);

      final ids = ((data['activeSessionIds'] ?? []) as List).map((e) => e.toString()).toList();
      final maxOpen = (data['maxOpenSessions'] as num?)?.toInt() ?? 2;
      if (ids.length >= maxOpen) {
        throw StateError('На столе уже максимум открытых чеков — выберите другой стол.');
      }

      final session = SessionModel(
        id: sessionRef.id,
        tableId: reservation.tableId,
        tableName: data['name'] ?? reservation.tableName,
        employeeName: employeeName,
        // Выручка в зарплате считается по id: по одному имени тёзки и
        // переименованные сотрудники теряли продажи с броней.
        employeeId: employeeId,
        guestTag: reservation.guestName,
        startTime: now,
        plannedEnd: now.add(Duration(minutes: reservation.durationMinutes)),
        orderItems: preOrder,
        // Сколько пришло — известно из брони: от этого зависят процент за
        // обслуживание и выручка на гостя.
        guests: kSaasMode ? reservation.guestsCount.clamp(0, 99) : 0,
      );
      final sessionMap = session.toMap();
      if (kSaasMode) {
        // Предзаказ — такой же новый заказ для цеха: со временем добавления
        // (без него бегунок не печатался) и с ожиданием кнопки «На кухню».
        final items = [
          for (final i in preOrder)
            if (HourlyLines.isService(i))
              HourlyLines.served(i.startedAt(HourlyLines.now()))
            else
              i.startedAt(now).withDraft(kitchenByButton && stationHasPrinter(i.effectiveKind) ? i.qty : 0)
        ];
        // Кабинка: время платное и у тех, кто пришёл по брони.
        final price = (data['hourlyPrice'] as num?)?.toDouble() ?? 0;
        if (HourlyLines.cabinApplies(hourlyPrice: price)) {
          items.insert(0, HourlyLines.cabinLine('${data['name'] ?? reservation.tableName}', price));
        }
        ServiceCharge.syncItems(items, sessionMap);
        sessionMap['orderItems'] = items.map((i) => i.toMap()).toList();
      }
      // Предоплата брони (SaaS) — уже оплачена онлайн: в счёт как оплата
      // гостя; то, по чему касса пробила «аванс», при закрытии — зачётом аванса.
      final prepaid = (resData['prepaidTotal'] as num?)?.toDouble() ?? 0;
      final advance = ((((resData['fiscalAuto'] as Map?)?['advance'] as Map?)?['amount']) as num?)?.toDouble() ?? 0;
      tx.set(sessionRef, {
        ...sessionMap,
        if (kSaasMode && prepaid > 0) ...{
          'guestPaidTotal': prepaid,
          'guestPaymentIds': (resData['prepayPaymentIds'] as List?) ?? const [],
          'advancePaid': advance > prepaid ? prepaid : advance,
          'reservationId': reservation.id,
        },
      });

      ids.add(sessionRef.id);
      tx.update(tableRef, {'activeSessionIds': ids, 'status': 'occupied'});

      tx.update(resRef, {
        'status': ReservationStatus.seated.code,
        'sessionId': sessionRef.id,
        'handledBy': Pd.who(employeeName),
      });
    });

    // Гость сел — бронь больше не держит слот, теперь стол занят живым
    // чеком (его конец уезжает в tables.busyUntil).
    await _releaseSlot(reservation.id);
    await FirestoreService().syncTableBusyUntil(reservation.tableId);

    // Привязываем гостя к чеку, чтобы в его приложении сразу появился
    // живой счёт и таймер стола.
    if (reservation.clientUid.isNotEmpty) {
      // loyaltyCol, а не col — профиль гостя в сети заведений общий на все
      // точки (chains/{chainId}/clients), а не свой на каждой; activeTenantId
      // нужен здесь так же, как и в GuestLinkService.bindToSession — без
      // него правило chainSessionClaimOk (saas/firestore.rules) не сможет
      // проверить, что sessionId правда из sessionClaims ИМЕННО этой точки.
      await AppScope.loyaltyCol('clients').doc(reservation.clientUid).set({
        'activeSessionId': sessionRef.id,
        'activeTableId': reservation.tableId,
        if (AppScope.chainId != null) 'activeTenantId': AppScope.tenantId,
        'lastVisitAt': Timestamp.fromDate(now),
      }, SetOptions(merge: true));
      // Закрепляем чек за тем, кто бронировал, — иначе его счёт мог бы
      // «увести» другой гость, отсканировав QR этого стола.
      try {
        await AppScope.col('sessionClaims')
            .doc(sessionRef.id)
            .set({'uid': reservation.clientUid});
      } catch (_) {}
    }

    return sessionRef.id;
  }
}

/// Обезличенная запись занятости стола бронью — документ
/// `reservationSlots/{reservationId}`. Ровно те поля, которых хватает для
/// расчёта свободных слотов, и ни одного персонального.
class _ReservedSlot {
  final String tableId;
  final DateTime startTime;
  final DateTime endTime;
  final bool active;

  const _ReservedSlot({
    required this.tableId,
    required this.startTime,
    required this.endTime,
    required this.active,
  });

  factory _ReservedSlot.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final data = doc.data() ?? const <String, dynamic>{};
    final start = data['startTime'];
    final end = data['endTime'];
    final startAt = start is Timestamp ? start.toDate() : DateTime.now();
    return _ReservedSlot(
      tableId: (data['tableId'] as String?) ?? '',
      startTime: startAt,
      endTime: end is Timestamp
          ? end.toDate()
          : startAt.add(const Duration(minutes: 90)),
      active: data['active'] != false,
    );
  }

  bool overlaps(DateTime from, DateTime to) =>
      startTime.isBefore(to) && endTime.isAfter(from);
}

/// Разовый снимок занятости зала для расчёта слотов.
/// Сводка по выбранному времени. Только числа — см. [ReservationService.slotStats].
class SlotStats {
  final int tablesTotal;
  final int freeTables;
  final int riskyTables;
  final int bookingsAtTime;
  final int occupiedNow;

  const SlotStats({
    this.tablesTotal = 0,
    this.freeTables = 0,
    this.riskyTables = 0,
    this.bookingsAtTime = 0,
    this.occupiedNow = 0,
  });

  bool get isEmpty => tablesTotal == 0;
}

class _HallSnapshot {
  final List<TableModel> tables;
  final List<_ReservedSlot> reservations;
  final Map<String, DateTime> busyUntil;

  _HallSnapshot({
    required this.tables,
    required this.reservations,
    required this.busyUntil,
  });
}

/// Время брони невозможно: в прошлом или вне часов работы.
class ReservationTimeException implements Exception {
  final String message;
  ReservationTimeException(this.message);
  @override
  String toString() => message;
}

/// Бронь без номера телефона: такую не принимаем.
class ReservationPhoneException implements Exception {
  @override
  String toString() => 'Укажите номер телефона — без него бронь не принимаем.';
}

class NoTablesAvailableException implements Exception {
  final DateTime time;
  NoTablesAvailableException(this.time);
  @override
  String toString() => 'Нет свободных столов на выбранное время';
}
