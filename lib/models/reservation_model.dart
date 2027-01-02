import 'package:cloud_firestore/cloud_firestore.dart';
import 'session_model.dart';
import '../utils/parse.dart';
import '../services/people_directory.dart';

/// Статус брони.
///
/// new       — гость создал бронь в приложении, ждёт подтверждения
/// confirmed — администратор подтвердил, стол держим
/// seated    — гость пришёл, по брони открыт чек (sessionId заполнен)
/// cancelled — отменена (гостем или заведением)
/// noShow    — гость не пришёл (ставится вручную или авто-скриптом)
enum ReservationStatus { newRequest, confirmed, seated, cancelled, noShow }

extension ReservationStatusX on ReservationStatus {
  String get code {
    switch (this) {
      case ReservationStatus.newRequest:
        return 'new';
      case ReservationStatus.confirmed:
        return 'confirmed';
      case ReservationStatus.seated:
        return 'seated';
      case ReservationStatus.cancelled:
        return 'cancelled';
      case ReservationStatus.noShow:
        return 'noShow';
    }
  }

  String get label {
    switch (this) {
      case ReservationStatus.newRequest:
        return 'Новая';
      case ReservationStatus.confirmed:
        return 'Подтверждена';
      case ReservationStatus.seated:
        return 'Гость за столом';
      case ReservationStatus.cancelled:
        return 'Отменена';
      case ReservationStatus.noShow:
        return 'Не пришёл';
    }
  }

  /// Бронь ещё «живая» — занимает стол в сетке доступности слотов.
  bool get blocksTable =>
      this == ReservationStatus.newRequest || this == ReservationStatus.confirmed;

  static ReservationStatus fromCode(String? code) {
    switch (code) {
      case 'confirmed':
        return ReservationStatus.confirmed;
      case 'seated':
        return ReservationStatus.seated;
      case 'cancelled':
        return ReservationStatus.cancelled;
      case 'noShow':
        return ReservationStatus.noShow;
      default:
        return ReservationStatus.newRequest;
    }
  }
}

/// Бронь стола. Создаётся из приложения гостя
/// (source = 'kolibri') либо вручную сотрудником на POS (source = 'pos').
/// Один и тот же документ в реальном времени видят оба приложения.
class ReservationModel {
  final String id;

  /// UID гостя в Firebase Auth клиентского приложения. Пусто — бронь
  /// заведена сотрудником вручную (например, по телефону).
  final String clientUid;

  final String _guestName;
  String get guestName => Pd.name('reservation', id, _guestName);
  final String _phone;
  String get phone => Pd.phone('reservation', id, _phone);
  final int guestsCount;

  /// Желаемый/назначенный стол. Пусто — «любой свободный»,
  /// администратор назначит стол при подтверждении.
  final String tableId;
  final String tableName;

  final DateTime startTime;
  final int durationMinutes;

  final ReservationStatus status;
  final String comment;

  /// 'kolibri' | 'pos' | 'phone'
  final String source;

  /// Предзаказ: гость собрал позиции заранее, при посадке они переносятся
  /// в чек одним нажатием (см. ReservationService.seat).
  final List<OrderItem> preOrder;

  /// Короткая заметка ИИ-агента «Хостес»: риск неявки, пожелания гостя,
  /// рекомендации по рассадке. Заполняется агентом, не гостем.
  final String aiNote;

  /// Чек, открытый по этой брони (после посадки).
  final String sessionId;

  /// Гость подтвердил, что придёт, — ответил на напоминание за 20 минут.
  /// Хостес видит это в списке: подтверждённая бронь почти не рискует
  /// остаться пустым столом, а молчание за двадцать минут — наоборот,
  /// повод позвонить.
  final bool guestConfirmed;

  /// Предоплата, которую гость внёс онлайн (пишет шлюз, SaaS).
  final double prepaidTotal;

  /// Из неё касса уже пробила чек «аванс» (fiscalAuto.advance.amount).
  final double advanceFiscalized;

  /// '' — обычная бронь, 'banquet' — банкет.
  final String kind;

  /// Банкет: сколько предоплаты нужно (гость вносит онлайн или на кассе).
  final double banquetPrepay;

  /// Банкет: из [prepaidTotal] принято на кассе (наличными или картой).
  final double depositKassa;

  /// Из [depositKassa] — наличными (остальное картой на терминале).
  final double depositCash;

  /// Бронь отменили: что с предоплатой — 'returned', 'kept' или '' — ещё
  /// не решили.
  final String prepayBack;

  /// Гость внёс предоплату, бронь отменена или он не пришёл, а с деньгами
  /// ещё не решили.
  bool get prepayWaits =>
      prepaidTotal > 0.004 &&
      prepayBack.isEmpty &&
      sessionId.isEmpty &&
      (status == ReservationStatus.cancelled || status == ReservationStatus.noShow);

  bool get isBanquet => kind == 'banquet';

  final DateTime createdAt;
  final DateTime? confirmedAt;
  final String _handledBy;
  String get handledBy => Pd.whoName(_handledBy);

  ReservationModel({
    required this.id,
    this.clientUid = '',
    required String guestName,
    required String phone,
    this.guestsCount = 2,
    this.tableId = '',
    this.tableName = '',
    required this.startTime,
    this.durationMinutes = 90,
    this.status = ReservationStatus.newRequest,
    this.comment = '',
    this.source = 'kolibri',
    this.preOrder = const [],
    this.aiNote = '',
    this.sessionId = '',
    this.guestConfirmed = false,
    this.prepaidTotal = 0,
    this.advanceFiscalized = 0,
    this.kind = '',
    this.banquetPrepay = 0,
    this.depositKassa = 0,
    this.depositCash = 0,
    this.prepayBack = '',
    required this.createdAt,
    this.confirmedAt,
    String handledBy = '',
  }) : _handledBy = handledBy, _guestName = guestName, _phone = phone;

  DateTime get endTime => startTime.add(Duration(minutes: durationMinutes));

  double get preOrderTotal => preOrder.fold(0.0, (s, i) => s + i.total);

  /// Пересекается ли бронь по времени с интервалом [from]..[to].
  bool overlaps(DateTime from, DateTime to) =>
      startTime.isBefore(to) && endTime.isAfter(from);

  factory ReservationModel.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    final start = data['startTime'];
    final created = data['createdAt'];
    final confirmed = data['confirmedAt'];
    return ReservationModel(
      id: doc.id,
      clientUid: asText(data['clientUid']),
      guestName: asText(data['guestName']),
      phone: asText(data['phone']),
      guestsCount: (asNum(data['guestsCount'])?.toInt() ?? 2).clamp(0, 10000),
      tableId: asText(data['tableId']),
      tableName: asText(data['tableName']),
      startTime: start is Timestamp ? start.toDate() : DateTime.now(),
      durationMinutes: (asNum(data['durationMinutes'])?.toInt() ?? 90).clamp(1, 7 * 24 * 60),
      status: ReservationStatusX.fromCode(asTextOrNull(data['status'])),
      comment: asText(data['comment']),
      source: asText(data['source'], 'kolibri'),
      preOrder: asList(data['preOrder'])
          .whereType<Map>().map((e) => OrderItem.fromMap(Map<String, dynamic>.from(e)))
          .toList(),
      aiNote: asText(data['aiNote']),
      sessionId: asText(data['sessionId']),
      guestConfirmed: data['guestConfirmed'] == true,
      prepaidTotal: asNum(data['prepaidTotal'])?.toDouble() ?? 0,
      advanceFiscalized: asNum(((data['fiscalAuto'] as Map?)?['advance'] as Map?)?['amount'])?.toDouble() ?? 0,
      kind: asText(data['kind']),
      banquetPrepay: asNum(data['banquetPrepay'])?.toDouble() ?? 0,
      depositKassa: asNum(data['depositKassa'])?.toDouble() ?? 0,
      depositCash: asList(data['deposits'])
          .whereType<Map>()
          .where((d) => d['method'] == 'cash')
          .fold(0.0, (a, d) => a + (asNum(d['amount'])?.toDouble() ?? 0)),
      prepayBack: asText((data['prepayBack'] as Map?)?['kind']),
      createdAt: created is Timestamp ? created.toDate() : DateTime.now(),
      confirmedAt: confirmed is Timestamp ? confirmed.toDate() : null,
      handledBy: asText(data['handledBy']),
    );
  }

  Map<String, dynamic> toMap() => {
        'clientUid': clientUid,
        if (Pd.mirror) 'guestName': guestName,
        if (Pd.mirror) 'phone': phone,
        'guestsCount': guestsCount,
        'tableId': tableId,
        'tableName': tableName,
        'startTime': Timestamp.fromDate(startTime),
        'durationMinutes': durationMinutes,
        'status': status.code,
        'comment': comment,
        'source': source,
        'preOrder': preOrder.map((e) => e.toMap()).toList(),
        'aiNote': aiNote,
        'sessionId': sessionId,
        'guestConfirmed': guestConfirmed,
        'createdAt': Timestamp.fromDate(createdAt),
        'confirmedAt': confirmedAt != null ? Timestamp.fromDate(confirmedAt!) : null,
        'handledBy': Pd.who(_handledBy),
        if (kind.isNotEmpty) 'kind': kind,
        if (kind == 'banquet') 'banquetPrepay': banquetPrepay,
      };

  ReservationModel copyWith({
    String? guestName,
    String? phone,
    int? guestsCount,
    String? tableId,
    String? tableName,
    DateTime? startTime,
    int? durationMinutes,
    ReservationStatus? status,
    String? comment,
    List<OrderItem>? preOrder,
    String? aiNote,
    String? sessionId,
    bool? guestConfirmed,
    DateTime? confirmedAt,
    String? handledBy,
    String? kind,
    double? banquetPrepay,
  }) =>
      ReservationModel(
        id: id,
        clientUid: clientUid,
        // Введённые значения, а не прочитанные из справочника: иначе в
        // режиме rf правка имени терялась бы при копировании.
        guestName: guestName ?? _guestName,
        phone: phone ?? _phone,
        guestsCount: guestsCount ?? this.guestsCount,
        tableId: tableId ?? this.tableId,
        tableName: tableName ?? this.tableName,
        startTime: startTime ?? this.startTime,
        durationMinutes: durationMinutes ?? this.durationMinutes,
        status: status ?? this.status,
        comment: comment ?? this.comment,
        source: source,
        preOrder: preOrder ?? this.preOrder,
        aiNote: aiNote ?? this.aiNote,
        sessionId: sessionId ?? this.sessionId,
        guestConfirmed: guestConfirmed ?? this.guestConfirmed,
        prepaidTotal: prepaidTotal,
        advanceFiscalized: advanceFiscalized,
        kind: kind ?? this.kind,
        banquetPrepay: banquetPrepay ?? this.banquetPrepay,
        depositKassa: depositKassa,
        depositCash: depositCash,
        prepayBack: prepayBack,
        createdAt: createdAt,
        confirmedAt: confirmedAt ?? this.confirmedAt,
        handledBy: handledBy ?? _handledBy,
      );
}
