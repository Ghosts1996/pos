/// Модели фискального чека по 54-ФЗ.
///
/// Это тот набор полей, который реально требует протокол ФФД (формат
/// фискальных документов) от любой онлайн-кассы — что физической (АТОЛ,
/// Штрих-М, Эвотор), что облачной (кассы "в аренду", когда физическое ККТ
/// стоит у провайдера, а вы обращаетесь к нему по HTTP). Модель написана
/// провайдер-независимой, чтобы конкретный HTTP-клиент (см.
/// `kassa_service.dart`) просто собирал из неё запрос под конкретного
/// провайдера.
library fiscal_receipt;

import 'dart:math' show min;

/// Ставка НДС позиции (тег ФФД 1199). По умолчанию `none` — «без НДС»
/// (УСН/патент без НДС). С 01.01.2026 основная ставка — 22%, для УСН с
/// НДС — 5% и 7%. 20% оставлена только для чеков по старым операциям.
enum FiscalVatRate { none, vat0, vat5, vat7, vat10, vat20, vat22 }

extension FiscalVatRateX on FiscalVatRate {
  /// Значение для хранения в настройках/позициях меню.
  String get id => name;

  String get label {
    switch (this) {
      case FiscalVatRate.none:
        return 'Без НДС';
      case FiscalVatRate.vat0:
        return 'НДС 0%';
      case FiscalVatRate.vat5:
        return 'НДС 5% (УСН)';
      case FiscalVatRate.vat7:
        return 'НДС 7% (УСН)';
      case FiscalVatRate.vat10:
        return 'НДС 10%';
      case FiscalVatRate.vat20:
        return 'НДС 20% (до 2026 г.)';
      case FiscalVatRate.vat22:
        return 'НДС 22%';
    }
  }

  /// Код ставки в протоколе АТОЛ Онлайн (v4 и v5).
  String get providerCode => name;

  /// Код ставки OrangeData (поле `tax`). С 01.01.2026 код 1 означает 22%
  /// (20% — только с флагом useTax20, для возвратов за 2025 год).
  int get orangeDataCode {
    switch (this) {
      case FiscalVatRate.vat20:
      case FiscalVatRate.vat22:
        return 1;
      case FiscalVatRate.vat10:
        return 2;
      case FiscalVatRate.vat0:
        return 5;
      case FiscalVatRate.none:
        return 6;
      case FiscalVatRate.vat5:
        return 7;
      case FiscalVatRate.vat7:
        return 8;
    }
  }

  static FiscalVatRate fromId(String? id, {FiscalVatRate fallback = FiscalVatRate.none}) =>
      FiscalVatRate.values.firstWhere((v) => v.name == id, orElse: () => fallback);
}

/// Признак предмета расчёта (тег ФФД 1212). Для маркированного товара
/// провайдеру уходит «с кодом маркировки»: подакцизный (табак, пиво) —
/// 31, прочий (вода, соки) — 33.
enum FiscalPaymentObject { commodity, service, excise, markedGood, payment, job, deposit, other }

extension FiscalPaymentObjectX on FiscalPaymentObject {
  String get id => name;

  String get label {
    switch (this) {
      case FiscalPaymentObject.commodity:
        return 'Товар';
      case FiscalPaymentObject.service:
        return 'Услуга';
      case FiscalPaymentObject.excise:
        return 'Подакцизный товар';
      case FiscalPaymentObject.markedGood:
        return 'Маркированный товар';
      case FiscalPaymentObject.payment:
        return 'Платёж (аванс)';
      case FiscalPaymentObject.job:
        return 'Работа';
      case FiscalPaymentObject.deposit:
        return 'Залог';
      case FiscalPaymentObject.other:
        return 'Другое';
    }
  }

  /// Числовой код тега 1212 для ФФД 1.2 (АТОЛ v5, OrangeData).
  int ffd12Code({required bool marked}) {
    switch (this) {
      case FiscalPaymentObject.service:
        return 4;
      case FiscalPaymentObject.payment:
        return 10;
      case FiscalPaymentObject.excise:
        return marked ? 31 : 2;
      case FiscalPaymentObject.job:
        return 3;
      case FiscalPaymentObject.deposit:
        return 19;
      case FiscalPaymentObject.other:
        return 13;
      case FiscalPaymentObject.commodity:
      case FiscalPaymentObject.markedGood:
        return marked ? 33 : 1;
    }
  }

  static FiscalPaymentObject fromId(String? id) => FiscalPaymentObject.values
      .firstWhere((v) => v.name == id, orElse: () => FiscalPaymentObject.commodity);
}

/// Результат проверки кода в «Честном знаке» (разрешительный режим) —
/// передаётся в чек отраслевым реквизитом (теги 1260–1265), без него касса
/// с 2024 года не пропускает часть маркированных товаров (табак, пиво).
class MarkingPermit {
  final String reqId;
  final String reqTimestamp;
  const MarkingPermit({required this.reqId, required this.reqTimestamp});

  /// Постановление Правительства РФ № 1944 от 21.11.2023 (ФОИВ 030).
  static const federalId = '030';
  static const documentDate = '21.11.2023';
  static const documentNumber = '1944';

  String get value => 'UUID=$reqId&Time=$reqTimestamp';
}

/// Отраслевой реквизит позиции (тег 1260): что кассе передать в «Честный
/// знак» вместе с кодом.
class IndustryInfo {
  final DateTime date;
  final String number;
  final String value;
  const IndustryInfo(this.date, this.number, this.value);

  static const federalId = '030';
  static String _2(int v) => v.toString().padLeft(2, '0');

  /// Тег 1263 «ДД.ММ.ГГГГ» — так ждут АТОЛ Онлайн и OrangeData.
  String get dateRu => '${_2(date.day)}.${_2(date.month)}.${date.year}';

  /// «ГГГГ.ММ.ДД» — так дату пишет драйвер АТОЛ в зале.
  String get dateAtol => '${date.year}.${_2(date.month)}.${_2(date.day)}';
  String get dateIso => '${date.year}-${_2(date.month)}-${_2(date.day)}T00:00:00';
}

/// Одна строка фискального чека.
class FiscalReceiptItem {
  final String name;
  final double price;
  final double quantity;
  final FiscalVatRate vat;
  final FiscalPaymentObject paymentObject;

  /// Код маркировки «Честный ЗНАК» (тег 1162) — обязателен, если
  /// [paymentObject] == markedGood. Именно передача этого поля в
  /// фискальный чек и есть тот момент, когда код по-настоящему легально
  /// выбывает из оборота (эту часть не может сделать ничего, кроме самой
  /// кассы — см. docstring в `chestny_znak_service.dart`).
  final String? markingCode;

  /// Результат онлайн-проверки кода в «Честном знаке» — если проверка была.
  final MarkingPermit? markingPermit;

  /// Режим общепита (54-ФЗ, ст. 4.3, п. 3.2): в [markingCode] — код товара
  /// (GTIN, 14 цифр) вместо кода с каждой бутылки, а в отраслевом реквизите —
  /// «mode=horeca». Сам товар списан в «Честном знаке» при приёмке.
  final bool horeca;

  /// Чьё это (SaaS, два юрлица в заведении): '' — основное юрлицо,
  /// '2' — второе (например, кальяны на другое ИП). По нему чек делится
  /// на два ([splitReceiptByEntity]); в кассу не передаётся.
  final String entity;

  /// Мера количества: '' — штуки, 'kg' — килограммы (весовой товар, SaaS),
  /// 'l' — литры (разливное пиво из маркированной кеги, SaaS).
  final String unit;

  /// Строка счёта ([OrderItem.lineId]), из которой собрана эта, — по ней
  /// находят, что вернуть, когда возвращают часть блюд. В кассу не передаётся.
  final String src;

  const FiscalReceiptItem({
    required this.name,
    required this.price,
    required this.quantity,
    this.vat = FiscalVatRate.none,
    this.paymentObject = FiscalPaymentObject.commodity,
    this.markingCode,
    this.markingPermit,
    this.horeca = false,
    this.entity = '',
    this.unit = '',
    this.src = '',
  });

  bool get hasCode => (markingCode ?? '').isNotEmpty;

  /// Код с самой упаковки: его касса проверяет и выводит из оборота.
  bool get hasMark => hasCode && !horeca;

  /// Тег 1260: режим общепита (ПП РФ № 477) или итог проверки кода
  /// (разрешительный режим, ПП РФ № 1944).
  IndustryInfo? get industry => horeca
      ? IndustryInfo(DateTime(2022, 3, 26), '477', 'mode=horeca')
      : markingPermit == null
          ? null
          : IndustryInfo(DateTime(2023, 11, 21), MarkingPermit.documentNumber, markingPermit!.value);

  /// Та же строка без кода товара — для касс, которые его не принимают.
  FiscalReceiptItem get plain => FiscalReceiptItem(
      name: name, price: price, quantity: quantity, vat: vat, paymentObject: paymentObject, entity: entity, unit: unit, src: src);

  /// Та же строка с другим количеством (и ценой) — когда чек делят на части.
  FiscalReceiptItem withQuantity(double qty, {double? price}) => FiscalReceiptItem(
      name: name, price: price ?? this.price, quantity: qty, vat: vat, paymentObject: paymentObject, markingCode: markingCode,
      markingPermit: markingPermit, horeca: horeca, entity: entity, unit: unit, src: src);

  bool get byKg => unit == 'kg';
  bool get byLiter => unit == 'l';

  /// Мерный товар (вес, объём): код маркировки — «мерный товар реализован».
  bool get measured => unit.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'name': name,
        'price': price,
        'quantity': quantity,
        'vat': vat.id,
        'paymentObject': paymentObject.id,
        if (markingCode != null) 'markingCode': markingCode,
        if (horeca) 'horeca': true,
        if (markingPermit != null) 'permitId': markingPermit!.reqId,
        if (markingPermit != null) 'permitTs': markingPermit!.reqTimestamp,
        if (entity.isNotEmpty) 'entity': entity,
        if (unit.isNotEmpty) 'unit': unit,
        if (src.isNotEmpty) 'src': src,
      };

  factory FiscalReceiptItem.fromJson(Map<String, dynamic> j) => FiscalReceiptItem(
        name: j['name'] as String? ?? '',
        price: (j['price'] as num?)?.toDouble() ?? 0,
        quantity: (j['quantity'] as num?)?.toDouble() ?? 1,
        vat: FiscalVatRateX.fromId(j['vat'] as String?),
        paymentObject: FiscalPaymentObjectX.fromId(j['paymentObject'] as String?),
        markingCode: j['markingCode'] as String?,
        markingPermit: j['permitId'] == null
            ? null
            : MarkingPermit(reqId: j['permitId'] as String, reqTimestamp: j['permitTs'] as String? ?? ''),
        horeca: j['horeca'] == true,
        entity: j['entity'] as String? ?? '',
        unit: j['unit'] as String? ?? '',
        src: j['src'] as String? ?? '',
      );

  /// С копейками: price * quantity в double даёт хвосты вроде 999.98999…
  double get sum => (price * quantity * 100).roundToDouble() / 100;
}

/// Способ расчёта одной части оплаты чека (тег 1031/1081/1215/1216).
class FiscalPayment {
  /// cash | card | prepayment (аванс, зачёт депозита) | credit
  /// (постоплата — «в долг», тег 1216) | other
  final String type;
  final double amount;
  const FiscalPayment(this.type, this.amount);
}

/// Полный фискальный чек — то, что нужно передать в онлайн-кассу при
/// закрытии стола, если включена "Распечатать фискальный чек".
class FiscalReceipt {
  /// Внутренний номер чека (обычно — id сессии/стола) — используется как
  /// идемпотентный ключ у большинства провайдеров, чтобы повторная
  /// отправка того же id не пробила чек дважды при сетевом сбое.
  final String receiptId;
  final List<FiscalReceiptItem> items;
  final List<FiscalPayment> payments;

  /// Контакт покупателя (email/телефон) — обязателен по 54-ФЗ для чеков,
  /// отправляемых в электронном виде. Пусто — чек печатается только на
  /// бумаге (если касса с чекопечатающим устройством).
  final String buyerContact;

  /// Чек «возврат прихода» (признак расчёта 2) — при возврате оплаченного чека.
  final bool refund;

  /// Кассир (тег 1021) — кто провёл расчёт. Пусто — не передаётся.
  final String cashier;

  /// Способ расчёта (тег 1214) у всех позиций: false — «полный расчёт» (4),
  /// true — «предоплата 100%» (1): гость оплатил заказ заранее (доставка,
  /// оплата онлайн), товар отдадут позже. При вручении пробивается второй
  /// чек — «полный расчёт» с зачётом предоплаты (оплата 'prepayment').
  final bool fullPrepayment;

  /// Способ расчёта «аванс» (тег 1214 = 3): деньги вперёд, когда ещё не
  /// известно, что именно купит гость (предоплата брони, банкета). При
  /// закрытии счёта аванс зачитывается оплатой 'prepayment'.
  final bool advance;

  /// На какую кассу (SaaS, два юрлица): '' — основное юрлицо, '2' —
  /// второе. Очередь чеков ([FiscalQueue]) по нему выбирает кассу.
  final String entity;

  /// Погашение долга гостя (SaaS): способ расчёта «оплата кредита» (тег
  /// 1214 = 7), предмет расчёта «платёж». Позиции — одна строка «Погашение
  /// долга», оплата — наличными или картой.
  final bool creditPayment;

  /// Вернули часть блюд: номер чека продажи, из которого они. Пусто — чек
  /// возврата относится ко всему чеку с тем же номером.
  final String parentId;

  /// Есть ли в чеке оплата «в долг» (постоплата, тег 1216).
  bool get hasCredit => payments.any((p) => p.type == 'credit' && p.amount > 0.004);

  /// Весь чек «в долг» — «передача в кредит» (6); часть — «частичный
  /// расчёт и кредит» (5).
  bool get creditOnly => hasCredit && payments.every((p) => p.type == 'credit' || p.amount <= 0.004);

  const FiscalReceipt({
    required this.receiptId,
    required this.items,
    required this.payments,
    this.buyerContact = '',
    this.refund = false,
    this.fullPrepayment = false,
    this.cashier = '',
    this.entity = '',
    this.advance = false,
    this.creditPayment = false,
    this.parentId = '',
  });

  FiscalReceipt copyWith({String? receiptId, List<FiscalReceiptItem>? items, List<FiscalPayment>? payments, String? entity, String? parentId}) =>
      FiscalReceipt(
        receiptId: receiptId ?? this.receiptId,
        items: items ?? this.items,
        payments: payments ?? this.payments,
        buyerContact: buyerContact,
        refund: refund,
        fullPrepayment: fullPrepayment,
        cashier: cashier,
        entity: entity ?? this.entity,
        advance: advance,
        creditPayment: creditPayment,
        parentId: parentId ?? this.parentId,
      );

  /// Возврат этого чека: те же позиции и формы оплаты. Свой номер — по
  /// [receiptId] провайдер отсекает повторы и принял бы возврат за дубль.
  FiscalReceipt asRefund() => FiscalReceipt(
        receiptId: '$receiptId-refund',
        items: items,
        payments: payments,
        buyerContact: buyerContact,
        refund: true,
        fullPrepayment: fullPrepayment,
        cashier: cashier,
        entity: entity,
        advance: advance,
        creditPayment: creditPayment,
        parentId: parentId,
      );

  /// Чек продажи, который возвращают; пусто — это не возврат.
  String get saleId => !refund || !receiptId.endsWith('-refund')
      ? ''
      : parentId.isNotEmpty
          ? parentId
          : receiptId.substring(0, receiptId.length - 7);

  bool get hasHoreca => items.any((i) => i.horeca && i.hasCode);

  /// Тот же чек без кодов товара (режим общепита): касса их не приняла.
  FiscalReceipt withoutHoreca() => copyWith(
      receiptId: '$receiptId-p', items: [for (final i in items) i.horeca ? i.plain : i]);

  double get total => (items.fold<double>(0, (sum, i) => sum + i.sum) * 100).roundToDouble() / 100;

  /// Для очереди неотправленных чеков ([FiscalQueue]) — чек хранится на
  /// устройстве, пока нет связи с кассой.
  Map<String, dynamic> toJson() => {
        'receiptId': receiptId,
        'items': items.map((i) => i.toJson()).toList(),
        'payments': payments.map((p) => {'type': p.type, 'amount': p.amount}).toList(),
        'buyerContact': buyerContact,
        if (refund) 'refund': true,
        if (fullPrepayment) 'fullPrepayment': true,
        if (cashier.isNotEmpty) 'cashier': cashier,
        if (entity.isNotEmpty) 'entity': entity,
        if (advance) 'advance': true,
        if (creditPayment) 'creditPayment': true,
        if (parentId.isNotEmpty) 'parentId': parentId,
      };

  factory FiscalReceipt.fromJson(Map<String, dynamic> j) => FiscalReceipt(
        receiptId: j['receiptId'] as String? ?? '',
        items: [
          for (final i in (j['items'] as List? ?? const []))
            FiscalReceiptItem.fromJson(Map<String, dynamic>.from(i as Map)),
        ],
        payments: [
          for (final p in (j['payments'] as List? ?? const []))
            FiscalPayment((p as Map)['type'] as String? ?? 'cash', (p['amount'] as num?)?.toDouble() ?? 0),
        ],
        buyerContact: j['buyerContact'] as String? ?? '',
        refund: j['refund'] == true,
        fullPrepayment: j['fullPrepayment'] == true,
        cashier: j['cashier'] as String? ?? '',
        entity: j['entity'] as String? ?? '',
        advance: j['advance'] == true,
        creditPayment: j['creditPayment'] == true,
        parentId: j['parentId'] as String? ?? '',
      );
}

/// Два юрлица в одном заведении (SaaS): позиции второго юрлица ([FiscalReceiptItem.entity]
/// == '2') уходят отдельным чеком на его кассу. Все позиции одного юрлица —
/// один чек. Номер второго чека — `<номер>-2`, чтобы касса не приняла его
/// за повтор.
///
/// Как делится оплата (54-ФЗ: каждое юрлицо пробивает только свои деньги):
/// * зачёт аванса (предоплата брони, депозит гостя — `prepayment`) и «в долг»
///   (`credit`) — в чек основного юрлица: чек аванса и чек погашения долга
///   пробивает его касса. Не поместилось в сумму его позиций — остаток во
///   второй чек;
/// * живые деньги (наличные, карта, терминал, агрегатор) закрывают остаток
///   каждого чека в той же доле: гость платил картой — оба чека картой;
/// * копейки подгоняет [balancePayments]; сумма двух чеков = итог счёта.
List<FiscalReceipt> splitReceiptByEntity(FiscalReceipt r) {
  final second = r.items.where((i) => i.entity == '2').toList();
  if (second.isEmpty) return [r.copyWith(entity: '')];
  final first = r.items.where((i) => i.entity != '2').toList();
  if (first.isEmpty) return [r.copyWith(entity: '2')];
  double k(double v) => (v * 100).roundToDouble() / 100;
  double sumOf(List<FiscalReceiptItem> l) => k(l.fold<double>(0, (a, i) => a + i.sum));
  final t1 = sumOf(first);
  final t2 = sumOf(second);
  bool bound(FiscalPayment p) => p.type == 'prepayment' || p.type == 'credit';
  final p1 = <FiscalPayment>[];
  final p2 = <FiscalPayment>[];
  // 1) Аванс и долг — основному юрлицу, сколько вмещает его чек.
  var room1 = t1;
  for (final p in r.payments.where(bound)) {
    final a1 = k(p.amount < room1 ? p.amount : room1);
    room1 = k(room1 - a1);
    if (a1 > 0) p1.add(FiscalPayment(p.type, a1));
    final rest = k(p.amount - a1);
    if (rest > 0) p2.add(FiscalPayment(p.type, rest));
  }
  // 2) Живые деньги закрывают остатки обоих чеков в одной доле.
  final need2 = k(t2 - p2.fold<double>(0, (a, p) => a + p.amount));
  final need = room1 + (need2 > 0 ? need2 : 0);
  final ratio2 = need > 0 ? (need2 > 0 ? need2 : 0) / need : 0.0;
  for (final p in r.payments.where((p) => !bound(p))) {
    final a2 = k(p.amount * ratio2);
    if (a2 > 0) p2.add(FiscalPayment(p.type, a2));
    final a1 = k(p.amount - a2);
    if (a1 > 0) p1.add(FiscalPayment(p.type, a1));
  }
  return [
    r.copyWith(items: first, payments: balancePayments(p1, t1), entity: ''),
    r.copyWith(receiptId: '${r.receiptId}-2', items: second, payments: balancePayments(p2, t2), entity: '2'),
  ];
}

/// Скидка суммой (бонусы своей программы лояльности, «за счёт заведения»)
/// в ценах позиций чека. По 54-ФЗ бонусы собственной программы и подарок от
/// заведения — это скидка: в чеке цена уже со скидкой, а не «оплата
/// предоплатой» (тег 1215 — только деньги, полученные раньше: аванс,
/// подарочный сертификат) и не «встречное предоставление» (тег 1217).
///
/// Скидка делится по позициям, где она разрешена ([eligible]: не кальяны и
/// не табак — 15-ФЗ), пропорционально их сумме; копейки — в самую большую
/// строку. Если цена строки на штуку не делится до копейки, строка
/// делится на две: (n−1) штук по одной цене и 1 штука с остатком — так
/// цена × количество всегда равна сумме строки. Что не поместилось
/// (скидка больше суммы разрешённых позиций) — в [rest].
({List<FiscalReceiptItem> items, double rest}) spreadDiscount(
    List<FiscalReceiptItem> items, List<bool> eligible, double discount) {
  final left = _kop(discount);
  if (left <= 0) return (items: items, rest: 0);
  final idx = [for (var i = 0; i < items.length; i++) if (i < eligible.length && eligible[i] && _kop(items[i].sum) > 0) i];
  final base = idx.fold<int>(0, (a, i) => a + _kop(items[i].sum));
  if (base <= 0) return (items: items, rest: discount);
  final take = left > base ? base : left;
  final cut = <int, int>{};
  var given = 0;
  for (final i in idx) {
    final c = (take * _kop(items[i].sum) / base).floor();
    cut[i] = c;
    given += c;
  }
  // Копейки от округления — в самую большую строку. Скидка почти на весь счёт:
  // в ней осталось меньше, чем нераспределённых копеек, — их делят следующие
  // по величине, иначе в чеке появлялась цена −0,01 ₽ и касса его отклоняла.
  while (given < take) {
    int room(int i) => _kop(items[i].sum) - cut[i]!;
    final big = idx.reduce((a, b) => room(a) >= room(b) ? a : b);
    final c = min(take - given, room(big));
    cut[big] = cut[big]! + c;
    given += c;
  }
  final out = <FiscalReceiptItem>[];
  final free = <bool>[];
  for (var i = 0; i < items.length; i++) {
    final it = items[i];
    final c = cut[i] ?? 0;
    final parts = c == 0 ? [it] : _withSum(it, _kop(it.sum) - c);
    out.addAll(parts);
    free.addAll(List.filled(parts.length, i < eligible.length && eligible[i]));
  }
  // У весовой строки цена за кг — до копейки, поэтому её сумма могла не
  // дойти до нужной на копейку-другую: их забирает строка в штуках.
  final want = items.fold<int>(0, (a, i) => a + _kop(i.sum)) - take;
  final fit = alignToTotal(out, free, want / 100).items;
  final got = fit.fold<int>(0, (a, i) => a + _kop(i.sum));
  final rest = (left - take) + (got > want ? got - want : 0);
  return (items: fit, rest: rest / 100);
}

int _kop(double v) => (v * 100).round();

FiscalReceiptItem _priced(FiscalReceiptItem it, int kop, double qty) => it.withQuantity(qty, price: kop / 100);

/// Строка с новой суммой [sum] копеек. Цена всегда до копейки — ККТ сверяет
/// «цена × количество = сумма». Не делится на количество — одна штука
/// отдельной строкой: 3 × 100 − 10 ₽ → 2 × 96,66 + 1 × 96,68.
List<FiscalReceiptItem> _withSum(FiscalReceiptItem it, int sum) {
  final q = it.quantity;
  // Вес и объём: цена за кг, ближайшая к нужной сумме.
  if (q != q.roundToDouble() || q < 1 || it.measured) return [_priced(it, (sum / q).round(), q)];
  final n = q.round();
  if (sum % n == 0) return [_priced(it, sum ~/ n, q)];
  final unit = sum ~/ n; // копеек за штуку у n−1 штук
  return [_priced(it, unit, (n - 1).toDouble()), _priced(it, sum - unit * (n - 1), 1)];
}

/// Весовая строка ровно на [want] копеек: другой ценой за килограмм, а тяжелее
/// килограмма — ещё и двумя строками (целые килограммы и остаток). null — никак.
List<FiscalReceiptItem>? _weighed(FiscalReceiptItem it, int want) {
  FiscalReceiptItem? at(double qty, int sum) {
    if (sum <= 0) return null;
    for (final d in const [0, -1, 1]) {
      final p = (sum / qty).round() + d;
      if (p > 0 && _kop(_priced(it, p, qty).sum) == sum) return _priced(it, p, qty);
    }
    return null;
  }

  final one = at(it.quantity, want);
  if (one != null) return [one];
  if (it.hasMark || it.quantity <= 1) return null;
  final part = it.quantity % 1;
  final rest = part < .001 ? .5 : double.parse(part.toStringAsFixed(3));
  final main = _priced(it, _kop(it.price), double.parse((it.quantity - rest).toStringAsFixed(3)));
  final tail = at(rest, want - _kop(main.sum));
  return tail == null ? null : [main, tail];
}

/// Сумма строк чека — ровно столько, сколько платит гость. Цена каждой позиции со
/// скидкой округлена до копейки, и 10 × 92,907 давали в чеке 929,10 при счёте
/// 929,07: оплату приходилось «подгонять» под чек. Лишние копейки забирает
/// (или добавляет) одна штука самой дорогой строки, где скидка есть.
/// Расхождение больше округления не трогаем — это уже не копейки. Возвращает
/// и признаки «скидка разрешена» — строка могла разделиться на две.
({List<FiscalReceiptItem> items, List<bool> eligible}) alignToTotal(
    List<FiscalReceiptItem> items, List<bool> eligible, double total) {
  final same = (items: items, eligible: eligible);
  final diff = _kop(total) - items.fold<int>(0, (a, i) => a + _kop(i.sum));
  if (diff == 0) return same;
  bool ok(int i) {
    final it = items[i];
    if (i >= eligible.length || !eligible[i] || it.measured) return false;
    if (it.quantity < 1 || it.quantity != it.quantity.roundToDouble()) return false;
    return _kop(it.price) + diff > 0;
  }

  // Округление — не больше копейки на штуку, килограмм или литр.
  if (diff.abs() > items.fold<double>(items.length.toDouble(), (a, i) => a + i.quantity.ceilToDouble())) return same;
  int? best;
  for (var i = 0; i < items.length; i++) {
    if (!ok(i)) continue;
    if (best == null) {
      best = i;
      continue;
    }
    // Лучше строка из одной штуки (не дробить), из них — самая дорогая.
    final one = items[i].quantity == 1, was = items[best].quantity == 1;
    if (one != was ? one : items[i].price > items[best].price) best = i;
  }
  if (best == null) {
    // В чеке только весовое: копейку забирает цена за килограмм.
    for (var i = 0; i < items.length; i++) {
      if (i >= eligible.length || !eligible[i] || !items[i].measured) continue;
      final fit = _weighed(items[i], _kop(items[i].sum) + diff);
      if (fit == null) continue;
      return (
        items: [...items.take(i), ...fit, ...items.skip(i + 1)],
        eligible: [...eligible.take(i), for (final _ in fit) true, ...eligible.skip(i + 1)],
      );
    }
    return same;
  }
  final it = items[best];
  return (
    items: [
      ...items.take(best),
      if (it.quantity > 1) _priced(it, _kop(it.price), it.quantity - 1),
      _priced(it, _kop(it.price) + diff, 1),
      ...items.skip(best + 1),
    ],
    eligible: [...eligible.take(best), if (it.quantity > 1) true, true, ...eligible.skip(best + 1)],
  );
}

/// Подгоняет платежи под итог чека: касса отклоняет чек, если сумма
/// оплат не равна сумме позиций. Расхождения бывают двух видов:
///   • копейки от скидки в процентах (цена каждой позиции округлена) —
///     добавляем/снимаем их у самого крупного платежа;
///   • гость дал наличных больше (сдача) — в чек идёт только
///     причитающееся, лишнее снимаем сначала с наличных.
/// Недоплату больше рубля не «дорисовываем» — это ошибка ввода, и касса
/// честно откажет.
List<FiscalPayment> balancePayments(List<FiscalPayment> payments, double total) {
  double r(double v) => (v * 100).roundToDouble() / 100;
  final list = payments.map((p) => FiscalPayment(p.type, r(p.amount))).where((p) => p.amount > 0).toList();
  if (list.isEmpty) return list;
  var diff = r(total - list.fold<double>(0, (s, p) => s + p.amount));
  if (diff == 0) return list;
  if (diff < 0) {
    // Переплата: снимаем с наличных, потом с остальных (кроме предоплаты —
    // бонусы/сертификат списаны ровно на свою сумму).
    final order = [
      ...list.where((p) => p.type == 'cash'),
      ...list.where((p) => p.type != 'cash' && p.type != 'prepayment' && p.type != 'credit'),
      ...list.where((p) => p.type == 'prepayment' || p.type == 'credit'),
    ];
    var excess = -diff;
    final reduced = <FiscalPayment, double>{};
    for (final p in order) {
      if (excess <= 0) break;
      final cut = excess < p.amount ? excess : p.amount;
      reduced[p] = r(p.amount - cut);
      excess = r(excess - cut);
    }
    return list
        .map((p) => reduced.containsKey(p) ? FiscalPayment(p.type, reduced[p]!) : p)
        .where((p) => p.amount > 0)
        .toList();
  }
  if (diff <= 1) {
    var maxIdx = 0;
    for (var i = 1; i < list.length; i++) {
      if (list[i].amount > list[maxIdx].amount) maxIdx = i;
    }
    list[maxIdx] = FiscalPayment(list[maxIdx].type, r(list[maxIdx].amount + diff));
  }
  return list;
}

class FiscalReceiptResult {
  final bool success;
  final String? fiscalDocumentNumber; // ФД №
  final String? fiscalSign; // ФПД
  final String? fnNumber; // номер фискального накопителя
  final String? receiptUrl; // ссылка на электронный чек для гостя

  /// Время чека по часам кассы: ГГГГММДДTЧЧММ — как в QR-коде чека. null —
  /// касса его не сообщила.
  final String? fiscalTime;
  final String? errorMessage;

  /// true — касса приняла чек в обработку, но итоговые ФД/ФПД ещё не
  /// подтверждены (кассир не обязан ждать до бесконечности на экране
  /// оплаты). Это не ошибка: чек всё равно фискализируется, просто
  /// асинхронно — см. опрос статуса в [AtolCloudKassaService].
  final bool pending;

  /// true — до кассы не достучались (нет интернета, касса выключена). Чек
  /// не пробит и не отклонён — его можно отправить позже ([FiscalQueue]).
  final bool unreachable;

  /// true — чек поставлен в очередь и уйдёт в кассу сам, когда она станет
  /// доступна.
  final bool queued;

  const FiscalReceiptResult.queued()
      : success = true,
        queued = true,
        unreachable = false,
        pending = true,
        errorMessage = null,
        fiscalDocumentNumber = null,
        fiscalSign = null,
        fnNumber = null,
        fiscalTime = null,
        receiptUrl = null;

  const FiscalReceiptResult.unreachable(this.errorMessage)
      : success = false,
        unreachable = true,
        queued = false,
        fiscalDocumentNumber = null,
        fiscalSign = null,
        fnNumber = null,
        fiscalTime = null,
        receiptUrl = null,
        pending = false;

  const FiscalReceiptResult.success({
    this.fiscalTime,
    this.fiscalDocumentNumber,
    this.fiscalSign,
    this.fnNumber,
    this.receiptUrl,
    this.pending = false,
  })  : success = true,
        unreachable = false,
        queued = false,
        errorMessage = null;

  const FiscalReceiptResult.failure(this.errorMessage)
      : success = false,
        unreachable = false,
        queued = false,
        fiscalDocumentNumber = null,
        fiscalSign = null,
        fnNumber = null,
        fiscalTime = null,
        receiptUrl = null,
        pending = false;
}

/// Время чека из ответа кассы («26.12.2026 21:07:11», «2026-12-26T21:07:11+03:00»,
/// «20261226T210711») → «20261226T2107» — по часам самой кассы.
String? fiscalTimeOf(Object? v) {
  final s = '${v ?? ''}'.trim();
  final ru = RegExp(r'^(\d{2})\.(\d{2})\.(\d{4})[ T](\d{2}):(\d{2})').firstMatch(s);
  if (ru != null) return '${ru[3]}${ru[2]}${ru[1]}T${ru[4]}${ru[5]}';
  final iso = RegExp(r'^(\d{4})-?(\d{2})-?(\d{2})[ T](\d{2}):?(\d{2})').firstMatch(s);
  return iso == null ? null : '${iso[1]}${iso[2]}${iso[3]}T${iso[4]}${iso[5]}';
}
