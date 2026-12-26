import '../utils/invoice_match.dart';
import '../utils/name_match.dart';
import '../utils/pack_size.dart';
import '../utils/parse.dart';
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

  /// Чем сканировали: ошиблись продуктом — коды переедут к правильному.
  final Set<String> keys;

  /// Уже отсканированные упаковки с маркировкой: вторую такую же не считаем.
  final Set<String> marks;

  /// Сколько отсканировали при сверке накладной с тем, что привезли.
  double scanned;

  /// Количество известно из документа (накладная, ветсертификат): сканер
  /// сверяет, а не прибавляет.
  bool fixed;

  /// В накладной этого нет, а привезли: строку добавил сканер.
  bool extra;

  /// Номер ветеринарного сертификата «Меркурия», из которого строка.
  String vet;

  /// Новый продукт: в чём вести остаток (бутылки привезли штуками, а
  /// наливают порциями — литры) и категория склада.
  InventoryUnit? newUnit;
  String category;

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
    Set<String>? keys,
    Set<String>? marks,
    this.scanned = 0,
    this.fixed = false,
    this.extra = false,
    this.vet = '',
    this.newUnit,
    this.category = '',
    this.total = 0,
  })  : codes = codes ?? [],
        keys = keys ?? {},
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
    if (one == null || one <= 0 || (price <= 0 && sum <= 0)) return 0;
    // От суммы строки, а не от округлённой цены: сто бутылок по 3,33 ₽ и
    // строка на 333,33 ₽ дали бы разную цену литра.
    final each = total > 0 && qty > 0 && sum > 0 ? sum / qty : price;
    return toKop(each / item.unit.convertTo(one, item.unit.priceUnit));
  }

  /// Каким станет новый продукт этой строки.
  InventoryItem get asNew =>
      InventoryItem(id: '', name: name.trim(), category: category.trim(), unit: newUnit ?? unit ?? InventoryUnit.pcs);

  /// Сумма строки с бумаги; 0 — не знаем, считаем по цене.
  double total;

  double get sum => skip ? 0 : lineMoney(qty, price, total);

  /// Вписали сумму строки — цену посчитаем сами.
  void setSum(double v) {
    total = v;
    if (qty <= 0) return;
    // Грамм и миллилитр стоят доли копейки: до копейки не округлить.
    final each = v / qty;
    price = each >= 1 ? toKop(each) : tidy(each);
  }

  /// Сканировали код «Честного знака» (товар и номер), а не акцизную марку.
  bool get honestSign => marks.any((m) => m.contains('|'));

  Map<String, dynamic> toJson() => {
        'name': name,
        'qty': qty,
        'unitLabel': unitLabel,
        if (unit != null) 'unit': unit!.name,
        'price': price,
        if (total > 0) 'total': total,
        if (itemId != null) 'itemId': itemId,
        if (skip) 'skip': true,
        if (expires != null) 'expires': expires!.millisecondsSinceEpoch,
        if (pack > 0) 'pack': pack,
        if (codes.isNotEmpty) 'codes': codes,
        if (keys.isNotEmpty) 'keys': keys.toList(),
        if (marks.isNotEmpty) 'marks': marks.toList(),
        if (scanned > 0) 'scanned': scanned,
        if (fixed) 'fixed': true,
        if (extra) 'extra': true,
        if (vet.isNotEmpty) 'vet': vet,
        if (newUnit != null) 'newUnit': newUnit!.name,
        if (category.isNotEmpty) 'category': category,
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
        keys: {for (final c in (d['keys'] as List? ?? const [])) '$c'},
        marks: {for (final c in (d['marks'] as List? ?? const [])) '$c'},
        scanned: (d['scanned'] as num?)?.toDouble() ?? 0,
        fixed: d['fixed'] == true,
        extra: d['extra'] == true,
        vet: '${d['vet'] ?? ''}',
        newUnit: d['newUnit'] == null ? null : InventoryUnitX.fromName('${d['newUnit']}'),
        category: '${d['category'] ?? ''}',
        total: (d['total'] as num?)?.toDouble() ?? 0,
      );
}

// До девятого знака: пакетик 0,5 г — это 0,0005 кг, до третьего он удваивался.
double _r(double v) => tidy(v);

/// Приход: накладная или то, что насканировали.
class InvoiceDoc {
  String supplier;
  String inn;
  String number;
  String date;
  final List<InvoiceLine> lines;

  /// Сумма с бумаги (из QR счёта или чека): сверяем со строками. 0 — нет.
  double paper = 0;

  /// Признак поставщика из кода («inn:…», «fn:…»).
  String memo = '';

  /// Товар взяли в долг: поставщику заплатят позже.
  bool credit = false;

  /// Сразу отдали только часть; null — ничего (или всё, если не [credit]).
  double? paidNow;

  /// Деньги взяли из ящика кассы.
  bool fromDrawer = false;

  /// Через сколько дней обещали заплатить; null — без срока.
  int? payDays;

  /// Откуда строки: ai — ИИ заведения, ocr — распознавание на сервере без
  /// ИИ, text — текст PDF, manual — вписаны на кассе, scan — насканированы,
  /// egais — накладная ЕГАИС.
  final String via;

  /// Свой ключ против повтора: номер накладной в ЕГАИС.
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

  /// Есть накладная: чего в ней нет, то привезли сверх.
  bool get byPaper => via != 'scan' && via != 'manual';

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
              total: ((l['sum'] as num?) ?? 0).toDouble(),
              fixed: true,
            ),
      ],
    );
  }

  /// Подобрать продукты склада: по кодам строки, потом по названию и единице.
  /// Не нашлось — новый продукт с категорией самого похожего.
  void matchTo(Iterable<InventoryItem> items) {
    for (final l in lines) {
      final byCode = l.codes.isEmpty ? null : items.where((i) => i.active && codesOf(i).any(l.codes.contains)).firstOrNull;
      // Бутылки в накладной штуками, а остаток в литрах — тоже наше, если
      // объём бутылки известен.
      final byName = matchStockItem(l.name, l.unit, items) ??
          (l.unit == InventoryUnit.pcs ? matchStockItem(l.name, null, items.where((i) => l.perOne(i) != null)) : null);
      l.itemId = (byCode ?? byName)?.id;
      if (l.itemId == null && l.category.isEmpty) l.category = suggestStock(l.name, items, limit: 1).firstOrNull?.category ?? '';
    }
  }

  /// Эту упаковку уже сканировали?
  bool hasMark(ScanCode code) => code.once && lines.any((l) => l.marks.contains(code.onceKey));

  /// Подходит ли строка для упаковки с [amount]: бутылка 0,7 л и короб из
  /// шести таких — одна строка, бутылка 0,5 л того же виски — другая.
  static bool _fits(InvoiceLine l, InventoryItem item, double amount) {
    if (l.itemId != item.id || l.skip) return false;
    if (l.pack <= 0 || amount <= 0) return true;
    final r = amount > l.pack ? amount / l.pack : l.pack / amount;
    return (r - r.roundToDouble()).abs() < 1e-6;
  }

  /// Отсканировали упаковку продукта [item], в ней [amount] (в единицах
  /// продукта). Строка поднимается наверх. Накладная — отмечаем «пришло»,
  /// количество из неё не меняем. Вторую упаковку с тем же номером марки не
  /// считаем — null.
  InvoiceLine? addScan(ScanCode code, InventoryItem item, double amount) {
    if (hasMark(code)) return null;
    var line = lines.where((l) => _fits(l, item, amount)).firstOrNull;
    if (line == null) {
      // Бутылка, а остаток в литрах, — считаем бутылками. Вес и объём из
      // самого кода — сразу в единицах склада.
      final byPiece = item.unit != InventoryUnit.pcs && code.weightKg <= 0 && code.liters <= 0;
      final unit = byPiece ? InventoryUnit.pcs : item.unit;
      line = InvoiceLine(
        name: item.name,
        qty: 0,
        unitLabel: unit.label,
        unit: unit,
        price: 0,
        itemId: item.id,
        pack: byPiece ? amount : 0,
        extra: byPaper,
      );
      lines.insert(0, line);
    } else {
      lines
        ..remove(line)
        ..insert(0, line);
    }
    final one = line.perOne(item) ?? amount;
    if (!line.fixed && line.pack > 0 && amount < one - 1e-9 && one > 0) {
      // Первым отсканировали короб, а теперь бутылку из него — пересчитываем
      // строку в бутылках.
      final k = one / amount;
      line
        ..qty = _r(line.qty * k)
        ..price = (line.price / k * 100).roundToDouble() / 100
        ..pack = amount;
    }
    _add(line, code, amount / (line.perOne(item) ?? amount));
    return line;
  }

  /// Строка документа с этим кодом (алкокод, GTIN): её продукта на складе
  /// может ещё не быть, а товар уже понятен.
  InvoiceLine? lineFor(ScanCode code) =>
      code.key.isEmpty ? null : lines.where((l) => !l.skip && l.codes.contains(code.key)).firstOrNull;

  /// Отсканировали упаковку из строки документа, продукта которой на складе
  /// ещё нет.
  void addKnown(InvoiceLine line, ScanCode code) {
    lines
      ..remove(line)
      ..insert(0, line);
    _add(line, code, code.count.toDouble());
  }

  static void _add(InvoiceLine line, ScanCode code, double n) {
    if (line.fixed) {
      line.scanned = _r(line.scanned + n);
    } else {
      line.qty = _r(line.qty + n);
    }
    if (code.key.isNotEmpty) line.keys.add(code.key);
    if (code.once) line.marks.add(code.onceKey);
    final until = code.expires;
    if (until != null && (line.expires == null || until.isBefore(line.expires!))) line.expires = until;
  }

  /// Готовые к проведению строки.
  Iterable<InvoiceLine> get active => lines.where((l) => !l.skip && l.qty > 0);

  double get total => toKop(lines.fold<double>(0, (s, l) => s + l.sum));

  Map<String, dynamic> toJson() => {
        'supplier': supplier,
        'inn': inn,
        'number': number,
        'date': date,
        'via': via,
        if (fixedKey.isNotEmpty) 'key': fixedKey,
        if (paper > 0) 'paper': paper,
        if (memo.isNotEmpty) 'memo': memo,
        if (credit) 'credit': true,
        if (credit && payDays != null) 'payDays': payDays,
        if (credit && paidNow != null) 'paidNow': paidNow,
        if (fromDrawer) 'fromDrawer': true,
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
      )
        ..paper = (d['paper'] as num?)?.toDouble() ?? 0
        ..memo = '${d['memo'] ?? ''}'
        ..credit = d['credit'] == true
        ..payDays = (d['payDays'] as num?)?.toInt()
        ..paidNow = (d['paidNow'] as num?)?.toDouble()
        ..fromDrawer = d['fromDrawer'] == true;
}
