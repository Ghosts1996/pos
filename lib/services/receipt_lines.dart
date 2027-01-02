import '../models/delivery_status.dart';
import '../models/fiscal_receipt.dart';
import '../models/marking_code.dart';
import '../models/menu_models.dart';
import '../models/session_model.dart';
import '../utils/hourly.dart';
import '../utils/promo_policy.dart';
import '../utils/service_charge.dart';
import '../utils/table_deposit.dart';
import '../utils/weighed.dart';
import '../build_info.dart';
import 'chestny_znak_service.dart';
import 'keg_service.dart';
import 'kassa_service.dart';
import 'piot_service.dart';

/// Строки кассового чека по счёту: цена со скидкой, НДС и предмет расчёта из
/// карточки блюда, вес — в килограммах, пиво из кеги — в литрах, бутылка с
/// кодом «Честного знака» — отдельной строкой.
///
/// Одно место для экрана оплаты и чеков доставки: раньше чек доставки касса
/// собирала отдельно и отсканированный код бутылки в него не попадал.
class ReceiptLines {
  final List<FiscalReceiptItem> items;

  /// Можно ли дать скидку на строку (не кальяны и не табак — 15-ФЗ).
  final List<bool> discountable;
  const ReceiptLines(this.items, this.discountable);

  /// [gtins] — код товара (14 цифр) у маркированных позиций: идёт в чек в
  /// режиме общепита и у бутылки, которую не отсканировали.
  static ReceiptLines of(
    SessionModel s, {
    required MenuItem? Function(String id) menuOf,
    Iterable<AttachedMarkingCode> codes = const [],
    List<Keg> kegs = const [],
    Map<String, String> gtins = const {},
  }) {
    // Каждая маркированная штука — своей строкой: один код на несколько
    // единиц ФФД не разрешает. Общий запас на позицию: у неё может быть
    // несколько строк (разные добавки), а код уходит в чек один раз.
    final pools = <String, List<AttachedMarkingCode>>{};
    for (final c in codes) {
      if (c.menuItemId.isNotEmpty) pools.putIfAbsent(c.menuItemId, () => []).add(c);
    }
    final discountK = 1 - s.discountPercent / 100;
    final items = <FiscalReceiptItem>[];
    final free = <bool>[];
    for (final line in s.orderItems) {
      if (line.qty <= 0) continue;
      final m = menuOf(line.menuItemId);
      final entity = entityOfLine(line);
      final def = entity == '2' ? kassa2DefaultVat : kassaDefaultVat;
      final own = m?.vat ?? '';
      final vat = own.isEmpty ? def : FiscalVatRateX.fromId(own, fallback: def);
      final fee = line.menuItemId == kDeliveryFeeItemId;
      final service = fee || kSaasMode && (ServiceCharge.isLine(line) || TableDeposit.isLine(line) || HourlyLines.isService(line));
      final subject = service ? FiscalPaymentObject.service : FiscalPaymentObjectX.fromId(m?.fiscalSubject);
      final full = fee || PromoPolicy.restricted(line);
      final price = full ? line.price : double.parse((line.price * discountK).toStringAsFixed(2));
      final name = fiscalNameOf(line, m);
      void add(double price, double qty, {String? code, MarkingPermit? permit, String unit = '', bool horeca = false}) {
        items.add(FiscalReceiptItem(
          name: name,
          price: price,
          quantity: qty,
          vat: vat,
          paymentObject: subject,
          markingCode: code,
          markingPermit: permit,
          horeca: horeca,
          entity: entity,
          unit: unit,
          src: kSaasMode ? line.lineId : '',
        ));
        free.add(!full);
      }

      double per(double amount) => (price / amount * 100).roundToDouble() / 100;
      double round3(double v) => double.parse(v.toStringAsFixed(3));
      // Разливное пиво: порция из кеги на кране — мерный маркированный товар.
      final keg = kegs.isEmpty ? null : kegForItem(kegs, line.menuItemId);
      if (keg != null) {
        final liters = keg.portions[line.menuItemId]!;
        // Общепит: код кеги передают один раз, когда ставят её на кран; в
        // чеке — код товара и литры.
        final gtin = czHoreca ? MarkingCode.tryParse(keg.code)?.gtin ?? '' : '';
        add(per(liters), round3(liters * line.qty),
            code: gtin.length == 14 ? gtin : keg.code, unit: 'l', horeca: gtin.length == 14);
        continue;
      }
      final pool = pools[line.menuItemId] ?? const <AttachedMarkingCode>[];
      final marked = pool.take(line.qty).toList();
      if (marked.isNotEmpty) pool.removeRange(0, marked.length);
      var rest = line.qty;
      for (final c in marked) {
        // Товар списан при приёмке — код упаковки второй раз не передаём.
        if (czHoreca && !c.code.tobacco) continue;
        add(price, 1, code: c.code.forKkt, permit: c.permit);
        rest--;
      }
      if (rest <= 0) continue;
      final kg = kSaasMode ? weightKgOf(line.mods) : 0.0;
      if (kg > 0) {
        add(per(kg), round3(kg * rest), unit: 'kg');
        continue;
      }
      final gtin = gtins[line.menuItemId] ?? marked.map((c) => c.code.gtin).where((g) => g.length == 14).firstOrNull ?? '';
      gtin.isEmpty ? add(price, rest.toDouble()) : add(price, rest.toDouble(), code: gtin, horeca: true);
    }
    return ReceiptLines(items, free);
  }
}

/// Чем гость платит по счёту — без чаевых: они не выручка и в кассовый чек
/// не входят.
class CheckMoney {
  final double cash;

  /// Картой, с терминала, по QR, с телефона гостя.
  final double card;

  /// Предоплата брони, по которой уже пробит чек «аванс».
  final double advance;

  /// Гость заплатил агрегатору, а чек по договору пробивает заведение.
  final double aggregator;

  /// «За счёт заведения» и бонусы своей программы — это скидка в цене.
  final double comp, bonus;

  /// С депозита гостя (зачёт аванса) и в долг (постоплата).
  final double deposit, debt;

  /// Закрывают без оплаты.
  final bool none;

  /// Гость ещё не решил, чем платит: «передача в кредит».
  final bool credit;

  const CheckMoney({
    this.cash = 0,
    this.card = 0,
    this.advance = 0,
    this.aggregator = 0,
    this.comp = 0,
    this.bonus = 0,
    this.deposit = 0,
    this.debt = 0,
    this.none = false,
    this.credit = false,
  });
}

/// Кассовый чек по счёту и тому, чем за него платят. Сумма строк всегда
/// равна сумме оплат — иначе касса чек отклонит.
FiscalReceipt buildCheck(
  SessionModel s, {
  required MenuItem? Function(String id) menuOf,
  required CheckMoney money,
  Iterable<AttachedMarkingCode> codes = const [],
  List<Keg> kegs = const [],
  Map<String, String> gtins = const {},
  String contact = '',
}) {
  final lines = ReceiptLines.of(s, menuOf: menuOf, codes: codes, kegs: kegs, gtins: gtins);
  var items = lines.items;
  var free = lines.discountable;
  // Копейки от процентной скидки: сумма строк — ровно счёт, который платит гость.
  if (kSaasMode) {
    final fit = alignToTotal(items, free, s.totalWithDiscount);
    items = fit.items;
    free = fit.eligible;
  }
  // Бонусы и «за счёт заведения» — скидка в цене позиций (54-ФЗ), а не оплата
  // «предоплатой» или «встречным предоставлением». Что не поместилось в
  // разрешённые позиции — отдельной оплатой.
  var comp = money.comp, bonus = money.bonus;
  if (kSaasMode && !money.none) {
    final spread = spreadDiscount(items, free, bonus + comp);
    items = spread.items;
    bonus = spread.rest > comp ? spread.rest - comp : 0;
    comp = spread.rest > comp ? comp : spread.rest;
  }
  final draft = FiscalReceipt(receiptId: s.id, items: items, payments: const []);
  final pays = balancePayments([
    if (money.none)
      FiscalPayment('other', s.totalWithDiscount)
    else if (money.credit)
      FiscalPayment('credit', draft.total)
    else ...[
      if (money.cash > 0.004) FiscalPayment('cash', money.cash),
      if (money.card > 0.004) FiscalPayment('card', money.card),
      if (money.advance > 0.004) FiscalPayment('prepayment', money.advance),
      if (money.aggregator > 0.004) FiscalPayment('card', money.aggregator),
      if (comp > 0) FiscalPayment('other', comp),
      if (bonus > 0) FiscalPayment('prepayment', bonus),
      if (money.deposit > 0.004) FiscalPayment('prepayment', money.deposit),
      if (money.debt > 0.004) FiscalPayment('credit', money.debt),
    ],
  ], draft.total);
  final who = s.employeeName.trim();
  return FiscalReceipt(
    receiptId: s.id,
    items: items,
    payments: pays.isEmpty ? [FiscalPayment('cash', draft.total)] : pays,
    buyerContact: contact,
    // Кассир (тег 1021) — сотрудник чека; не «Приложение гостя» и не «Киоск».
    cashier: kSaasMode && !const {'Приложение гостя', 'Киоск'}.contains(who) ? who : '',
  );
}
