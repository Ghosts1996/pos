import '../utils/invoice_match.dart';
import '../utils/pack_size.dart';
import '../utils/scan_code.dart';
import '../utils/stock_codes.dart';
import 'inventory_models.dart';

/// Строка прихода: из накладной (фото, ЕГАИС, «Меркурий»), вписанная руками
/// или насканированная. Правится на кассе до проведения.
class InvoiceLine {
  /// Как товар назван в накладной.
  String name;
  double qty;
  String unitLabel;
  InventoryUnit? unit;

  /// ₽ за единицу накладной (за штуку, бутылку, килограмм), с НДС. 0 — не
  /// указана: средняя цена продукта не меняется.
  double price;

  /// Продукт склада; null — новый, создастся при проведении.
  String? itemId;
  bool skip;
  DateTime? expires;

  /// Сколько продукта в одной штуке, в единицах продукта: бутылка 0,7 л, а
  /// остаток ведут в литрах. 0 — не нужно или неизвестно.
  double pack;

  /// Коды, которые запомнятся за продуктом при проведении (алкокод, GTIN).
  final List<String> codes;

  /// Уже отсканированные упаковки с маркировкой: вторую такую же не считаем.
  final Set<String> marks;

  /// Сколько отсканировали при сверке накладной с тем, что привезли.
  double scanned;

  InvoiceLine({
    required this.name,
    required this.qty,
    required this.unitLabel,
    required this.price,
    this.unit,
    this.itemId,
    this.skip = false,
    this.expires,
    this.pack = 0,
    List<String>? codes,
    Set<String>? marks,
    this.scanned = 0,
  })  : codes = codes ?? [],
        marks = marks ?? {};

  /// Сколько продукта в одной единице строки, в единицах [item]; null — не
  /// сходится («штуки», а остаток в литрах, и объём бутылки неизвестен).
  double? perOne(InventoryItem item) {
    final from = unit ?? item.unit;
    final direct = convertQty(1, from, item.unit);
    if (direct != null) return direct;
    if (from != InventoryUnit.pcs) return null;
    if (pack > 0) return pack;
    return PackSize.fromName(name)?.inUnit(item.unit) ?? PackSize.fromName(item.name)?.inUnit(item.unit);
  }

  /// Сколько прибавится к остатку [item]; null — единицы не сходятся.
  double? inStock(InventoryItem item) {
    final one = perOne(item);
    return one == null ? null : _r(qty * one);
  }

  /// Цена закупки за единицу цены склада (₽ за кг, л, шт); 0 — не указана.
  double costFor(InventoryItem item) {
    final one = perOne(item);
    if (one == null || one <= 0 || price <= 0) return 0;
    return (price / item.unit.convertTo(one, item.unit.priceUnit) * 100).roundToDouble() / 100;
  }

  double get sum => skip ? 0 : (qty * price * 100).roundToDouble() / 100;

  /// Сканировали код «Честного знака» (товар и номер), а не акцизную марку.
  bool get honestSign => marks.any((m) => m.contains('|'));

  Map<String, dynamic> toJson() => {
        'name': name,
        'qty': qty,
        'unitLabel': unitLabel,
        if (unit != null) 'unit': unit!.name,
        'price': price,
        if (itemId != null) 'itemId': itemId,
        if (skip) 'skip': true,
        if (expires != null) 'expires': expires!.millisecondsSinceEpoch,
        if (pack > 0) 'pack': pack,
        if (codes.isNotEmpty) 'codes': codes,
        if (marks.isNotEmpty) 'marks': marks.toList(),
        if (scanned > 0) 'scanned': scanned,
      };

  factory InvoiceLine.fromJson(Map<String, dynamic> d) => InvoiceLine(
        name: '${d['name'] ?? ''}',
        qty: (d['qty'] as num?)?.toDouble() ?? 0,
        unitLabel: '${d['unitLabel'] ?? ''}',
        unit: d['unit'] == null ? null : InventoryUnitX.fromName('${d['unit']}'),
        price: (d['price'] as num?)?.toDouble() ?? 0,
        itemId: d['itemId'] as String?,
        skip: d['skip'] == true,
        expires: d['expires'] is num ? DateTime.fromMillisecondsSinceEpoch((d['expires'] as num).toInt()) : null,
        pack: (d['pack'] as num?)?.toDouble() ?? 0,
        codes: [for (final c in (d['codes'] as List? ?? const [])) '$c'],
        marks: {for (final c in (d['marks'] as List? ?? const [])) '$c'},
        scanned: (d['scanned'] as num?)?.toDouble() ?? 0,
      );
}

double _r(double v) => (v * 1000).roundToDouble() / 1000;

/// Приход: накладная или то, что насканировали.
class InvoiceDoc {
  String supplier;
  String inn;
  String number;
  String date;
  final List<InvoiceLine> lines;

  /// Откуда строки: ai — ИИ заведения, ocr — распознавание на сервере без
  /// ИИ, text — текст PDF, manual — вписаны на кассе, scan — насканированы,
  /// egais — накладная ЕГАИС, vet — документ «Меркурия».
  final String via;

  /// Свой ключ против повтора: номер в ЕГАИС, номер ветдокумента.
  final String fixedKey;

  InvoiceDoc({
    this.supplier = '',
    this.inn = '',
    this.number = '',
    this.date = '',
    required this.lines,
    this.via = 'ai',
    this.fixedKey = '',
  });

  /// Пустая накладная для ввода вручную (без снимка, без ИИ и без связи).
  factory InvoiceDoc.manual() => InvoiceDoc(lines: [], via: 'manual');

  /// Приход сканером: строки появятся с первым кодом.
  factory InvoiceDoc.scan() => InvoiceDoc(lines: [], via: 'scan');

  /// Ключ против повторного проведения — как в кабинете (upd-import).
  String get key => fixedKey.isNotEmpty
      ? fixedKey
      : number.isEmpty
          ? ''
          : [inn.isNotEmpty ? inn : supplier, number, date].join('|');

  /// Количество уже известно из накладной: сканер сверяет, а не прибавляет.
  bool get checksOnly => via != 'scan' && via != 'manual';

  factory InvoiceDoc.fromServer(Map<String, dynamic> d) {
    final sup = (d['supplier'] as Map?) ?? const {};
    return InvoiceDoc(
      supplier: (sup['name'] ?? '').toString(),
      inn: (sup['inn'] ?? '').toString(),
      number: (d['number'] ?? '').toString(),
      date: (d['date'] ?? '').toString(),
      via: (d['via'] ?? 'ai').toString(),
      lines: [
        for (final l in (d['lines'] as List? ?? const []))
          if (l is Map)
            InvoiceLine(
              name: (l['name'] ?? '').toString(),
              qty: ((l['qty'] as num?) ?? 0).toDouble(),
              unitLabel: (l['unitLabel'] ?? '').toString(),
              unit: unitFromLabel((l['unitLabel'] ?? '').toString()),
              price: ((l['price'] as num?) ?? 0).toDouble(),
            ),
      ],
    );
  }

  /// Подобрать продукты склада: по кодам строки, потом по названию и единице.
  void matchTo(Iterable<InventoryItem> items) {
    for (final l in lines) {
      final byCode = l.codes.isEmpty ? null : items.where((i) => i.active && codesOf(i).any(l.codes.contains)).firstOrNull;
      l.itemId = (byCode ?? matchStockItem(l.name, l.unit, items))?.id;
    }
  }

  /// Эту упаковку уже сканировали?
  bool hasMark(ScanCode code) => code.once && lines.any((l) => l.marks.contains(code.onceKey));

  /// Отсканировали упаковку продукта [item], в ней [amount] (в единицах
  /// продукта). Строка поднимается наверх. Накладная — отмечаем «пришло»,
  /// количество из неё не меняем. Вторую упаковку с тем же номером марки не
  /// считаем — null.
  InvoiceLine? addScan(ScanCode code, InventoryItem item, double amount) {
    if (hasMark(code)) return null;
    var line = lines.where((l) => l.itemId == item.id && !l.skip).firstOrNull;
    if (line == null) {
      // Бутылка, а остаток в литрах, — считаем бутылками. Вес и объём из
      // самого кода — сразу в единицах склада.
      final byPiece = item.unit != InventoryUnit.pcs && code.weightKg <= 0 && code.liters <= 0;
      final unit = byPiece ? InventoryUnit.pcs : item.unit;
      line = InvoiceLine(name: item.name, qty: 0, unitLabel: unit.label, unit: unit, price: 0, itemId: item.id, pack: byPiece ? amount : 0);
      lines.insert(0, line);
    } else {
      lines
        ..remove(line)
        ..insert(0, line);
    }
    final one = line.perOne(item) ?? amount;
    if (!checksOnly && line.pack > 0 && amount < one - 1e-9 && one > 0) {
      // Первым отсканировали короб, а теперь бутылку из него — пересчитываем
      // строку в бутылках.
      final k = one / amount;
      line
        ..qty = _r(line.qty * k)
        ..price = (line.price / k * 100).roundToDouble() / 100
        ..pack = amount;
    }
    final add = amount / (line.perOne(item) ?? amount);
    if (checksOnly) {
      line.scanned = _r(line.scanned + add);
    } else {
      line.qty = _r(line.qty + add);
    }
    if (code.once) line.marks.add(code.onceKey);
    final until = code.expires;
    if (until != null && (line.expires == null || until.isBefore(line.expires!))) line.expires = until;
    return line;
  }

  /// Готовые к проведению строки.
  Iterable<InvoiceLine> get active => lines.where((l) => !l.skip && l.qty > 0);

  double get total => lines.fold(0, (s, l) => s + l.sum);

  Map<String, dynamic> toJson() => {
        'supplier': supplier,
        'inn': inn,
        'number': number,
        'date': date,
        'via': via,
        if (fixedKey.isNotEmpty) 'key': fixedKey,
        'lines': [for (final l in lines) l.toJson()],
      };

  factory InvoiceDoc.fromJson(Map<String, dynamic> d) => InvoiceDoc(
        supplier: '${d['supplier'] ?? ''}',
        inn: '${d['inn'] ?? ''}',
        number: '${d['number'] ?? ''}',
        date: '${d['date'] ?? ''}',
        via: '${d['via'] ?? 'scan'}',
        fixedKey: '${d['key'] ?? ''}',
        lines: [
          for (final l in (d['lines'] as List? ?? const []))
            if (l is Map) InvoiceLine.fromJson(Map<String, dynamic>.from(l)),
        ],
      );
}
