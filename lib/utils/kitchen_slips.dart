import '../models/session_model.dart';
import 'happy_price.dart';
import 'sale_kind.dart';

/// Строка бегунка: сколько штук приготовить и пожелание к ним.
class KitchenSlipLine {
  final String menuItemId;

  /// Ключ строки счёта (позиция + модификаторы) — по нему отмечается отправка.
  final String lineId;
  final String name;

  /// Сколько штук печатаем — только то, что ещё не уходило.
  final int qty;

  /// Сколько штук в строке счёта на момент печати: после печати столько и
  /// считается отправленным (см. [kitchenSlipsSentQty]).
  final int lineQty;

  final String note;

  /// Часть строки уже уходила раньше — это дозаказ («ещё»).
  final bool more;

  const KitchenSlipLine({
    required this.menuItemId,
    String? lineId,
    required this.name,
    required this.qty,
    required this.lineQty,
    this.note = '',
    this.more = false,
  }) : lineId = lineId ?? menuItemId;
}

/// Бегунок одного цеха — отдельный листок: кухне свой, бару свой.
class KitchenSlip {
  final String station;
  final String tableName;
  final String guestTag;
  final String waiter;
  final DateTime at;
  final List<KitchenSlipLine> lines;

  /// Листок «ОТМЕНА»: позицию убрали из счёта после бегунка — цех её не
  /// готовит (SaaS, видео 19.12.2026).
  final bool cancel;

  const KitchenSlip({
    required this.station,
    required this.tableName,
    this.guestTag = '',
    this.waiter = '',
    required this.at,
    required this.lines,
    this.cancel = false,
  });

  String get stationTitle => switch (station) {
        SaleKind.bar => 'БАР',
        SaleKind.hookah => 'КАЛЬЯНЫ',
        _ => 'КУХНЯ',
      };

  String get title => cancel ? 'ОТМЕНА · $stationTitle' : stationTitle;

  int get pieces => lines.fold(0, (a, l) => a + l.qty);
}

/// Сколько штук счёта ещё не ушло бегунком.
/// Штук, которые ждут кнопки «На кухню» (режим «только по кнопке»).
int kitchenDraftCount(SessionModel s) => s.orderItems.fold(0, (a, i) => a + (i.menuItemId.isEmpty ? 0 : i.draft));

int kitchenUnsentCount(SessionModel s, {bool Function(String station)? only}) => s.orderItems
    .fold(0, (a, i) => a + (i.menuItemId.isEmpty || (only != null && !only(i.effectiveKind)) ? 0 : i.unsent));

/// Цеха, куда уйдут новые штуки счёта: ждут кнопки ([unsent] — и ещё без
/// бегунка). Для подписей «На кухню» / «В бар» / «Кальянщику».
Set<String> kitchenPendingStations(SessionModel s, {bool unsent = false, bool Function(String station)? only}) => {
      for (final i in s.orderItems)
        if (i.menuItemId.isNotEmpty &&
            (i.draft > 0 || (unsent && i.unsent > 0 && (only == null || only(i.effectiveKind)))) &&
            SaleKind.all.contains(i.effectiveKind))
          i.effectiveKind,
    };

/// Кнопка отправки: один цех — его название, несколько — «Отправить в цеха».
String sendButtonLabel(Set<String> stations) {
  if (stations.length != 1) return stations.isEmpty ? 'На кухню' : 'Отправить в цеха';
  return switch (stations.first) {
    SaleKind.bar => 'В бар',
    SaleKind.hookah => 'Кальянщику',
    _ => 'На кухню',
  };
}

/// «кухня», «бар и кальянщик»… — кто ещё не видит позиции.
String stationsWho(Set<String> stations) {
  final names = [
    for (final k in SaleKind.all)
      if (stations.contains(k)) switch (k) { SaleKind.bar => 'бар', SaleKind.hookah => 'кальянщик', _ => 'кухня' },
  ];
  if (names.isEmpty) return 'кухня и бар';
  if (names.length == 1) return names.first;
  return '${names.sublist(0, names.length - 1).join(', ')} и ${names.last}';
}

/// «на кухню», «в бар», «кальянщику», «на кухню и в бар».
String stationsWhere(Set<String> stations) {
  final names = [
    for (final k in SaleKind.all)
      if (stations.contains(k))
        switch (k) { SaleKind.bar => 'в бар', SaleKind.hookah => 'кальянщику', _ => 'на кухню' },
  ];
  if (names.isEmpty) return 'на кухню и в бар';
  if (names.length == 1) return names.first;
  return '${names.sublist(0, names.length - 1).join(', ')} и ${names.last}';
}

/// Бегунки по счёту [s]: новые штуки, по листку на цех — кухня, бар,
/// кальяны. Пусто — отправлять нечего.
List<KitchenSlip> kitchenSlipsFor(SessionModel s, {DateTime? at}) {
  final when = at ?? DateTime.now();
  final out = <KitchenSlip>[];
  for (final station in SaleKind.all) {
    final lines = [
      for (final i in s.orderItems)
        if (i.menuItemId.isNotEmpty && i.unsent > 0 && i.effectiveKind == station)
          KitchenSlipLine(
            menuItemId: i.menuItemId,
            lineId: i.lineId,
            name: i.kitchenName,
            qty: i.unsent,
            lineQty: i.qty,
            note: i.note,
            more: i.sent > 0 || i.ready > 0,
          ),
    ];
    if (lines.isEmpty) continue;
    out.add(KitchenSlip(
      station: station,
      tableName: s.tableName,
      guestTag: s.guestTag,
      waiter: s.employeeName,
      at: when,
      lines: lines,
    ));
  }
  return out;
}

/// Что отметить отправленным после печати: ключ строки → штук в строке.
Map<String, int> kitchenSlipsSentQty(List<KitchenSlip> slips) => {
      for (final slip in slips)
        for (final l in slip.lines) l.lineId: l.lineQty,
    };

/// Сколько из [removed] убираемых штук строки [line] уже ушло бегунком.
/// Убираются сначала ждущие кнопки «На кухню», потом ещё не напечатанные,
/// и только потом напечатанные — на них цеху нужен листок «ОТМЕНА».
int kitchenCancelledPrinted(OrderItem line, int removed) {
  if (removed <= 0 || line.menuItemId.isEmpty) return 0;
  final printed = line.sent < line.live ? line.sent : line.live;
  if (printed <= 0) return 0;
  final fromLive = removed - line.draft;
  if (fromLive <= 0) return 0;
  final left = line.live - fromLive;
  final n = printed - (left < 0 ? 0 : left);
  return n < 0 ? 0 : n;
}

/// Листок «ОТМЕНА» в цех позиции [line], если убрали уже напечатанное.
KitchenSlip? kitchenCancelSlip(SessionModel s, OrderItem line, int removed,
    {String reason = '', String waiter = '', DateTime? at}) {
  final n = kitchenCancelledPrinted(line, removed);
  if (n <= 0) return null;
  return KitchenSlip(
    station: line.effectiveKind,
    tableName: s.tableName,
    guestTag: s.guestTag,
    waiter: waiter.isNotEmpty ? waiter : s.employeeName,
    at: at ?? DateTime.now(),
    cancel: true,
    lines: [
      KitchenSlipLine(
        menuItemId: line.menuItemId,
        lineId: line.lineId,
        name: line.kitchenName,
        qty: n,
        lineQty: line.qty - removed,
        note: reason,
      ),
    ],
  );
}
