import 'dart:async';

import 'package:flutter/material.dart';
import '../../services/staff_perms.dart';
import 'package:flutter/services.dart';
import '../../theme/app_colors.dart';
import '../../models/session_model.dart';
import '../../models/aggregator.dart';
import '../../services/audit_log_service.dart';
import '../../services/keg_service.dart';
import '../../services/bill_receipt.dart';
import '../../services/fiscal_hub.dart';
import '../../services/receipt_lines.dart';
import '../../widgets/mark_scan_card.dart';
import '../../services/fiscal_failed.dart';
import '../../services/fiscal_queue.dart';
import '../../services/live_integrations.dart';
import '../../services/firestore_service.dart';
import '../../models/terminal_bank.dart';
import '../../services/payment_terminal_service.dart';
import '../../utils/cash_notes.dart';
import '../../utils/sale_kind.dart';
import '../../services/receipt_toggles.dart';
import '../../services/printer_service.dart';
import '../../services/kassa_service.dart';
import '../../services/delivery_fiscal_service.dart';
import '../../utils/phone_utils.dart';
import '../../services/chestny_znak_service.dart';
import '../../services/venue_service.dart';
import '../../services/app_scope.dart';
import '../../models/fiscal_receipt.dart';
import '../../build_info.dart';
import '../../services/app_lock.dart';
import '../../utils/adaptive.dart';
import '../../utils/table_label.dart';
import '../../utils/promo_policy.dart';
import '../../utils/constants.dart';
import '../../services/guest_link_service.dart';
import '../../services/guest_receipt.dart';
import '../../services/people_directory.dart';
import '../../services/referral_service.dart';
import '../../widgets/terminal_link_card.dart';
import '../../widgets/shift_for_payment.dart';
import '../../widgets/printer_issue_snack.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/bonus_redeem_panel.dart';
import '../../widgets/hall_table_art.dart';
import '../../models/client_models.dart';
import '../../services/wallet_service.dart';
import '../../widgets/wallet_widgets.dart';
import '../../theme/app_theme.dart';
import '../../utils/table_deposit.dart';
import '../../services/terminal_held.dart';
import '../../services/tips_service.dart';
import '../../utils/human_error.dart';
import '../../utils/checkout_checks.dart';
import '../../utils/terminal_charge.dart';
import '../../utils/parse.dart';
import '../../utils/money.dart';

/// Экран оплаты гостя — открывается по кнопке "Закрыть стол". Позволяет
/// разбить сумму на наличные / карту / терминал / агрегатор доставки / за
/// счёт заведения,
/// указать контакт гостя, напечатать чек на принтере и отправить
/// фискальный чек в онлайн-кассу (Настройки → Интеграции).
/// Первое нажатие на поле способа оплаты при раздельной оплате: в других
/// полях уже вписано [typedOthers] из [due] — вернуть остаток для этого
/// поля. null — вписано ноль или вся сумма: тогда сумма переезжает целиком.
double? splitRestOnReveal(double due, double typedOthers) {
  if (typedOthers <= 0.004) return null;
  final rest = due - typedOthers;
  return rest > 0.004 ? double.parse(rest.toStringAsFixed(2)) : null;
}

class PaymentScreen extends StatefulWidget {
  final SessionModel session;

  /// Депозит стола (SaaS): минимальная сумма заказа — для подсказки кассиру.
  final double tableDeposit;

  /// Кто закрывает счёт — для прав сотрудника (SaaS).
  final String employeeId;
  final String employeeName;
  const PaymentScreen(
      {super.key, required this.session, this.tableDeposit = 0, this.employeeId = '', this.employeeName = ''});

  @override
  State<PaymentScreen> createState() => _PaymentScreenState();
}

/// Один способ оплаты на экране: подпись, контроллер суммы и фокус-нода,
/// нужная, чтобы отследить первое нажатие на поле.
class _PaymentMethod {
  final String label;
  final TextEditingController controller;
  final FocusNode focusNode;
  _PaymentMethod(this.label)
      : controller = TextEditingController(text: '0'),
        focusNode = FocusNode();

  double parse() =>
      parseNumber(
        controller.text.replaceAll(',', '.').replaceAll(' ', ''),
      ) ??
      0;

  void dispose() {
    controller.dispose();
    focusNode.dispose();
  }
}

class _PaymentScreenState extends State<PaymentScreen> {
  final _fs = FirestoreService();

  /// Два юрлица (SaaS): чеки, которые уже пробились на этом экране. Если
  /// касса второго юрлица отказала, повторное «Оплатить» не пробивает чек
  /// первого юрлица второй раз — только тот, что не прошёл.
  final Map<String, FiscalReceipt> _fiscalSentParts = {};

  late final _PaymentMethod _cash;
  late final _PaymentMethod _card;
  late final _PaymentMethod _terminal;
  late final _PaymentMethod _comp;

  /// Оплачено через агрегатор доставки (Яндекс Еда, Купер, Мегамаркет):
  /// гость уже заплатил в его приложении, деньги переведёт агрегатор.
  /// Поле есть, только если агрегатор подключён в «Интеграциях».
  late final _PaymentMethod _agg;

  /// С депозита гостя и в долг (SaaS, «Депозиты и долги»): поля есть, если
  /// функции включены; видны — когда выбран гость.
  late final _PaymentMethod _depM;
  late final _PaymentMethod _debtM;
  late final List<_PaymentMethod> _methods;

  /// Гость чека — живьём: депозит и долг на экране всегда актуальные.
  ClientProfile? _guest;
  StreamSubscription<dynamic>? _guestSub;

  /// Кто из администраторов разрешил «в долг» (PIN).
  String? _debtApprovedBy;

  /// Погасить долг вместе со счётом: сумма и чем.
  bool _repay = false;
  final _repayCtrl = TextEditingController();
  String _repayMethod = 'cash';

  bool get _walletOn => kSaasMode && !_training && (WalletSettings.depositsOn || WalletSettings.debtsOn);
  bool get _showDep =>
      WalletSettings.depositsOn && _guest != null && (_guest!.depositBalance > 0.004 || _depM.parse() > 0);
  bool get _showDebt => WalletSettings.debtsOn && _guest != null;
  double get _depAmount => _closeWithoutPayment || !_walletOn ? 0 : _depM.parse();
  double get _debtAmount => _closeWithoutPayment || !_walletOn ? 0 : _debtM.parse();
  double get _repayAmount =>
      !_repay || _closeWithoutPayment || _guest == null ? 0 : WalletSettings.cleanMoney(_repayCtrl.text);

  /// Почему нельзя провести оплату с депозита/в долг/погашение (null — можно).
  String? get _walletProblem {
    if (!_walletOn) return null;
    final p = walletPaymentProblem(
      guest: _guest,
      deposit: _depAmount,
      debt: _debtAmount,
      canGiveDebt: true, // PIN администратора спросим при «Оплатить»
    );
    if (p != null) return p;
    if (_repay && _guest != null) {
      final r = _repayAmount;
      if (r <= 0) return 'Укажите, сколько гость гасит долга';
      if (r > _guest!.debtBalance + 0.004)
        return 'Долг гостя — ${walletRub(_guest!.debtBalance)}, больше погасить нельзя';
      if (_debtAmount > 0.004) return 'Нельзя одновременно отдать в долг и гасить долг';
    }
    return null;
  }

  void _watchGuest(String uid) {
    if (!_walletOn || uid.isEmpty || _guest?.uid == uid) return;
    _guestSub?.cancel();
    _guestSub = AppScope.loyaltyCol('clients').doc(uid).snapshots().listen((d) {
      if (!mounted || !d.exists) return;
      setState(() => _guest = ClientProfile.fromDoc(d));
    }, onError: (Object _) {});
  }

  /// Подключённые агрегаторы — как были на момент открытия окна.
  /// Заказ пришёл из Яндекс Еды или Купера, а в «Интеграциях» кассы агрегатор
  /// не отмечен — способ оплаты всё равно нужен: гость уже заплатил ему.
  late final List<AggregatorSettings> _aggregators = [
    ...enabledAggregators,
    if (kSaasMode && widget.session.payMethod == 'aggregator' && aggregatorById(widget.session.source) == null)
      if (Aggregator.byId(widget.session.source) != null)
        AggregatorSettings(id: widget.session.source, enabled: true),
  ];

  /// Через какой агрегатор оплачен заказ. Подключён один — выбран сразу.
  String _aggId = '';

  AggregatorSettings? get _aggChoice {
    for (final a in _aggregators) {
      if (a.id == _aggId) return a;
    }
    return null;
  }

  /// Проведено через агрегатор (без «закрыть без оплаты»).
  double get _aggAmount => _closeWithoutPayment ? 0 : _agg.parse();

  /// Чек покупателю пробивает сам агрегатор — касса свой не пробивает,
  /// иначе продажа попала бы в налоговую дважды.
  bool get _aggIssuesReceipt => _aggAmount > 0.004 && (_aggChoice?.aggregatorIssuesReceipt ?? false);

  /// Почему через агрегатор пока нельзя провести оплату (null — можно).
  String? get _aggProblem => aggregatorPaymentProblem(
        amount: _aggAmount,
        choice: _aggChoice,
        otherPaid: _revenueCash + _revenueCard + _revenueTerminal + _comp.parse() + _bonusPaid,
      );

  // Поля, в которые уже перенесена сумма первым тапом (после этого поле
  // становится редактируемым — второй тап откроет клавиатуру).
  final Set<_PaymentMethod> _revealed = {};

  // Поля, в которых уже открывалась клавиатура хотя бы раз — чтобы
  // выделение текста (для замены одной цифрой) срабатывало только при
  // самом первом открытии клавиатуры, а не при каждом повторном тапе.
  final Set<_PaymentMethod> _editingStarted = {};

  final _contactCtrl = TextEditingController();

  /// Почту в чеке кассир правил сам — из профиля гостя уже не подставляем.
  bool _contactTyped = false;

  // Бонусы и сертификат уменьшают сумму к оплате ДО распределения по
  // способам оплаты: это уже оплаченные ранее деньги, а не выручка смены.
  // В чек они уходят в поле "за счёт заведения" (paymentComp), чтобы итог
  // сходился и X-отчёт не показывал недостачу.
  late double _bonusPaid = _usable(widget.session.bonusHold);
  late BonusHold? _hold = widget.session.bonusHold;

  /// Бонусы, уже списанные в счёт чека. Пока оплату не закончили, из счёта
  /// могли убрать блюда — больше, чем можно закрыть бонусами, не зачитываем:
  /// такие вернутся гостю.
  double _usable(BonusHold? h) {
    final s = widget.session;
    return h == null || h.amount > toKop(s.promoBase * (1 - s.discountPercent / 100)) + 0.005 ? 0 : h.amount;
  }
  String _clientUid = '';

  /// Оплата проведена — списанные бонусы/сертификаты возврату не подлежат.
  bool _paidDone = false;

  /// Есть что возвращать, если кассир уйдёт с экрана, не оплатив.
  bool get _hasPendingRedemptions => !_paidDone && _bonusPaid > 0;

  bool _closeWithoutPayment = false;
  /// В SaaS тумблеры чека помнят, как их оставили на этом устройстве.
  static bool _remembered(String key, bool byDefault) =>
      kSaasMode ? ReceiptToggles.get(key, byDefault: byDefault) : byDefault;

  void _flip(String key, bool value, bool byDefault, VoidCallback apply) {
    setState(apply);
    if (kSaasMode) unawaited(ReceiptToggles.set(key, value, byDefault: byDefault));
  }

  bool _printReceipt = _remembered(ReceiptToggles.printed, false);

  /// Пробитый онлайн-кассой чек (SaaS) — его ФН/ФД/ФП и QR печатаются на
  /// бумажной копии.
  FiscalReceiptResult? _lastFiscal;

  /// Касса подключена — чек пробивается по умолчанию: по 54-ФЗ он нужен
  /// при каждой оплате. Без кассы тумблер выключен. Как и «Закрыть без
  /// оплаты», действует на один этот счёт: выключили — следующий чек снова
  /// пробьётся.
  bool _printFiscalReceipt = kassaService.isAvailable;
  bool _kassaOn = kassaService.isAvailable;

  Timer? _kassaLater;

  /// Онлайн-кассу подключили (или настройки дошли), пока экран открыт.
  void _kassaChanged() {
    if (!mounted || kassaService.isAvailable == _kassaOn) return;
    if (_busy) {
      // Идёт оплата — тумблер под рукой не меняем, но и не забываем.
      _kassaLater?.cancel();
      _kassaLater = Timer(const Duration(seconds: 1), _kassaChanged);
      return;
    }
    setState(() => _printFiscalReceipt = _kassaOn = kassaService.isAvailable);
  }

  /// Учебный режим (SaaS): чек закрывает стажёр. Ни фискального чека, ни
  /// терминала банка, ни бонусов гостя, ни списания склада — только тренировка.
  late final bool _training = kSaasMode && (AppLock.instance.employee?.trainee ?? false);

  /// Кальяны — отдельным бумажным чеком. По умолчанию — как в
  /// «Интеграциях», но кассир переключает для этого счёта: гости просят то
  /// один общий чек, то раздельные.
  bool _splitHookah = _remembered(ReceiptToggles.splitHookah, printHookahSeparately);

  /// В счёте есть и кальяны, и что-то ещё — только тогда есть что делить.
  bool get _mixedCheck {
    final items = widget.session.orderItems;
    return items.any((i) => i.effectiveKind == SaleKind.hookah) && items.any((i) => i.effectiveKind != SaleKind.hookah);
  }

  bool _busy = false;
  bool _terminalBusy = false;

  /// Через какие банки прошли оплаты кнопкой «Терминал» в этом чеке.
  final Set<String> _terminalBanks = {};

  /// Сколько уже списано кнопкой терминала на этом экране — деньги гостя,
  /// они должны остаться в «Оплате с терминала», что бы кассир ни нажимал.
  double _terminalCharged = 0;

  /// Безнал, который уже получен: СБП гостя со стола и оплаты терминалом.
  double get _terminalReceived => terminalReceived(due: _due, guestPaid: _guestPaid, charged: _terminalCharged);

  /// С терминала списали, а чек ещё не закрыт — уходить с экрана опасно.
  bool get _terminalPending => !_paidDone && _terminalCharged > 0.004;

  /// В поле терминала меньше, чем уже получено безналом, — чек не сойдётся
  /// с выпиской банка.
  bool get _terminalShort {
    if (_closeWithoutPayment) return false;
    final must = _terminalReceived < _due ? _terminalReceived : _due;
    return _terminal.parse() < must - 0.004;
  }

  /// Банк для чека: что вернул терминал, а если сумму вписали руками и
  /// в заведении один терминал — его банк. Оплата гостя со стола пришла не
  /// через терминал, а через банк онлайн-оплаты, — так и пишем.
  String get _terminalBankLabel {
    final labels = [if (_guestPaid > 0.004) 'Онлайн-оплата', ..._terminalBanks];
    if (labels.isNotEmpty) return labels.join(', ');
    final t = paymentTerminalService;
    if (t is ManualTerminalService && t.banks.length == 1) {
      return TerminalBank.label(t.banks.first, other: t.otherName);
    }
    return '';
  }

  /// Сумма, которую ещё нужно взять с гостя: счёт со скидкой минус
  /// списанные бонусы и сертификат.
  double get _total {
    final rest = toKop(widget.session.totalWithDiscount - _bonusPaid);
    return rest < 0 ? 0 : rest;
  }

  /// Чаевые, которые гость попросил добавить к счёту (из приложения) или
  /// которые кассир добавил здесь же. Берутся вместе с оплатой, но в
  /// выручку, фискальный чек и начисление бонусов не входят.
  List<TipModel> _tips = const [];
  StreamSubscription<List<TipModel>>? _tipsSub;
  double get _tipsTotal => _closeWithoutPayment ? 0 : _tips.fold(0.0, (a, t) => a + t.amount);

  /// Всего взять с гостя: счёт + чаевые.
  double get _due => toKop(_total + _tipsTotal);

  /// Сколько ещё можно оплатить бонусами: только позиции без табака.
  double get _bonusLimit {
    final s = widget.session;
    final base = toKop(s.promoBase * (1 - s.discountPercent / 100) - _bonusPaid);
    return base < 0 ? 0 : base;
  }

  /// Чаевые берутся из живых денег — наличных, карты, терминала. «За счёт
  /// заведения» чаевые оплатить не может: это не деньги гостя.
  bool get _tipsCovered => _tipsSplit.uncovered < 0.005;

  /// Из каких денег взяты чаевые — см. splitTips.
  ({double cash, double card, double terminal, double uncovered}) get _tipsSplit => splitTips(
        tips: _tipsTotal,
        cash: _cashNet,
        card: _card.parse(),
        terminal: _terminal.parse(),
      );

  @override
  void initState() {
    super.initState();
    LiveIntegrations.changes.addListener(_kassaChanged);
    _cash = _PaymentMethod('Наличными:');
    _card = _PaymentMethod('Банковской картой:');
    _terminal = _PaymentMethod('Оплата с терминала:');
    _comp = _PaymentMethod('За счёт заведения:');
    _agg = _PaymentMethod(_aggregators.length == 1 ? '${_aggregators.first.label}:' : 'Через агрегатор:');
    if (_aggregators.length == 1) _aggId = _aggregators.first.id;
    _depM = _PaymentMethod('С депозита гостя:');
    _debtM = _PaymentMethod('В долг:');
    _methods = [
      _cash,
      _card,
      _terminal,
      if (_aggregators.isNotEmpty) _agg,
      if (_walletOn && WalletSettings.depositsOn) _depM,
      if (_walletOn && WalletSettings.debtsOn) _debtM,
      _comp,
    ];
    _repayCtrl.addListener(() => setState(() {}));

    // По умолчанию вся сумма — наличными: сотрудник просто переносит часть
    // на другой способ оплаты, если гость платит смешанно (как на кассе Restik).
    // Что гость уже оплатил по СБП со стола — сразу в «Оплату с терминала».
    _guestPaid = widget.session.guestPaidTotal;
    if (_hold != null) {
      _clientUid = _hold!.uid;
      if (_bonusPaid <= 0) unawaited(GuestLinkService().releaseBonuses(widget.session.id).catchError((Object _) => 0.0));
    }
    _defaultSplit(_total);
    _sessionSub = _fs.sessionStream(widget.session.id).listen((s) {
      if (!mounted || s == null) return;
      // Бонусы в счёт этого чека списали или вернули на другой кассе.
      if (!_busy && !_paidDone && s.billReceiptNo >= _billNo) {
        final b = BillReceipt.of(s.billReceipt);
        if (b?.at != _bill?.at) {
          setState(() {
            _bill = b;
            _billNo = s.billReceiptNo;
          });
        }
      }
      final held = _paidDone || _busy ? _bonusPaid : _usable(s.bonusHold);
      if ((s.guestPaidTotal - _guestPaid).abs() < 0.005 && (held - _bonusPaid).abs() < 0.005) return;
      setState(() {
        _guestPaid = s.guestPaidTotal;
        _bonusPaid = held;
        _hold = s.bonusHold;
        if (_hold != null) _clientUid = _hold!.uid;
        _followDue();
      });
    }, onError: (_) {});

    for (final m in _methods) {
      m.controller.addListener(() => setState(() {}));
    }
    if (kSaasMode && !_training) unawaited(_offerHeld());

    _tipsSub = TipsService.instance.sessionTipsStream(widget.session.id).listen((all) {
      if (!mounted) return;
      setState(() {
        _tips = all.where((t) => t.onBill).toList();
        // Пока кассир ничего не трогал руками, сумма «наличными» следит за
        // итогом: гость добавил чаевые из приложения — поле уже с ними.
        _followDue();
      });
    }, onError: (_) {});

    // Заказ доставки/с собой: телефон гостя уже есть — электронный чек
    // уйдёт ему (при оплате онлайн это обязательно по 54-ФЗ).
    // В SaaS в поле — только почта, номер уходит в кассу сам (_fiscalContact).
    if (!kSaasMode && widget.session.customerPhone.isNotEmpty) {
      final p = normalizePhone(widget.session.customerPhone);
      _contactCtrl.text = isValidRuPhone(p) ? '+$p' : widget.session.customerPhone;
    }

    if (kSaasMode) People.instance.addListener(_fillEmail);

    // Гость из приложения, сидящий за этим чеком, — нужен для
    // бонусов и реферальной программы. Если приложения у гостя нет,
    // панель бонусов просто предложит найти его по телефону.
    // Переоткрытый чек: гость уже ушёл от стола, но кешбэк и бонусы — его.
    final link = GuestLinkService();
    link
        .findBySession(widget.session.id)
        .then((found) async =>
            found ??
            (widget.session.loyaltyClientUid.isEmpty ? null : await link.profileOnce(widget.session.loyaltyClientUid)))
        .then((profile) {
      if (profile == null || !mounted) return;
      _watchGuest(profile.uid);
      if (kSaasMode) _fillEmail(profile.uid);
      setState(() {
        _clientUid = profile.uid;
        // Телефон гостя уже известен приложению — не заставляем кассира
        // набирать его вручную ещё раз на чеке.
        if (!kSaasMode && _contactCtrl.text.isEmpty && profile.phone.isNotEmpty) {
          _contactCtrl.text = profile.phone;
        }
      });
    });
  }

  /// Терминал уже списал деньги по этому счёту, а чек тогда не закрыли
  /// (касса перезапустилась, кассир вышел) — второй раз их не берём.
  Future<void> _offerHeld() async {
    final held = await TerminalHeld.of(widget.session.id);
    if (held == null || !mounted || _terminalCharged > 0 || _paidDone) return;
    final sum = '${_fmt(held.amount)} ${AppConstants.currencySymbol}';
    final at = '${held.at.hour.toString().padLeft(2, '0')}:${held.at.minute.toString().padLeft(2, '0')}';
    final take = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        icon: Icon(Icons.credit_score, color: AppColors.success),
        title: const Text('Гость уже заплатил'),
        content: Text('В $at с терминала списано $sum, а чек не закрыли. Второй раз деньги не берите.\n\n'
            'Если операцию на терминале отменили и деньги вернули — нажмите «Деньги вернули».'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Деньги вернули')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text('Зачесть $sum')),
        ],
      ),
    );
    if (take == false) await TerminalHeld.clear(widget.session.id);
    if (take != true || !mounted) return;
    setState(() {
      _terminalCharged = held.amount;
      _terminalBanks.addAll(held.banks);
      _defaultSplit(_due);
    });
  }

  /// Оплачено гостем по СБП со стола — деньги уже на счёте заведения.
  double _guestPaid = 0;
  StreamSubscription<SessionModel?>? _sessionSub;

  /// Способ, выбранный плиткой: на нём вся сумма. Счёт изменился (гость
  /// добавил чаевые) — сумма меняется вместе с ним. Вписали руками — null.
  _PaymentMethod? _chosen;

  void _followDue() {
    final m = _chosen;
    if (m != null) {
      _spread(m);
    } else if (_revealed.isEmpty) {
      _defaultSplit(_due);
    }
  }

  /// Вся сумма — одним способом; полученное безналом остаётся в терминале.
  void _spread(_PaymentMethod m) {
    final got = _terminalReceived;
    final rest = _due > got ? toKop(_due - got) : 0.0;
    for (final x in _methods) {
      final sum = (x == _terminal ? got : 0.0) + (x == m ? rest : 0.0);
      x.controller.text = _fmt(toKop(sum));
    }
  }

  void _choose(_PaymentMethod m) => setState(() {
        _chosen = m;
        // Наличные по умолчанию — подсказка кассы, а не вписанные деньги.
        _revealed
          ..clear()
          ..addAll([if (m != _cash) m]);
        _editingStarted.clear();
        _spread(m);
      });

  /// Единственный способ, на котором сейчас вся сумма; несколько — null.
  _PaymentMethod? get _single {
    final used = _methods.where((m) => m.parse() > 0.004).toList();
    return used.isEmpty ? (_chosen ?? _cash) : (used.length == 1 ? used.first : null);
  }

  /// Поля сумм нужны, когда платят несколькими способами или не деньгами;
  /// открыл их сам — касса запомнит.
  late bool _fieldsOpen = _remembered(ReceiptToggles.fields, false);
  bool get _fieldsNeeded {
    final m = _single;
    return m == null || m == _comp || m == _depM || m == _debtM || _showDep || (m == _agg && _aggregators.length > 1);
  }

  bool get _showFields => !kSaasMode || _fieldsOpen || _fieldsNeeded;

  /// Раскладка по умолчанию: полученное безналом (СБП гостя со стола,
  /// оплаты терминалом) — терминалом, остальное наличными.
  void _defaultSplit(double due) {
    final got = _terminalReceived;
    _terminal.controller.text = got > 0.004 ? _fmt(got) : '0';
    _cash.controller.text = _fmt(due > got ? due - got : 0);
    _card.controller.text = '0';
    _comp.controller.text = '0';
    _agg.controller.text = '0';
    // SaaS: заказ пришёл из Яндекс Еды / Купера — гость уже заплатил
    // агрегатору: вся сумма сразу «через агрегатор».
    final src = widget.session.source;
    if (kSaasMode && _aggregators.any((a) => a.id == src)) {
      _aggId = src;
      _cash.controller.text = '0';
      _agg.controller.text = _fmt(due > got ? due - got : 0);
    }
  }

  /// Почта из профиля гостя — в поле чека (SaaS). Справочник может ответить
  /// позже, чем открылся экран: спрашиваем ещё раз, когда он обновится.
  void _fillEmail([String? uid]) {
    if (!mounted || _contactTyped || _contactCtrl.text.isNotEmpty) return;
    final id = uid ?? _clientUid;
    final email = id.isEmpty ? '' : Pd.guestEmail(id);
    if (email.isNotEmpty) _contactCtrl.text = email;
  }

  /// Кому касса отправит электронный чек: почта, а у доставки без почты —
  /// номер гостя (при оплате через интернет контакт обязателен, 54-ФЗ).
  String get _fiscalContact {
    final v = _contactCtrl.text.trim();
    if (!kSaasMode || v.isNotEmpty) return v;
    final p = normalizePhone(widget.session.customerPhone);
    return isValidRuPhone(p) ? '+$p' : '';
  }

  @override
  void dispose() {
    LiveIntegrations.changes.removeListener(_kassaChanged);
    _kassaLater?.cancel();
    _sessionSub?.cancel();
    _tipsSub?.cancel();
    _guestSub?.cancel();
    _repayCtrl.dispose();
    // _agg, _depM, _debtM — и когда их нет в _methods.
    for (final m in {..._methods, _agg, _depM, _debtM}) {
      m.dispose();
    }
    if (kSaasMode) People.instance.removeListener(_fillEmail);
    _contactCtrl.dispose();
    super.dispose();
  }

  /// Возвращает гостю списанные здесь бонусы и сертификаты, если ушли без
  /// оплаты: списание происходит сразу по «Списать», чтобы сумма к оплате
  /// уменьшилась, а чек при этом остаётся на полную сумму.
  Future<void> _rollbackRedemptions() async {
    final bonus = _bonusPaid;
    if (bonus <= 0) return;

    // Обнуляем локально сразу — повторный вызов (быстрый двойной «назад»)
    // не должен вернуть бонусы дважды.
    _bonusPaid = 0;

    try {
      await GuestLinkService().releaseBonuses(widget.session.id);
    } catch (_) {
      // Не вернулись сейчас — чек помнит списанное: зачтёт следующая оплата.
    }
  }

  /// С терминала уже списали, а чек не закрыт: уйти можно, но кассир
  /// должен понимать, что деньги гостя уже у заведения.
  Future<void> _confirmLeave() async {
    // Терминал ещё ждёт карту: уйти сейчас — и списание пройдёт, когда
    // экрана уже нет, а чек останется неоплаченным.
    if (_terminalBusy) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Дождитесь ответа терминала или отмените операцию на нём')));
      return;
    }
    if (_terminalPending) {
      final leave = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Оплата на терминале уже прошла'),
          content:
              Text('С гостя списано ${_fmt(_terminalCharged)} ${AppConstants.currencySymbol}, а чек ещё не закрыт. '
                  'Закройте его кнопкой «Оплатить». Если гость передумал — отмените операцию на терминале '
                  '(возврат), иначе деньги не попадут ни в чек, ни в отчёт.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Всё равно выйти')),
            FilledButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Остаться')),
          ],
        ),
      );
      if (leave != true || !mounted) return;
    }
    await _leaveWithoutPaying();
  }

  /// Уход с экрана без оплаты: сначала вернуть списанное, потом закрыть.
  Future<void> _leaveWithoutPaying() async {
    if (_busy) return;
    // Чек уже у гостя: бонусы в нём учтены, оплаты ждём.
    if (_bill == null) await _rollbackRedemptions();
    if (mounted) Navigator.of(context).pop(false);
  }

  /// Первый тап по полю: сумма к оплате переносится в поле, остальные
  /// способы оплаты обнуляются (иначе сумма задваивалась бы — была бы
  /// видна и в старом поле, и в новом), но клавиатура НЕ открывается и
  /// ничего не выделяется — поле в этот момент ещё доступно только на
  /// чтение (см. AbsorbPointer в _amountField).
  void _revealAmount(_PaymentMethod method) {
    setState(() {
      _chosen = null;
      // Раздельная оплата: в другое поле уже вписали часть суммы (картой
      // 1000 из 2080) — сюда встаёт остаток, вписанное не обнуляется.
      // Иначе (там вся сумма или ничего) — вся сумма переезжает сюда.
      final typedOthers =
          _methods.where((m) => m != method && _revealed.contains(m)).fold(0.0, (sum, m) => sum + m.parse());
      final keepSplit = kSaasMode && splitRestOnReveal(_due, typedOthers) != null;
      _revealed.add(method);
      // Полученный безнал не обнуляем: деньги уже у заведения.
      final got = keepSplit ? typedOthers : (method == _terminal ? 0.0 : _terminalReceived);
      if (!keepSplit) {
        for (final other in _methods) {
          if (other != method) other.controller.text = other == _terminal && got > 0.004 ? _fmt(got) : '0';
        }
      } else {
        method.controller.text = '0';
      }
      if (_due - got > 0.004) {
        var amount = _due - got;
        // С депозита — не больше, чем на нём есть; остальное — наличными.
        if (method == _depM && _guest != null && amount > _guest!.depositBalance) {
          final rest = amount - _guest!.depositBalance;
          amount = _guest!.depositBalance;
          if (rest > 0.004) _cash.controller.text = _fmt(rest);
        }
        // В долг — не больше свободного лимита.
        if (method == _debtM && _guest != null) {
          final room = debtRoom(_guest!);
          if (amount > room) {
            final rest = amount - room;
            amount = room;
            if (rest > 0.004) _cash.controller.text = _fmt(rest);
          }
        }
        method.controller.text = _fmt(amount);
      }
    });
  }

  /// Второй тап (и все последующие, пока не поменяли способ оплаты) —
  /// поле уже редактируемое, стандартный тап по TextField сам открывает
  /// клавиатуру. Отдельно нужно только один раз выделить текст целиком —
  /// при самом первом открытии клавиатуры для этого поля — так, чтобы
  /// первая же введённая цифра заменяла сумму, а не дописывалась к ней.
  /// Дальнейшие повторные тапы выделение уже не трогают — иначе было бы
  /// невозможно поправить сумму, кликнув в середину числа.
  void _onEditingTap(_PaymentMethod method) {
    if (_editingStarted.contains(method)) return;
    _editingStarted.add(method);
    method.controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: method.controller.text.length,
    );
  }

  String _fmt(double v) {
    if (v == v.roundToDouble()) return v.toStringAsFixed(0);
    return v.toStringAsFixed(2).replaceAll('.', ',');
  }

  double get _paidTotal => toKop(_methods.fold(0.0, (sum, m) => sum + m.parse()));
  double get _diff => toKop(_due - _paidTotal);

  /// Сдача гостю: переплата, которую покрывают внесённые наличные (гость дал
  /// 5000 за чек 4600). Переплата картой или терминалом — это опечатка, а не
  /// сдача, и она по-прежнему не даёт провести оплату.
  double get _change {
    final over = toKop(_paidTotal - _due);
    return over > 0.004 && over <= _cash.parse() + 0.004 ? over : 0;
  }

  /// Наличные, которые остаются в кассе: внесено минус сдача. Именно эта
  /// сумма уходит в выручку, фискальный чек и начисление бонусов.
  double get _cashNet => toKop(_cash.parse() - _change);

  bool get _canPay =>
      _aggProblem == null &&
      _walletProblem == null &&
      !_terminalShort &&
      (_closeWithoutPayment || ((_diff.abs() < 0.01 || _change > 0) && _tipsCovered));

  /// Две подсказки быстрой суммы — округление вверх до сотни и до
  /// ближайшей "круглой" суммы. Удобно для приёма наличных и расчёта сдачи.
  List<double> get _quickAmounts {
    if (kSaasMode) return cashNotes(_due - (_paidTotal - _cash.parse()));
    if (_due <= 0) return const [];
    final toHundred = (_due / 100).ceil() * 100.0;
    var toRound = (_due / 500).ceil() * 500.0;
    if (toRound <= toHundred) toRound += 500;
    return [toHundred, toRound];
  }

  void _applyQuick(double v) {
    // Кнопка быстрой суммы сама выступает как "первый тап" — сумма уже
    // переносится в поле, поэтому дальнейший тап по полю "Наличными"
    // должен сразу открывать клавиатуру, а не заново сбрасывать сумму.
    _chosen = null;
    _revealed.add(_cash);
    _cash.controller.text = _fmt(v);
  }

  /// Проводит недостающую сумму через терминал ([paymentTerminalService])
  /// и при успехе подставляет её в поле «Оплата с терминала» сама —
  /// сотруднику останется только нажать «Оплатить» ниже, как обычно.
  Future<void> _payViaTerminal() async {
    if (_terminalBusy || _busy) return;
    if (_training) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Учебный режим: терминал банка не вызывается — впишите сумму в поле вручную')));
      return;
    }
    final cashTyped = _revealed.contains(_cash);
    final terminalTyped = _revealed.contains(_terminal);
    final received = _terminalReceived;
    final amount = terminalCharge(
      due: _due,
      received: received,
      terminalField: _terminal.parse(),
      terminalTyped: terminalTyped,
      others: _card.parse() + _comp.parse() + _aggAmount + (cashTyped ? _cash.parse() : 0),
    );
    if (amount <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Проводить нечего: вся сумма уже в других способах оплаты. '
              'Нажмите на поле «Оплата с терминала», чтобы перенести сумму туда')));
      return;
    }
    setState(() => _terminalBusy = true);
    try {
      GatewayQrTerminalService.checkId = widget.session.id;
      final result = await paymentTerminalService.pay(amount, context: context);
      // Деньги уже списаны: запоминаем до всего остального — касса может
      // закрыться раньше, чем нажмут «Оплатить».
      if (kSaasMode && result.success) {
        await TerminalHeld.save(
            widget.session.id, _terminalCharged + amount, {..._terminalBanks, if ((result.bank ?? '').isNotEmpty) result.bank!});
      }
      if (!mounted) return;
      if (result.success) {
        setState(() {
          _terminalCharged += amount;
          // Кассир сам вписал сумму в поле — она и прошла; иначе добавляем
          // проведённое к уже полученному безналу.
          final field = _terminal.parse();
          final paidByField = terminalTyped && field - received > 0.004;
          if (!paidByField) _terminal.controller.text = _fmt((field > received ? field : received) + amount);
          _revealed.add(_terminal);
          // Наличные, подставленные кассой, — только подсказка: остаток
          // после терминала, а не вся сумма (иначе касса показала бы «сдачу»).
          if (!cashTyped) {
            final rest = _due - _terminal.parse() - _card.parse() - _comp.parse() - _aggAmount;
            _cash.controller.text = _fmt(rest > 0.004 ? rest : 0);
          }
          if ((result.bank ?? '').isNotEmpty) _terminalBanks.add(result.bank!);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text('${_qrTerminal ? 'Оплата по QR прошла' : 'Оплата на терминале прошла успешно'}'
                  '${result.maskedCardNumber != null ? ' · карта ${result.maskedCardNumber}' : ''}')),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text('${_qrTerminal ? 'Оплата по QR не прошла' : 'Терминал отклонил операцию'}: '
                  '${result.errorMessage ?? 'неизвестная ошибка'}')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось связаться с терминалом: ${humanError(e, lower: true)}')));
      }
    } finally {
      if (mounted) setState(() => _terminalBusy = false);
    }
  }

  /// Сколько «Оплатить» само отправит на терминал (SaaS): фискальный чек
  /// включён, а сумма в поле терминала — с чаевыми — ещё не проведена.
  /// Терминал без связи с кассой ([ManualTerminalService]) — нечем отправить.
  double get _autoCharge {
    if (!kSaasMode || !_printFiscalReceipt || _training || _closeWithoutPayment) return 0;
    final t = paymentTerminalService;
    if (t is ManualTerminalService || !t.isAvailable) return 0;
    final rest = toKop(_terminal.parse() - _terminalReceived);
    return rest > 0.004 ? rest : 0;
  }

  /// Провести [_autoCharge] перед закрытием счёта. false — счёт не закрываем.
  Future<bool> _chargeBeforeClose() async {
    while (_autoCharge > 0) {
      final amount = _autoCharge;
      setState(() => _terminalBusy = true);
      String? error;
      try {
        GatewayQrTerminalService.checkId = widget.session.id;
        final r = await paymentTerminalService.pay(amount, context: context);
        if (r.success) {
          final bank = r.bank ?? '';
          await TerminalHeld.save(
              widget.session.id, _terminalCharged + amount, {..._terminalBanks, if (bank.isNotEmpty) bank});
          _terminalCharged += amount;
          _revealed.add(_terminal);
          if (bank.isNotEmpty) _terminalBanks.add(bank);
        } else {
          error = r.errorMessage ?? 'неизвестная ошибка';
        }
      } catch (e) {
        error = humanError(e, lower: true);
      }
      if (!mounted) return false;
      setState(() => _terminalBusy = false);
      if (error == null) return true;
      final sum = '${_fmt(amount)} ${AppConstants.currencySymbol}';
      final next = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('Терминал не провёл оплату'),
          content: Text('$sum: $error.\n\nСчёт не закрыт. Если терминал всё-таки выдал чек об оплате, '
              'второй раз деньги не берите — нажмите «Оплата прошла».'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Назад')),
            TextButton(onPressed: () => Navigator.pop(ctx, 'paid'), child: const Text('Оплата прошла')),
            FilledButton(onPressed: () => Navigator.pop(ctx, 'retry'), child: const Text('Повторить')),
          ],
        ),
      );
      if (!mounted) return false;
      if (next == 'paid') return true;
      if (next != 'retry') return false;
    }
    return true;
  }

  // Выручка по способам оплаты — без чаевых.
  double get _revenueCash => _cashNet - _tipsSplit.cash;
  double get _revenueCard => _card.parse() - _tipsSplit.card;

  /// Часть оплаты с терминала — предоплата брони с уже пробитым авансом.
  double get _advanceOffset {
    final a = kSaasMode ? widget.session.advancePaid : 0.0;
    if (a <= 0) return 0;
    return a < _revenueTerminal ? a : _revenueTerminal;
  }

  double get _revenueTerminal => _terminal.parse() - _tipsSplit.terminal;

  /// Кассир уже согласился закрыть чек, хотя остатка на складе не хватает.
  bool _stockConfirmed = false;

  /// Остатка склада не хватает на проданное — говорим, чего именно, и
  /// спрашиваем, закрывать ли чек (остаток уйдёт в минус). Нет сети —
  /// проверку пропускаем: оплату это не должно останавливать.
  Future<bool> _confirmStock() async {
    if (_stockConfirmed || widget.session.orderItems.isEmpty) return true;
    List<StockShortage> short;
    try {
      short = await _fs.stockShortagesFor(widget.session.orderItems).timeout(const Duration(seconds: 6));
    } catch (_) {
      return true;
    }
    if (short.isEmpty || !mounted) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        icon: Icon(Icons.inventory_2_outlined, color: AppColors.warning),
        title: const Text('На складе не хватает'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final s in short)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text('• ${s.text}'),
              ),
            const SizedBox(height: 8),
            Text(
              'Если товар на самом деле есть — после оплаты поправьте остаток в «Склад» '
              '(приход или ревизия). Закрыть чек сейчас? Остаток уйдёт в минус.',
              style: TextStyle(color: AppColors.textMuted, fontSize: 13),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Закрыть чек')),
        ],
      ),
    );
    if (ok == true) _stockConfirmed = true;
    return ok == true;
  }

  /// «Честный знак» ответил позже, чем отсканировали, и продавать запретил.
  Future<bool> _marksAllowed() async {
    if (!kSaasMode || _training || _closeWithoutPayment) return true;
    final List<String> bad;
    try {
      bad = await ChestnyZnakService()
          .refusedIn(widget.session.id, qty: qtyByItem(widget.session.orderItems))
          .timeout(const Duration(seconds: 4));
    } catch (_) {
      return true; // нет связи — запрет виден, когда она есть
    }
    if (bad.isEmpty || !mounted) return bad.isEmpty;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Этот товар продавать нельзя'),
        content: Text('${bad.join('\n\n')}\n\nУберите его из счёта и отложите упаковку.'),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
      ),
    );
    return false;
  }

  /// Терминал связан с кассой и сам говорит, прошла ли оплата. «Картой» мимо
  /// него — только если деньги правда взяли на другом терминале.
  bool get _terminalKnows {
    final t = paymentTerminalService;
    return t is NetworkTerminalService && t.address != null ||
        t is SberUposTerminalService ||
        t is CliTerminalService ||
        t is HubTerminalService && t.phoneApp == null;
  }

  Future<bool> _cardConfirmed() async {
    // Сумма на «Терминале», которую касса сама проводить не будет (чек
    // выключен), и не проведена — то же самое, что «Картой».
    final loose = _autoCharge > 0 ? 0.0 : toKop(_terminal.parse() - _terminalReceived);
    final sum = toKop(_card.parse() + (loose > 0.004 ? loose : 0));
    if (!kSaasMode || _training || _closeWithoutPayment || sum <= 0.004 || !_terminalKnows) return true;
    final next = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Терминал эту оплату не подтвердил'),
        content: Text('Терминал связан с кассой и сам отвечает, прошла ли оплата. Сейчас он ничего не ответил: '
            'счёт закроется, даже если ${rub(sum)} не списались. Карту провели на другом терминале?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, 'other'), child: const Text('Да, на другом')),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'link'), child: const Text('Провести терминалом')),
        ],
      ),
    );
    if (next == null || !mounted) return false;
    if (next == 'link') {
      // Сумма переезжает на терминал, «Оплатить» проведёт её сама.
      setState(() {
        final t = _terminal.parse() + _card.parse();
        _card.controller.text = '0';
        _terminal.controller.text = _fmt(t);
        _revealed.add(_terminal);
      });
      // Само не проведёт (без кассового чека) — на экране кнопка «Провести».
      return _autoCharge > 0;
    }
    unawaited(AuditLogService.instance.log(
        action: 'card_unconfirmed',
        employeeName: AppLock.instance.employee?.name ?? widget.session.employeeName,
        employeeId: AppLock.instance.employee?.id ?? '',
        sessionId: widget.session.id,
        tableName: widget.session.tableName,
        amount: sum));
    return true;
  }

  Future<void> _pay() async {
    if (!_canPay || _busy || _terminalBusy) return;
    // Без оплаты и «за счёт заведения» — по праву сотрудника (SaaS).
    if (widget.employeeId.isNotEmpty && (_closeWithoutPayment || _comp.parse() > 0.004)) {
      if (!await StaffPerms.ensure(context,
          employeeId: widget.employeeId, key: StaffPerms.noPay, employeeName: widget.employeeName)) {
        return;
      }
      if (!mounted) return;
    }
    // В долг — только с администратором (его PIN), один раз на экран.
    if (_debtAmount > 0.004 && _debtApprovedBy == null) {
      final admin = await confirmAdminForDebt(context);
      if (admin == null || !mounted) return;
      _debtApprovedBy = admin;
    }
    setState(() => _busy = true);
    if (!_training &&
        !await ShiftForPayment.ensure(context, employeeId: widget.employeeId, employeeName: widget.employeeName)) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    if (!mounted) return;
    if (!await _marksAllowed() || !await _cardConfirmed()) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    if (!mounted) return;
    if (!await _confirmStock()) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    if (!mounted) return;
    // Чек — до денег: сначала касса, потом терминал.
    if (_billOn && !await _issueBill()) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    if (!mounted) return;
    if (!await _chargeBeforeClose()) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    var paid = false; // счёт закрыт, оплата записана
    try {
      final split = _tipsSplit;
      // Чек покупателю пробил агрегатор — своей кассой не пробиваем. Без
      // оплаты денег не было — и расчёта, который надо фискализировать, тоже.
      final fiscal = !_training && _printFiscalReceipt && !_aggIssuesReceipt && !_closeWithoutPayment;
      final agg = _aggAmount > 0.004 ? _aggChoice : null;
      final tipsVia = split.cash >= _tipsTotal - 0.004
          ? 'cash'
          : split.cash < 0.004
              ? 'card'
              : 'mixed';
      // Программа может закрыться между оплатой и ответом онлайн-кассы — чек
      // тогда не потеряется: о нём напомнят в зале.
      if (kSaasMode && fiscal && !(_bill != null && !_bill!.unsure && !_bill!.credit)) {
        await FiscalFailed.opened(widget.session.id, widget.session.tableName, _due);
      }
      final closed = await _fs.closeSessionWithPayment(
        widget.session.id,
        widget.session.tableId,
        cash: _closeWithoutPayment ? 0 : _revenueCash,
        card: _closeWithoutPayment ? 0 : _revenueCard,
        terminal: _closeWithoutPayment ? 0 : _revenueTerminal,
        terminalBank: _closeWithoutPayment ? '' : _terminalBankLabel,
        comp: _closeWithoutPayment ? 0 : _comp.parse() + _bonusPaid,
        bonusSpent: _closeWithoutPayment ? 0 : _bonusPaid,
        aggregator: agg == null ? 0 : _aggAmount,
        aggregatorId: agg?.id ?? '',
        aggregatorName: agg?.label ?? '',
        aggregatorCommission: agg?.commission ?? 0,
        deposit: _depAmount,
        debt: _debtAmount,
        tipsPaidVia: _closeWithoutPayment ? const {} : {for (final t in _tips) t.id: tipsVia},
        tipsCancelled: _closeWithoutPayment ? [for (final t in _tips) t.id] : const [],
        tipsCash: _closeWithoutPayment ? 0 : split.cash,
        tipsCard: _closeWithoutPayment ? 0 : split.card + split.terminal,
        // Почта из профиля уже в справочнике — второй раз не записываем.
        guestContact: kSaasMode && _clientUid.isNotEmpty && _contactCtrl.text.trim() == Pd.guestEmail(_clientUid)
            ? ''
            : _contactCtrl.text.trim(),
        closedWithoutPayment: _closeWithoutPayment,
        receiptPrinted: _printReceipt,
        fiscalReceiptPrinted: fiscal,
        orderItems: widget.session.orderItems,
        employeeName: widget.session.employeeName,
        expectedTotal: widget.session.totalWithDiscount,
        seenDiscountPercent: widget.session.discountPercent,
        loyaltyClientUid: _training ? '' : _clientUid,
        training: _training,
      );
      if (!closed) {
        if (kSaasMode) await FiscalFailed.done(widget.session.id);
        // Чек за это время закрыли с другой кассы: эта оплата не записана.
        // Бонусы, печать и фискальный чек по ней — уже двойные.
        await _rollbackRedemptions();
        if (!mounted) return;
        await _showAlreadyClosed();
        return;
      }
      paid = true;
      final change = _closeWithoutPayment ? 0.0 : _change;
      // Закрыли без кассового чека, а он уже пробит до оплаты — возврат.
      if (kSaasMode) await _freshBill();
      if (_bill != null && !fiscal) await _dropBill();
      // Журнал кассы для антифрода и видеоконтроля (SaaS, без ожидания):
      // закрыт без оплаты; часть счёта «за счёт заведения» без гостя — как
      // ручная скидка (MANUAL_DISCOUNT_ABUSE считает процент от счёта).
      if (kSaasMode && !_training) {
        final who = AppLock.instance.employee?.name ?? widget.session.employeeName;
        if (_closeWithoutPayment) {
          unawaited(AuditLogService.instance.log(
              action: 'closed_without_payment',
              employeeName: who,
              sessionId: widget.session.id,
              tableName: widget.session.tableName,
              amount: widget.session.totalWithDiscount,
              employeeId: AppLock.instance.employee?.id ?? ''));
        } else {
          final comp = _comp.parse();
          final base = widget.session.totalWithDiscount;
          if (comp > 0.004 && base > 0.004) {
            unawaited(AuditLogService.instance.discountApplied(
                employeeName: who,
                sessionId: widget.session.id,
                tableName: widget.session.tableName,
                percent: double.parse((comp / base * 100).toStringAsFixed(1)),
                amount: comp,
                cardNumber: _clientUid,
                kind: 'comp'));
          }
        }
      }
      // Депозит и долг гостя (SaaS): списать с депозита, записать долг,
      // погасить долг вместе со счётом — после того, как чек закрыт.
      if (_walletOn && _clientUid.isNotEmpty && !_closeWithoutPayment) {
        final by = AppLock.instance.employee?.name ?? widget.session.employeeName;
        if (_depAmount > 0.004 || _debtAmount > 0.004) {
          try {
            await WalletService.instance.applyCheck(
              clientUid: _clientUid,
              sessionId: widget.session.id,
              tableName: widget.session.tableName,
              deposit: _depAmount,
              debt: _debtAmount,
              by: _debtAmount > 0.004 ? '${_debtApprovedBy ?? by} (в долг)' : by,
            );
          } catch (e) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text('Чек закрыт, но депозит/долг гостя не записан: ${humanError(e, lower: true)}. '
                    'Поправьте в «Депозиты и долги»'),
                duration: const Duration(seconds: 10),
              ));
            }
          }
        }
        if (_repayAmount > 0.004) {
          try {
            final note = await WalletService.instance.repayDebt(
              clientUid: _clientUid,
              amount: _repayAmount,
              method: _repayMethod,
              sessionId: widget.session.id,
              contact: _fiscalContact,
              by: by,
              byId: AppLock.instance.employee?.id ?? '',
            );
            if (mounted) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(SnackBar(content: Text('Долг погашен на ${walletRub(_repayAmount)} · $note')));
            }
          } catch (e) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text('Счёт оплачен, но долг не погашен: ${humanError(e, lower: true)}'),
                duration: const Duration(seconds: 10),
              ));
            }
          }
        }
      }
      // Чек гостю на почту: письмо соберёт и отправит сервер. Пока касса
      // пробивает чек, он ждёт сам (guest-receipt.js).
      if (kSaasMode && VenueService.instance.cached.mailReceipts && !_training && !_closeWithoutPayment && GuestReceipt.emailOk(_contactCtrl.text)) {
        unawaited(GuestReceipt.mail(widget.session.id).catchError((Object _) {}));
      }
      // Разливное пиво: налитое — в остаток кег на кране.
      if (kSaasMode && !_training && !_closeWithoutPayment) {
        unawaited(KegService.instance.recordPour(widget.session.orderItems).catchError((Object _) {}));
      }
      // Кешбэк и реферальная награда. Обе операции идемпотентны:
      // повторный вызов с тем же чеком ничего не начислит.
      if (_clientUid.isNotEmpty && !_closeWithoutPayment && !_training) {
        // Кешбэк начисляется ТОЛЬКО с реально полученных денег: наличные,
        // карта, терминал. Поле «за счёт заведения» сюда не входит — в нём
        // лежат в том числе сами бонусы и сертификат, и начисление с них
        // означало бы кешбэк с кешбэка (бонусы подпитывали сами себя, а
        // уровень лояльности рос за счёт заведения).
        // Депозит — деньги гостя, внесённые раньше: кешбэк с них тоже.
        final paid = _revenueCash + _revenueCard + _revenueTerminal + _depAmount;
        unawaited(GuestLinkService()
            .accrueBonuses(
              clientUid: _clientUid,
              sessionId: widget.session.id,
              paidAmount: paid,
              // Уровень лояльности двигает полная сумма чека, а не только
              // живые деньги: иначе гость, закрывший часть счёта бонусами,
              // поднимался бы к Золоту медленнее того, кто бонусами не
              // пользуется.
              billTotal: widget.session.totalWithDiscount,
              tableName: widget.session.tableName,
              bonusSpent: _bonusPaid,
              items: widget.session.orderItems,
            )
            .then((_) => ReferralService.instance.rewardIfFirstVisit(_clientUid)));
      }
      _paidDone = true; // списанные бонусы/сертификаты ушли в оплату
      // Бонусы списали на другой кассе, а сюда они не попали — вернуть гостю.
      if (_bonusPaid <= 0 && _hold != null) unawaited(GuestLinkService().releaseBonuses(widget.session.id).catchError((Object _) => 0.0));
      if (kSaasMode && _terminalCharged > 0) unawaited(TerminalHeld.clear(widget.session.id));
      // Наличные — открыть денежный ящик (он подключён к чековому
      // принтеру). До печати чека, а не параллельно: Bluetooth-принтер не
      // принимает два задания разом.
      if (kSaasMode && drawerOnCash && !_training && !_closeWithoutPayment && _cashNet > 0.004) {
        // Ящик открыт наличной продажей — видеоконтроль сверяет с движением у ящика.
        final err = await kickDrawerFor(
            reason: 'cash_sale',
            employeeName: AppLock.instance.employee?.name ?? widget.session.employeeName,
            employeeId: AppLock.instance.employee?.id ?? '',
            sessionId: widget.session.id);
        if (err != null && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Денежный ящик не открылся: $err')));
        }
      }
      // SaaS: сначала онлайн-касса, потом бумажный чек — на нём тогда
      // ФН, ФД, ФП и QR-код для проверки в ФНС. hookah-pos — как было.
      Future<void> sendFiscal() async {
        if (!fiscal) return;
        final error = await _sendToKassa();
        if (kSaasMode) await FiscalFailed.done(widget.session.id);
        if (error != null) {
          // Счёт закрыт, а чека у ККТ нет — это нарушение 54-ФЗ, его нельзя
          // прятать в снекбар, который кассир не заметит.
          unawaited(_fs.markFiscalFailed(widget.session.id, error).catchError((Object _) {}));
          final id = widget.session.id;
          var kept = kSaasMode && FiscalFailed.list.value.any((e) => e.sessionId == id);
          if (kSaasMode && !kept && kassaService.isAvailable) {
            await FiscalFailed.remind(id, widget.session.tableName, _due, error);
            kept = true;
          }
          if (mounted) await _showFiscalFailed(error, kept: kept);
        }
      }

      Future<void> printPaper() async {
        if (!_printReceipt || _billPaper) return;
        if (kSaasMode) {
          // Счёт уже закрыт: зависший принтер (кончилась бумага, Bluetooth
          // «подключён», но молчит) не должен держать экран оплаты — ждём
          // не дольше 20 секунд.
          await _printOnThermalPrinter().timeout(const Duration(seconds: 20), onTimeout: () {
            if (mounted) {
              showPrinterIssue(context, 'Чек не напечатался — счёт закрыт',
                  detail: 'Принтер не ответил. Проверьте бумагу, питание и связь', retry: _paperRetry);
            }
          });
        } else {
          await _printOnThermalPrinter();
        }
      }

      if (kSaasMode) {
        await sendFiscal();
        await printPaper();
      } else {
        await printPaper();
        await sendFiscal();
      }
      // Экран закроется раньше, чем кассир отсчитает сдачу, — напоминаем.
      if (kSaasMode && mounted && change > 0.004) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Сдача гостю: ${rub(change)}',
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          duration: const Duration(seconds: 6),
        ));
      }
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (kSaasMode && !paid) await FiscalFailed.done(widget.session.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Не удалось провести оплату: ${humanError(e, lower: true)}'),
          duration: const Duration(seconds: 10),
          showCloseIcon: true,
        ));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// То, что ещё не напечаталось: «Напечатать ещё раз» работает и после того,
  /// как экран оплаты закрылся.
  Future<void> Function()? _paperRetry;

  static Future<void> _printPaper(ReceiptPrinter printer, List<ReceiptData> paper) async {
    while (paper.isNotEmpty) {
      await (activeReceiptPrinter ?? printer).printReceipt(paper.first);
      paper.removeAt(0);
    }
  }

  /// Печать информационного чека на маленьком чековом принтере (не
  /// фискальный — фискальный чек по-прежнему требует отдельной онлайн-кассы,
  /// см. переключатель "Распечатать фискальный чек" выше и README).
  /// Ошибка печати не должна мешать закрыть стол — гость и так уже
  /// оплатил, поэтому здесь только предупреждение, а не блокировка.
  Future<void> _printOnThermalPrinter({bool beforePay = false}) async {
    final printer = activeReceiptPrinter;
    if (printer == null) {
      if (mounted) {
        if (kSaasMode) {
          showPrinterIssue(context, 'Принтер не подключён', detail: 'Админ → «Интеграции» → «Чековый принтер»', setup: true);
        } else {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Принтер не настроен — выберите его в Настройках → Интеграции'),
          ));
        }
      }
      return;
    }
    try {
      final paidVia = _closeWithoutPayment
          ? 'Без оплаты'
          : [
              if (_cash.parse() > 0) 'наличные ${rub(_cash.parse())}',
              if (_change > 0) 'сдача ${rub(_change)}',
              if (_card.parse() > 0) 'карта ${rub(_card.parse())}',
              if (_terminal.parse() > 0) 'терминал ${rub(_terminal.parse())}',
              if (_agg.parse() > 0) '${_aggChoice?.label ?? 'агрегатор'} ${rub(_agg.parse())}',
              // В SaaS бонусы и «за счёт заведения» — строками перед «ИТОГО».
              if (!kSaasMode && _comp.parse() > 0) 'заведение ${rub(_comp.parse())}',
              if (!kSaasMode && _bonusPaid > 0) 'бонусы ${rub(_bonusPaid)}',
              if (_tipsTotal > 0) 'в т.ч. чаевые ${rub(_tipsTotal)}',
            ].join(', ');
      var venueName = VenueService.instance.cached.name.trim();
      if (venueName.isEmpty) {
        try {
          venueName = (await VenueService.instance.load()).name.trim();
        } catch (_) {}
      }
      if (venueName.isEmpty) venueName = AppScope.branding?.appName.trim() ?? '';
      final name = venueName.isEmpty ? (kSaasMode ? 'Спасибо за визит' : 'Кальянная') : venueName;
      final closedAt = DateTime.now();
      final method = paidVia.isNotEmpty
          ? paidVia
          : kSaasMode && _bonusPaid > 0.004
              ? 'Оплачено бонусами'
              : kSaasMode && _comp.parse() > 0.004
                  ? 'За счёт заведения'
                  : 'Наличные';
      final vp = VenueService.instance.cached;
      final seller = kSaasMode && vp.sellerName.trim().isNotEmpty
          ? [
              vp.sellerName.trim(),
              if (vp.sellerInn.trim().isNotEmpty) 'ИНН ${vp.sellerInn.trim()}',
              if ((vp.address.trim().isNotEmpty ? vp.address : vp.sellerAddress).trim().isNotEmpty)
                'Место расчётов: ${(vp.address.trim().isNotEmpty ? vp.address : vp.sellerAddress).trim()}',
            ]
          : const <String>[];
      final fr = _lastFiscal;
      final fiscalCopy = fr == null
          ? null
          : ReceiptFiscal(fn: fr.fnNumber ?? '', fd: fr.fiscalDocumentNumber ?? '', fp: fr.fiscalSign ?? '', time: fr.fiscalTime);
      ReceiptLine line(OrderItem i) => kSaasMode
          ? ReceiptLine('${i.displayName} x${i.qty}',
              right: precheckMoney(i.total),
              name: i.displayName,
              qty: i.qty,
              price: i.qty == 0 ? null : i.total / i.qty)
          : ReceiptLine('${i.displayName} x${i.qty}', right: i.total.toStringAsFixed(0));
      // Пожелание — строкой под позицией («  без льда»).
      List<ReceiptLine> lines(List<OrderItem> list) => [
            for (final i in list) ...[line(i), if (i.note.isNotEmpty) ReceiptLine('  ${i.note}')],
          ];
      // Кальяны — отдельным чеком, кухня и бар — другим (настройка в
      // Интеграциях). Скидка счёта в кальянном чеке — только на позиции,
      // где она разрешена (обычно табак без скидок); бонусы списываются
      // со второго чека — на табак их не тратят.
      final items = widget.session.orderItems;
      final hookah = items.where((i) => i.effectiveKind == SaleKind.hookah).toList();
      final rest = items.where((i) => i.effectiveKind != SaleKind.hookah).toList();
      // Как из суммы позиций получилась сумма к оплате (SaaS).
      final s = widget.session;
      final off = toKop(s.orderTotal - s.totalWithDiscount);
      final comp = _closeWithoutPayment ? 0.0 : _comp.parse();
      List<(String, double)> adjust(double full, double discount, {bool bonuses = true}) {
        final list = <(String, double)>[
          if (discount > 0.004) ('Скидка ${percentText(s.discountPercent)}%', -discount),
          if (bonuses && _bonusPaid > 0.004) ('Бонусы', -_bonusPaid),
          if (bonuses && comp > 0.004) ('За счёт заведения', -comp),
        ];
        return !kSaasMode || list.isEmpty ? const [] : [('Сумма', full), ...list];
      }

      final paper = <ReceiptData>[];
      final payable = kSaasMode ? toKop((_total - comp).clamp(0, double.infinity)) : _total;
      if (_splitHookah && hookah.isNotEmpty && rest.isNotEmpty) {
        final discount = widget.session.discountPercent / 100;
        final hookahFull = toKop(hookah.fold<double>(0, (a, i) => a + i.total));
        final hookahTotal =
            toKop(hookah.fold<double>(0, (a, i) => a + i.total * (PromoPolicy.restricted(i) ? 1 : 1 - discount)));
        final hookahOff = toKop(hookahFull - hookahTotal);
        final restTotal = toKop((payable - hookahTotal).clamp(0, double.infinity));
        paper.add(ReceiptData(
          venueName: name,
          title: 'Кальяны',
          tableName: widget.session.tableName,
          employeeName: widget.session.employeeName,
          closedAt: closedAt,
          items: lines(hookah),
          adjustments: adjust(hookahFull, hookahOff, bonuses: false),
          total: hookahTotal,
          paymentMethod: method,
          footerNote: 'Кухня и бар — отдельным чеком',
          beforePay: beforePay,
          sellerLines: seller,
        ));
        paper.add(ReceiptData(
          venueName: name,
          title: 'Кухня и бар',
          beforePay: beforePay,
          tableName: widget.session.tableName,
          employeeName: widget.session.employeeName,
          closedAt: closedAt,
          items: lines(rest),
          adjustments: adjust(toKop(s.orderTotal - hookahFull), toKop(off - hookahOff)),
          total: restTotal,
          paymentMethod: method,
          sellerLines: seller,
        ));
      } else {
        paper.add(ReceiptData(
          venueName: name,
          tableName: widget.session.tableName,
          employeeName: widget.session.employeeName,
          closedAt: closedAt,
          items: lines(items),
          adjustments: adjust(s.orderTotal, off),
          total: payable,
          paymentMethod: method,
          sellerLines: seller,
          beforePay: beforePay,
          fiscal: fiscalCopy,
        ));
      }
      _paperRetry = () => _printPaper(printer, paper);
      await _printPaper(printer, paper);
    } catch (e) {
      if (mounted) {
        if (kSaasMode) {
          showPrinterIssue(context, 'Чек не напечатался', detail: humanError(e), retry: _paperRetry);
        } else {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('Не удалось напечатать чек: ${humanError(e, lower: true)}')));
        }
      }
    }
  }

  /// Отправка фискального чека в онлайн-кассу (54-ФЗ) — реальная
  /// фискализация происходит только тут; сам тумблер "Распечатать чек"
  /// выше печатает лишь информационную копию на маленьком принтере и не
  /// имеет отношения к 54-ФЗ. Пока касса не подключена (Настройки →
  /// Интеграции), чек отсюда не уходит — кассир видит предупреждение.
  /// Отправляет фискальный чек. Возвращает текст ошибки, если чек не
  /// пробит и сам не пробьётся (касса отклонила или не настроена).
  Future<String?> _sendToKassa() async {
    if (!kassaService.isAvailable) {
      return 'касса не настроена (Настройки → Интеграции)';
    }
    // Доставка (SaaS): чек предоплаты или полного расчёта касса уже пробила
    // сама (delivery_fiscal_service.dart) — второй чек не нужен.
    if (kSaasMode && (widget.session.orderType == 'delivery' || widget.session.orderType == 'takeaway')) {
      try {
        final raw = (await AppScope.col('sessions').doc(widget.session.id).get()).data();
        final state = deliveryFiscalState(raw);
        if (state.isNotEmpty) {
          _showKassaWarning(state == 'full'
              ? 'Чек этого заказа касса уже пробила автоматически'
              : 'Чек предоплаты пробит автоматически, полный расчёт касса пробьёт сама при вручении');
          return null;
        }
      } catch (_) {}
    }
    try {
      final built = await _buildReceipts();
      if (built.error != null) return built.error;
      final markingCodes = built.marks;
      final parts = built.parts;
      final sent = <FiscalReceipt>[];
      final results = <FiscalReceiptResult>[];
      if (kSaasMode) await _freshBill();
      // Чек уже пробит до оплаты — осталось то, что с тех пор поменялось.
      final due = BillReceipt.settle(_bill, parts);
      for (final part in due) {
        final key = _bill != null && _bill!.parts.contains(part)
            ? part.receiptId
            : '${part.entity}|${part.refund}|${part.creditPayment}';
        if (_fiscalSentParts.containsKey(key)) continue;
        final r = await FiscalQueue.send(part);
        results.add(r);
        if (r.success || r.queued) {
          _fiscalSentParts[key] = part;
        } else {
          await FiscalFailed.keep(part, r.errorMessage ?? 'без описания',
              sessionId: part.refund ? '' : widget.session.id, table: widget.session.tableName);
        }
      }
      // Для возврата помним итоговый чек: что продано и чем оплачено.
      for (final p in parts) {
        if (results.every((r) => r.success || r.queued) || _fiscalSentParts.containsKey('${p.entity}|false|false')) sent.add(p);
      }
      if (results.isEmpty) results.add(const FiscalReceiptResult.success());
      // Итог — по худшему из чеков: ошибка важнее очереди, очередь — успеха.
      final failed = results.where((r) => !r.success && !r.queued);
      final result = failed.isNotEmpty
          ? failed.first
          : results.any((r) => r.queued)
              ? const FiscalReceiptResult.queued()
              : results.firstWhere((r) => r.pending, orElse: () => results.first);
      if (sent.isNotEmpty) {
        unawaited(_fs.saveFiscalReceipt(widget.session.id, sent.first.toJson(),
            more: [for (final r in sent.skip(1)) r.toJson()]).catchError((Object _) {}));
      }

      // QR на печатной копии проверяют в приложении ФНС: сумма в нём — сумма
      // самого кассового чека. Два юрлица — два чека, общей копии у них нет.
      if (kSaasMode && parts.length == 1 && result.success && !result.pending && !result.queued) {
        _lastFiscal = due.isEmpty ? _bill?.result : due.last.creditPayment ? null : result;
      }
      if (result.queued) {
        _showKassaWarning('Касса сейчас недоступна — чек сохранён и пробьётся сам, когда связь вернётся');
      } else if (!result.success) {
        return 'касса отклонила чек: ${result.errorMessage ?? 'без описания'}';
      } else {
        if (result.pending) {
          // Касса приняла чек, но итоговый ФД ещё не подтверждён (обычно
          // догоняет за секунды-минуты) — это не ошибка, просто кассир не
          // должен думать, что чек потерялся.
          _showKassaWarning('Чек принят кассой, номер ФД уточняется');
        }
        if (markingCodes.isNotEmpty) {
          // Успешная фискализация с кодами маркировки в чеке — именно этот
          // момент официально выводит их из оборота через ОФД → ИС МП.
          _showKassaWarning('Чек пробит, ${markingCodes.length} код(ов) маркировки списано');
        }
      }
    } catch (e) {
      return 'не удалось отправить чек в кассу: ${humanError(e, lower: true)}';
    }
    return null;
  }

  /// Чеки по тому, что сейчас на экране: позиции, скидки, бонусы и чем гость
  /// платит. [credit] — гость ещё не решил, чем: «передача в кредит».
  Future<({String? error, List<FiscalReceipt> parts, List<AttachedMarkingCode> marks})> _buildReceipts({bool credit = false}) async {
      final cz = ChestnyZnakService();
      final markingCodes = await cz.codesForReceiptDetailed(widget.session.id, qty: qtyByItem(widget.session.orderItems));
      final menu = await _fs
          .menuItemsByIds(widget.session.orderItems.map((l) => l.menuItemId).where((id) => id.isNotEmpty).toSet());
      final receipt = buildCheck(
        widget.session,
        menuOf: (id) => menu[id],
        codes: markingCodes,
        kegs: kSaasMode ? await KegService.instance.onTap() : const <Keg>[],
        gtins: kSaasMode ? await _fs.gtinsOf(widget.session) : const {},
        money: CheckMoney(
          cash: _revenueCash,
          // Предоплата брони, по которой касса уже пробила чек «аванс», —
          // зачётом аванса, а не второй оплатой картой (SaaS).
          card: _revenueCard + _revenueTerminal - _advanceOffset,
          advance: _advanceOffset,
          aggregator: _aggAmount,
          comp: _comp.parse(),
          bonus: _bonusPaid,
          deposit: _depAmount,
          debt: _debtAmount,
          none: _closeWithoutPayment,
          credit: credit,
        ),
        contact: _fiscalContact,
      );
      // Два юрлица — два чека, каждый на свою кассу.
      final parts = kassa2Active ? splitReceiptByEntity(receipt) : [receipt];
      if (parts.any((r) => r.entity == '2') && !kassaService2.isAvailable) {
        return (
          error: 'касса второго юрлица${kassa2Name.isEmpty ? '' : ' «$kassa2Name»'} не настроена (Настройки → Интеграции)',
          parts: const <FiscalReceipt>[],
          marks: markingCodes,
        );
      }
      return (error: null, parts: parts, marks: markingCodes);
  }

  /// Кассовый чек до оплаты (54-ФЗ, ст. 1.2, п. 5.11) — пробит и ждёт оплаты.
  late BillReceipt? _bill = kSaasMode ? BillReceipt.of(widget.session.billReceipt) : null;
  late int _billNo = widget.session.billReceiptNo;

  /// Чек до оплаты нужен в зале и у стойки. Доставку оплачивают при получении
  /// или на сайте, а заплаченное гостем с телефона уже получено.
  bool get _billOn =>
      billFirst &&
      _kassaOn &&
      _printFiscalReceipt &&
      !_training &&
      !_closeWithoutPayment &&
      !_aggIssuesReceipt &&
      widget.session.orderType != 'delivery' &&
      _guestPaid < _total - 0.009;

  /// Пробить чек до оплаты. true — можно брать деньги.
  Future<bool> _issueBill({bool credit = false}) async {
    while (true) {
      FiscalReceiptResult? res;
      String? error;
      try {
        final built = await _buildReceipts(credit: credit);
        error = built.error;
        if (error == null) {
          final old = _bill;
          if (old != null && old.unsure) {
            // Прошлый раз касса не ответила: спросим о том же чеке.
            final (bill, r) = await BillReceipt.send(widget.session, old, by: widget.employeeName);
            if (!mounted) return false;
            setState(() => _bill = bill);
            if (bill != null && bill.unsure) return _kassaSilent();
            if (bill != null) {
              _lastFiscal = r.pending || built.parts.length > 1 ? null : r;
              if (BillReceipt.changes(bill, built.parts).isEmpty) await _printBill();
            }
            continue;
          }
          // Тот же чек уже у гостя.
          if (old != null && BillReceipt.changes(old, built.parts).isEmpty) return true;
          if (old != null) {
            // «В кредит» перебивать незачем: после оплаты хватит «оплаты кредита».
            if (old.credit && BillReceipt.changes(old, built.parts).every((r) => r.creditPayment)) return true;
            await BillReceipt.cancel(widget.session, old, open: true);
            if (mounted) setState(() => _bill = null);
          }
          final (bill, r) = await BillReceipt.issue(widget.session, built.parts, number: ++_billNo, by: widget.employeeName);
          if (r == null) {
            // Чек этого счёта уже пробили на другой кассе.
            if (!mounted) return false;
            setState(() => _bill = bill);
            continue;
          }
          // Чек пробит, но его тут же отменили на другой кассе — смотрим заново.
          if (bill == null && r.success) continue;
          res = r;
          if (bill != null) {
            if (!mounted) return false;
            setState(() {
              _bill = bill;
              _lastFiscal = bill.unsure || r.pending || built.parts.length > 1 ? null : r;
            });
            if (bill.unsure) return _kassaSilent();
            await _printBill();
            return mounted;
          }
          error = r.errorMessage;
        }
      } on CheckClosed {
        await _rollbackRedemptions();
        if (mounted) await _showAlreadyClosed();
        return false;
      } catch (e) {
        error = humanError(e, lower: true);
      }
      if (!mounted) return false;
      final next = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('Кассовый чек не пробит'),
          content: Text('${error ?? res?.errorMessage ?? 'Касса не ответила'}.\n\nЧек нужно отдать гостю до оплаты. '
              'Исправьте причину и повторите — или примите оплату, а чек пробейте сразу после.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Назад')),
            TextButton(onPressed: () => Navigator.pop(ctx, 'skip'), child: const Text('Принять оплату')),
            FilledButton(onPressed: () => Navigator.pop(ctx, 'retry'), child: const Text('Повторить')),
          ],
        ),
      );
      if (next == 'skip') return mounted;
      if (next != 'retry' || !mounted) return false;
    }
  }

  /// Счёт закрыли на другом устройстве: денег здесь больше не берём.
  Future<void> _showAlreadyClosed() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Чек уже закрыт'),
        content: const Text('Этот чек только что закрыли на другом устройстве. Оплата здесь не проведена. '
            'Если с гостя уже взяли деньги на терминале — сделайте возврат на терминале.'),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
      ),
    );
    if (mounted) Navigator.of(context).pop(false);
  }

  /// Какой чек в счёте сейчас. Пока здесь брали деньги, другая касса могла
  /// заменить его своим — сверяемся с тем, что пробито последним.
  Future<void> _freshBill() async {
    try {
      final d = (await AppScope.col('sessions').doc(widget.session.id).get().timeout(const Duration(seconds: 8))).data();
      if (d != null) _bill = BillReceipt.of(d['billReceipt']);
    } catch (_) {}
  }

  /// Касса молчит: чек уйдёт из очереди после оплаты, гостя не держим.
  bool _kassaSilent() {
    _showKassaWarning('Касса не отвечает — чек пробьётся сам, когда связь вернётся');
    return true;
  }

  /// Бумага гостю: регистратор в зале печатает чек сам, облачная касса — нет.
  Future<void> _printBill() async {
    final local = kassaService is LocalKkt && (!kassa2Active || kassaService2 is LocalKkt);
    if (local || FiscalHub.remote || activeReceiptPrinter == null) return;
    await _printOnThermalPrinter(beforePay: true).timeout(const Duration(seconds: 20), onTimeout: () {
      if (mounted) {
        showPrinterIssue(context, 'Чек не напечатался',
            detail: 'Принтер не ответил. Проверьте бумагу, питание и связь', retry: _paperRetry);
      }
    });
    _billPaper = true;
  }

  /// Бумажный чек уже у гостя — второй раз после оплаты не печатаем.
  bool _billPaper = false;

  Future<void> _giveBill({bool credit = false}) async {
    if (_busy || _terminalBusy) return;
    setState(() => _busy = true);
    try {
      final had = _bill;
      if (!await _issueBill(credit: credit) || !mounted || _bill == null || _bill!.unsure) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(identical(had, _bill) ? 'Чек на эту сумму уже пробит' : 'Кассовый чек пробит — отнесите его гостю')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Гость платить не будет или счёт правят: чек возврата.
  Future<bool> _dropBill() async {
    final bill = _bill;
    if (bill == null) return true;
    try {
      await BillReceipt.cancel(widget.session, bill);
      if (mounted) {
        setState(() {
          _bill = null;
          _lastFiscal = null;
          _billPaper = false;
        });
      }
      return true;
    } catch (e) {
      if (mounted) _showKassaWarning('Чек не отменён: ${humanError(e, lower: true)}');
      return false;
    }
  }

  Future<void> _showFiscalFailed(String error, {bool kept = false}) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Фискальный чек не пробит'),
        content: Text('Оплата записана, счёт закрыт, но чек на кассе не пробит: $error.\n\n'
            '${kept ? 'Устраните причину и пробейте его снова: чек остался в красной строке «Не пробит кассовый чек» в зале.' : 'Пробейте чек на ККТ вручную на ту же сумму и теми же способами оплаты.'}'),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
      ),
    );
  }

  void _showKassaWarning(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Пока на экране есть списанные, но не оплаченные бонусы/сертификат,
      // выход перехватываем: сначала возвращаем деньги гостю, потом
      // закрываем экран. Работает и для системной кнопки «назад», и для
      // жеста, и для стрелки в AppBar.
      canPop: !_hasPendingRedemptions && !_terminalPending && !_terminalBusy,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unawaited(_confirmLeave());
      },
      child: _buildScaffold(context),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    final appBar = AppBar(
      leading: BackButton(onPressed: () => Navigator.of(context).maybePop(false)),
      backgroundColor: kSaasMode ? Colors.transparent : null,
      title: Text(kSaasMode ? 'Оплата' : 'Назад'),
    );
    if (!kSaasMode) return Scaffold(appBar: appBar, body: SafeArea(child: _form(context)));
    // Планшет и моноблок: слева счёт и всё к нему, справа — чем платят.
    if (MediaQuery.sizeOf(context).width >= 900) {
      return AppBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: appBar,
          body: SafeArea(
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Expanded(child: _form(context, wide: true)),
              SizedBox(
                width: 430,
                child: RaisedPanel(
                  margin: const EdgeInsets.fromLTRB(0, 4, 14, 14),
                  padding: const EdgeInsets.all(20),
                  child: LayoutBuilder(
                    builder: (_, box) => SingleChildScrollView(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(minHeight: box.maxHeight),
                        child: Column(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                          Padding(padding: const EdgeInsets.only(top: 12, bottom: 24), child: _dueHeader()),
                          _payPanel(),
                        ]),
                      ),
                    ),
                  ),
                ),
              ),
            ]),
          ),
        ),
      );
    }
    return AppBackdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: appBar,
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: centeredListPadding(context, maxWidth: 680, horizontal: 14, top: 8, bottom: 14),
            // Не выше двух третей экрана: счёт и сообщения остаются видны,
            // «Оплатить» — всегда внизу.
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.68),
              child: SingleChildScrollView(reverse: true, child: _payPanel()),
            ),
          ),
        ),
        body: SafeArea(bottom: false, child: _form(context)),
      ),
    );
  }

  /// Стол и сумма — крупно по центру.
  Widget _dueHeader() {
    final n = widget.session.orderItems.fold<int>(0, (a, i) => a + i.qty);
    final table = widget.session.tableName;
    return Column(children: [
      Text(
          [
            widget.session.isTakeaway ? table : hallTitle(table),
            if (n > 0) '$n ${pluralRu(n, 'позиция', 'позиции', 'позиций')}',
          ].join(', '),
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 16, color: AppColors.textMuted, fontWeight: FontWeight.w500)),
      FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(rub(_due),
            key: const ValueKey('pay-due'),
            style: const TextStyle(
                fontSize: 54, fontWeight: FontWeight.w700, letterSpacing: -2.4, height: 1.12, fontFeatures: [FontFeature.tabularFigures()])),
      ),
    ]);
  }

  bool _billOpen = false;

  /// Что в счёте: первые строки сразу, длинный — раскрывается.
  Widget _billCard() {
    final lines = widget.session.orderItems;
    if (lines.isEmpty) return const SizedBox.shrink();
    final short = MediaQuery.sizeOf(context).height < 700 ? 2 : 4;
    final shown = _billOpen || lines.length <= short + 1 ? lines : lines.take(short).toList();
    return Container(
      margin: const EdgeInsets.only(top: 14),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.border.withValues(alpha: AppColors.isLight ? 1 : 0.5)),
      ),
      child: Column(children: [
        for (final (n, l) in shown.indexed) ...[
          if (n > 0) const Divider(),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 11),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Text.rich(TextSpan(text: l.displayName, children: [
                  if (l.qty > 1) TextSpan(text: '  × ${l.qty}', style: TextStyle(color: AppColors.textMuted)),
                ]), style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w500, height: 1.25)),
              ),
              const SizedBox(width: 12),
              Text(rub(l.total),
                  style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, fontFeatures: [FontFeature.tabularFigures()])),
            ]),
          ),
        ],
        if (shown.length < lines.length) ...[
          const Divider(),
          InkWell(
            onTap: () => setState(() => _billOpen = true),
            child: SizedBox(
              height: 44,
              child: Center(
                child: Text('Показать ещё ${lines.length - shown.length}',
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: AppColors.accent)),
              ),
            ),
          ),
        ],
      ]),
    );
  }

  Widget _form(BuildContext context, {bool wide = false}) {
    return SingleChildScrollView(
          // На планшете — колонка по центру, а не суммы на весь экран.
          padding: wide
              ? const EdgeInsets.fromLTRB(24, 6, 24, 24)
              : centeredListPadding(context, maxWidth: 680, horizontal: kSaasMode ? 16 : 20, top: kSaasMode ? 2 : 20, bottom: 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_training)
                Container(
                  key: const ValueKey('training-banner'),
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.wash(AppColors.warning, 0.15),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: AppColors.warning),
                  ),
                  child: const Text(
                    'Учебный режим (стажёр): чек не фискальный и в ОФД не уходит, склад не списывается, '
                    'бонусы гостю не начисляются, в выручку и отчёты не попадает. Деньги с гостя не берите.',
                  ),
                ),
              if (kSaasMode) ...[
                if (!wide) SizedBox(width: double.infinity, child: _dueHeader()),
              ] else
                Text('К оплате: ${_fmt(_due)} ${AppConstants.currencySymbol}',
                    style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w500)),
              if (_guestPaid > 0.004)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    widget.session.advancePaid > 0.004 || (kSaasMode && widget.session.reservationId.isNotEmpty)
                        ? 'Предоплата брони: ${_fmt(_guestPaid)} ${AppConstants.currencySymbol} — '
                            'сумма уже в «Оплате с терминала»${widget.session.advancePaid > 0.004 ? ', чек «аванс» пробит' : ''}'
                        : 'Гость оплатил по СБП со стола: ${_fmt(_guestPaid)} ${AppConstants.currencySymbol} — '
                            'сумма уже в «Оплате с терминала»',
                    style: TextStyle(color: AppColors.success, fontWeight: FontWeight.w600),
                  ),
                ),
              if (kSaasMode && _guestPaid - _due > 0.004)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    'Гость заплатил больше счёта на ${_fmt(toKop(_guestPaid - _due))} ${AppConstants.currencySymbol} — '
                    'верните разницу в кабинете банка',
                    style: TextStyle(color: AppColors.warning, fontWeight: FontWeight.w600),
                  ),
                ),
              if (_tipsTotal > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    'счёт ${_fmt(_total)} + чаевые ${_fmt(_tipsTotal)}',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 14),
                  ),
                ),
              if (_bonusPaid > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    [
                      if (_bonusPaid > 0) 'бонусами ${_fmt(_bonusPaid)}',
                    ].join(', '),
                    style: TextStyle(color: AppColors.success, fontSize: 14),
                  ),
                ),
              if (kSaasMode) ...[_billCard(), const SizedBox(height: 6), ..._moneyBlock(), const SizedBox(height: 12)] else const SizedBox(height: 16),
              if (!_closeWithoutPayment && !_training) ...[
                BonusRedeemPanel(
                  sessionId: widget.session.id,
                  // Бонусами можно оплатить только то, что не кальяны.
                  billTotal: _bonusLimit,
                  hold: _bonusPaid > 0 ? _hold : null,
                  onApplied: (applied, profile) {
                    setState(() {
                      _bonusPaid = applied; // то же число, что помнит чек
                      _clientUid = profile.uid;
                      _watchGuest(profile.uid);
                      // Пересобираем поле "наличными": гость доплачивает
                      // уже уменьшенную сумму. Полученный безнал остаётся
                      // в «Оплате с терминала».
                      if (_chosen != null) {
                        _spread(_chosen!);
                        return;
                      }
                      final got = _terminalReceived;
                      _cash.controller.text = _fmt(_due > got ? _due - got : 0);
                      for (final m in _methods) {
                        if (m != _cash) m.controller.text = m == _terminal && got > 0.004 ? _fmt(got) : '0';
                      }
                    });
                  },
                ),
                const SizedBox(height: 12),
                if (kSaasMode) const SizedBox(height: 4) else const Divider(height: 28),
              ],
              if (kassa2Active && !_closeWithoutPayment) _entitiesNote(),
              if (kSaasMode && _kassaOn && _printFiscalReceipt && !_closeWithoutPayment) MarkScanCard(session: widget.session),
              if (!_closeWithoutPayment) _tipsSection(),
              if (_walletOn && !_closeWithoutPayment) _walletSection(),
              if (!kSaasMode) ..._moneyBlock(),
              // Быстрые суммы и «сдача» — сразу под полями оплаты, к которым
              // относятся; контакт для электронного чека — после них.
              _contactField(),
              if (kSaasMode) const SizedBox(height: 4) else const Divider(height: 28),
              if (!kSaasMode) ...[_noPayToggle(), ..._checkToggles(), if (!_training) _fiscalToggle()],
              if (kSaasMode) ...[
                _toggleCard(_checkToggles()),
                // «Без оплаты» кассовый чек не пробивает — тумблер ни к чему.
                if (!_training && !_closeWithoutPayment) ...[
                  const SizedBox(height: 12),
                  if (_kassaOn || kassa2Active) _toggleCard([_fiscalToggle()]) else _noKassaCard(),
                ],
                const SizedBox(height: 12),
                _toggleCard([_noPayToggle()]),
              ],
              const SizedBox(height: 20),
              if (!kSaasMode)
                SizedBox(
                height: 52,
                width: double.infinity,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    disabledBackgroundColor: AppColors.disabled,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                  onPressed: _canPay && !_busy && !_terminalBusy ? _pay : null,
                  child: _busy
                      ? SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.textPrimary),
                        )
                      : Text('Оплатить', style: TextStyle(fontSize: 18, color: AppColors.textPrimary)),
                ),
              ),
              const SizedBox(height: 20),
            ],
          ),
    );
  }

  /// Чаевые к этому счёту: что гость добавил из приложения, плюс кнопка
  /// «+ Чаевые» — гость сказал вслух «добавьте 10% официанту».
  Widget _tipsSection() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final t in _tips)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  Icon(Icons.volunteer_activism, size: 18, color: AppColors.success),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Чаевые ${t.isTeam ? 'всей смене' : t.recipientLabel}: ${_fmt(t.amount)} ${AppConstants.currencySymbol}'
                      '${t.source == 'guest' ? ' · из приложения' : ''}',
                      style: const TextStyle(fontSize: 15),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Убрать чаевые',
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: () => TipsService.instance.cancel(t.id),
                  ),
                ],
              ),
            ),
          if (VenueService.instance.cached.tipsEnabled || _tips.isNotEmpty)
            TextButton.icon(
              style: TextButton.styleFrom(minimumSize: const Size(0, 40)),
              onPressed: _addTip,
              icon: const Icon(Icons.add),
              label: const Text('Добавить чаевые'),
            ),
        ],
      ),
    );
  }

  Future<void> _addTip() async {
    List<TipTeamMember> team;
    try {
      team = await TipsService.instance.team();
    } catch (_) {
      team = const [];
    }
    // Смену никто не отмечал — предлагаем хотя бы того, кто открыл стол.
    if (team.isEmpty && widget.session.employeeName.trim().isNotEmpty) {
      team = [TipTeamMember(id: widget.session.employeeId, name: widget.session.employeeName.trim())];
    }
    if (!mounted) return;
    final result = await showDialog<({TipTeamMember? to, double amount})>(
      context: context,
      builder: (ctx) => _AddTipDialog(team: team, bill: _total, fmt: _fmt),
    );
    if (result == null || result.amount <= 0) return;
    try {
      await TipsService.instance.leaveTip(
        amount: result.amount,
        to: result.to,
        team: result.to == null ? team.where((m) => m.id.isNotEmpty).toList() : const [],
        sessionId: widget.session.id,
        tableName: widget.session.tableName,
        source: 'pos',
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Не удалось добавить чаевые — проверьте интернет')));
      }
    }
  }

  /// Через какой агрегатор пришёл заказ — когда подключено несколько.
  Widget _aggregatorChips() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          for (final a in _aggregators)
            ChoiceChip(
              label: Text(a.label),
              selected: _aggId == a.id,
              onSelected: (_) => setState(() => _aggId = a.id),
            ),
        ],
      ),
    );
  }

  Widget _toggleCard(List<Widget> rows) => Container(
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: AppColors.border),
        ),
        padding: const EdgeInsets.fromLTRB(18, 6, 12, 6),
        child: Column(children: rows),
      );

  /// Бумажный чек: один или раздельный.
  List<Widget> _checkToggles() => [
      _toggleRow('Распечатать чек', _printReceipt,
          (v) => _flip(ReceiptToggles.printed, v, false, () => _printReceipt = v)),
      if (_printReceipt && _mixedCheck)
        Padding(
          padding: const EdgeInsets.only(left: 16),
          child: _toggleRow('Кальяны — отдельным чеком', _splitHookah,
              (v) => _flip(ReceiptToggles.splitHookah, v, printHookahSeparately, () => _splitHookah = v),
              hint: _splitHookah ? 'Два чека: «Кальяны» и «Кухня и бар»' : 'Всё одним общим чеком'),
        ),
      ];

  /// Кассовый чек по 54-ФЗ — для этого счёта.
  Widget _fiscalToggle() => _toggleRow(
      'Распечатать фискальный чек', _printFiscalReceipt, (v) => setState(() => _printFiscalReceipt = v),
      hint: _aggIssuesReceipt && _printFiscalReceipt
          ? 'Касса чек не пробьёт: его пробивает агрегатор (${_aggChoice!.label})'
          : _noFiscal
              ? 'Выключен только для этого счёта'
              : _autoCharge > 0
                  ? '«Оплатить» само отправит на терминал ${rub(_autoCharge)}'
                      '${_tipsSplit.terminal > 0.004 ? ' (вместе с чаевыми)' : ''} и пробьёт кассовый чек'
                  : null);

  /// Онлайн-кассы нет: тумблер «пробить» ничего бы не сделал. Говорим прямо,
  /// что напечатается и где подключить.
  Widget _noKassaCard() => Container(
        key: const ValueKey('no-kassa'),
        width: double.infinity,
        decoration: BoxDecoration(
          color: AppColors.wash(AppColors.warning, 0.10),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: AppColors.wash(AppColors.warning, 0.35)),
        ),
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Кассовый чек не пробьётся', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(
              'Онлайн-касса не подключена. Напечатается только счёт об оплате, кассовый чек он не заменяет. '
              'Подключить: Админ, «Интеграции», «Онлайн-касса (54-ФЗ)».',
              style: TextStyle(fontSize: 13.5, height: 1.35, color: AppColors.textMuted)),
        ]),
      );

  /// Касса подключена, а чек на этот счёт выключили.
  bool get _noFiscal =>
      kSaasMode && !_printFiscalReceipt && !_training && !_closeWithoutPayment && kassaService.isAvailable;

  // Переключение в «без оплаты» обязано вернуть уже списанные
  // бонусы/сертификат: чек закрывается за счёт заведения, а не
  // деньгами гостя, и они не должны сгореть.
  Widget _noPayToggle() => _toggleRow('Закрыть без оплаты', _closeWithoutPayment, (v) async {
        if (v && _terminalPending) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content:
                  Text('С терминала уже списано ${_fmt(_terminalCharged)} ${AppConstants.currencySymbol} — '
                      'закройте чек оплатой или верните деньги на терминале и откройте оплату заново')));
          return;
        }
        if (v && _hasPendingRedemptions) await _rollbackRedemptions();
        if (mounted) setState(() => _closeWithoutPayment = v);
      });

  /// Способы оплаты, суммы и что с ними не так.
  List<Widget> _moneyBlock() => [
      if (kSaasMode && !_closeWithoutPayment) ..._splitLink(),
      for (final m in _showFields ? _methods : const <_PaymentMethod>[])
        if (!(m == _depM && !_showDep) && !(m == _debtM && !_showDebt)) ...[
          _amountField(
            m,
            enabled: !_closeWithoutPayment,
            trailing: m == _terminal ? _terminalPayButton() : null,
          ),
          if (m == _agg && _aggregators.length > 1 && !_closeWithoutPayment) _aggregatorChips(),
        ],
      if (!kSaasMode && _quickAmounts.isNotEmpty && !_closeWithoutPayment)
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 4),
          child: Wrap(
            runSpacing: 4,
            children: _quickAmounts.map((v) {
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    shape: const StadiumBorder(),
                    backgroundColor: AppColors.isLight ? AppColors.surface : null,
                    side: BorderSide(color: AppColors.isLight ? AppColors.palette.fieldEdge : AppColors.textMuted),
                  ),
                  onPressed: () => _applyQuick(v),
                  child: Text(_fmt(v)),
                ),
              );
            }).toList(),
          ),
        ),
      if (!kSaasMode && !_closeWithoutPayment && _diff.abs() >= 0.01)
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 4),
          child: Text(
            _diff > 0
                ? 'Не хватает ${_fmt(_diff)} ${AppConstants.currencySymbol}'
                : _change > 0
                    ? 'Сдача ${_fmt(_change)} ${AppConstants.currencySymbol}'
                    : 'Переплата ${_fmt(-_diff)} ${AppConstants.currencySymbol} — сдачу можно дать только из наличных',
            style: TextStyle(
              color: _diff > 0 || _change == 0 ? AppColors.danger : AppColors.success,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      if (!_closeWithoutPayment && !_tipsCovered && _diff.abs() < 0.01)
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 4),
          child: Text(
            _aggAmount > 0.004
                ? 'Чаевые нельзя провести через агрегатор или «за счёт заведения» — '
                    'гость платит их наличными или картой'
                : 'Чаевые нельзя провести «за счёт заведения» — их платит гость',
            style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w500),
          ),
        ),
      if (_terminalShort)
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 4),
          child: Text(
            'Безналом уже получено ${_fmt(_terminalReceived)} ${AppConstants.currencySymbol} — '
            'в «Оплате с терминала» не может быть меньше',
            style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w500),
          ),
        ),
      if (_walletProblem != null && !_closeWithoutPayment)
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 4),
          child: Text(
            _walletProblem!,
            style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w500),
          ),
        ),
      if (_aggProblem != null)
        Padding(
          padding: const EdgeInsets.only(top: 4, bottom: 4),
          child: Text(
            _aggProblem!,
            style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w500),
          ),
        ),
      ];

  /// Чем платит гость — одним нажатием (SaaS): вся сумма встаёт на способ.
  List<Widget> _methodPicker() {
    final single = _single;
    final low = MediaQuery.sizeOf(context).height < 700;
    Widget tile(_PaymentMethod m, IconData icon, String label) {
      final on = single == m && !_fieldsNeeded;
      final color = on ? AppColors.palette.onChipSelected : AppColors.textMuted;
      return Expanded(
        child: Semantics(
          button: true,
          selected: on,
          child: Material(
            color: on ? AppColors.palette.chipSelected : AppColors.secondary,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
            child: InkWell(
              key: ValueKey('pay-${m.label}'),
              borderRadius: BorderRadius.circular(24),
              onTap: _busy || _terminalBusy ? null : () => _choose(m),
              child: SizedBox(
                height: low ? 62 : 78,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(icon, size: 25, color: color),
                    SizedBox(height: low ? 2 : 6),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      // Подписи плиток — одного размера и при крупном шрифте.
                      child: Text(label,
                          textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.1),
                          style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: on ? AppColors.palette.onChipSelected : AppColors.textPrimary)),
                    ),
                  ]),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final tiles = [
      tile(_cash, Icons.payments_outlined, 'Наличные'),
      tile(_card, Icons.credit_card, 'Картой'),
      tile(_terminal, _qrTerminal ? Icons.qr_code_2 : Icons.point_of_sale_outlined, _qrTerminal ? 'QR / СБП' : 'Терминал'),
      if (_aggregators.isNotEmpty) tile(_agg, Icons.delivery_dining_outlined,
          _aggregators.length == 1 ? _aggregators.first.label : _aggChoice?.label ?? 'Агрегатор'),
    ];
    // Банк терминала попадает в отчёт только через кнопку терминала.
    final left = toKop(_terminal.parse() - _terminalReceived);
    final charge = !_showFields && single == _terminal && !_training && _autoCharge == 0 && left > 0.004;
    return [
      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (var i = 0; i < tiles.length; i++) ...[if (i > 0) const SizedBox(width: 8), tiles[i]],
      ]),
      if (!_showFields && single == _terminal && !_training && paymentTerminalService is NetworkTerminalService)
        const Padding(padding: EdgeInsets.only(top: 6), child: TerminalLinkLine()),
      if (charge) const SizedBox(height: 10),
      if (charge)
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(50)),
          onPressed: _terminalBusy || _busy ? null : _payViaTerminal,
          icon: _terminalBusy
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : Icon(_qrTerminal ? Icons.qr_code_2 : Icons.point_of_sale_outlined, size: 20),
          label: Text(_qrTerminal
              ? 'Показать QR на ${rub(left)}'
              : 'Провести ${rub(left)} на терминале'),
        ),
      if (_terminalCharged > 0.004)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text('Терминал провёл ${rub(_terminalCharged)}',
              style: TextStyle(color: AppColors.success, fontWeight: FontWeight.w600)),
        ),
    ];
  }

  /// Наличными и картой пополам, агрегатор, за счёт заведения — поля сумм.
  List<Widget> _splitLink() => [
      if (!_fieldsNeeded)
        TextButton.icon(
          onPressed: () {
            final open = !_fieldsOpen;
            _flip(ReceiptToggles.fields, open, false, () => _fieldsOpen = open);
          },
          icon: Icon(_fieldsOpen ? Icons.expand_less : Icons.call_split_rounded, size: 18),
          label: Text(_fieldsOpen ? 'Свернуть суммы' : 'Разделить оплату или другой способ'),
        ),
    ];

  /// Сколько гость даёт наличными: ровно, купюрами или другая сумма.
  Widget _cashGrid() {
    final rest = toKop(_due - (_paidTotal - _cash.parse()));
    if (rest <= 0.004) return const SizedBox.shrink();
    final notes = _quickAmounts;
    Widget chip(String label, bool on, VoidCallback tap) => OutlinedButton(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size.fromHeight(46),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            backgroundColor: on ? AppColors.palette.chipSelected : AppColors.secondary,
          ),
          onPressed: tap,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(label,
                style: TextStyle(
                    fontSize: 16,
                    fontWeight: on ? FontWeight.w700 : FontWeight.w600,
                    color: on ? AppColors.palette.onChipSelected : AppColors.textPrimary)),
          ),
        );
    final given = _cash.parse();
    final chips = [
      chip('Без сдачи', (given - rest).abs() < 0.005, () => _applyQuick(rest)),
      for (final v in notes) chip(rub(v).replaceAll(RegExp(r'\s?₽'), ''), (given - v).abs() < 0.005, () => _applyQuick(v)),
      chip('Другая', given > rest + 0.004 && !notes.contains(given), _otherCash),
    ];
    Widget sum(String label, double v, {bool end = false}) => Column(
          crossAxisAlignment: end ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(rub(v),
                  key: end ? const ValueKey('pay-change') : null,
                  style: TextStyle(
                      fontSize: 25,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.7,
                      height: 1.2,
                      color: end && v > 0 ? AppColors.accent : AppColors.textPrimary,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ),
          ],
        );
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(26)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(child: sum('Гость даёт', given)),
          const SizedBox(width: 12),
          Expanded(child: Align(alignment: Alignment.centerRight, child: sum('Сдача', _change, end: true))),
        ]),
        const SizedBox(height: 10),
        LayoutBuilder(builder: (context, box) {
          final cols = box.maxWidth >= 560 ? chips.length : (chips.length == 4 ? 4 : 3);
          final w = (box.maxWidth - 8 * (cols - 1)) / cols;
          return Wrap(spacing: 8, runSpacing: 8, children: [for (final c in chips) SizedBox(width: w, child: c)]);
        }),
      ]),
    );
  }

  /// Гость дал не круглую сумму — сразу поле с клавиатурой.
  void _otherCash() {
    setState(() {
      _fieldsOpen = true;
      _chosen = null;
      _revealed.add(_cash);
      _editingStarted.remove(_cash);
      _onEditingTap(_cash);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _cash.focusNode.requestFocus();
    });
  }

  /// Чем платит гость и «Оплатить» — всегда на виду, не ниже длинного
  /// экрана (SaaS).
  Widget _payPanel() {
    final (String, Color, double)? status = _closeWithoutPayment
        ? null
        : _diff > 0.009
            ? ('Не хватает ${rub(_diff)}', AppColors.danger, 15)
            : _change > 0
                // Сдача крупно — в «Гость даёт»; здесь — когда та свёрнута.
                ? (_showCash ? null : ('Сдача ${rub(_change)}', AppColors.success, 20))
                : _diff < -0.009
                    ? ('Переплата ${rub(-_diff)} — сдача только из наличных', AppColors.danger, 15)
                    : null;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (!_closeWithoutPayment) ..._methodPicker(),
            if (_showCash) _cashGrid(),
            const SizedBox(height: 12),
            if (status != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(status.$1,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: status.$2, fontSize: status.$3, fontWeight: FontWeight.w700)),
              ),
            if (_bill != null) _billNote() else if (_billOn) _billButton(),
            FilledButton(
              key: const ValueKey('pay-button'),
              style: FilledButton.styleFrom(
                minimumSize: Size.fromHeight(MediaQuery.sizeOf(context).height < 700 ? 58 : 64),
              ),
              onPressed: _canPay && !_busy && !_terminalBusy ? _pay : null,
              child: _busy
                  ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                  : FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                          _closeWithoutPayment
                              ? 'Закрыть без оплаты'
                              : 'Оплатить ${rub(_due)}${_autoCharge > 0 ? (_qrTerminal ? ' по QR' : ' на терминале') : ''}'
                                  '${_noFiscal ? ' без кассового чека' : ''}',
                          style: const TextStyle(fontSize: 18.5, fontWeight: FontWeight.w700)),
                    ),
            ),
          ]);
  }

  /// «Чек гостю»: официант относит чек к столу, деньги берут потом. У стойки
  /// хватает одной кнопки «Оплатить» — касса сначала пробьёт чек.
  Widget _billButton() {
    final ready = _canPay && !_busy && !_terminalBusy;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(children: [
        Expanded(
          child: OutlinedButton.icon(
            key: const ValueKey('pay-bill'),
            onPressed: ready ? _giveBill : null,
            icon: const Icon(Icons.receipt_long_outlined, size: 20),
            label: const FittedBox(fit: BoxFit.scaleDown, child: Text('Чек гостю')),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextButton(
            key: const ValueKey('pay-bill-credit'),
            onPressed: !_busy && !_terminalBusy && _total > 0.004 ? () => _giveBill(credit: true) : null,
            child: const Text('Гость не решил, чем платит', textAlign: TextAlign.center, maxLines: 2),
          ),
        ),
      ]),
    );
  }

  Widget _billNote() {
    final b = _bill!;
    // Сумма не рвётся между строками.
    final sum = rub(b.total).replaceAll(' ', '\u00A0');
    final t = '${b.at.hour.toString().padLeft(2, '0')}:${b.at.minute.toString().padLeft(2, '0')}';
    return Container(
      key: const ValueKey('pay-bill-note'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
      decoration: BoxDecoration(color: AppColors.wash(AppColors.success, .12), borderRadius: BorderRadius.circular(16)),
      child: Row(children: [
        Icon(Icons.receipt_long_rounded, size: 20, color: AppColors.success),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
              b.unsure
                  ? 'Чек на $sum отправлен в кассу в $t, ответа пока нет'
                  : 'Чек на $sum пробит в $t${b.credit ? '. Способ оплаты гость выберет' : ''}',
              style: const TextStyle(fontSize: 13.5, height: 1.3)),
        ),
        TextButton(
          key: const ValueKey('pay-bill-drop'),
          onPressed: _busy || _terminalBusy ? null : _askDropBill,
          child: const Text('Отменить'),
        ),
      ]),
    );
  }

  Future<void> _askDropBill() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Отменить кассовый чек?'),
        content: Text('Касса пробьёт чек возврата на ${rub(_bill?.total ?? 0)}. Счёт останется открытым. '
            'Если гость просто поменял блюда или способ оплаты, отменять не нужно — касса сама всё исправит при оплате.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Оставить')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Отменить чек')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    final sum = _bill?.total ?? 0;
    if (await _dropBill()) {
      unawaited(AuditLogService.instance.log(
          action: 'bill_receipt_cancelled',
          employeeName: AppLock.instance.employee?.name ?? widget.session.employeeName,
          employeeId: AppLock.instance.employee?.id ?? '',
          sessionId: widget.session.id,
          tableName: widget.session.tableName,
          amount: sum));
    }
    if (mounted) setState(() => _busy = false);
  }

  /// Наличные выбраны, и суммы не разложены по полям вручную.
  bool get _showCash => !_closeWithoutPayment && _cash.parse() > 0.004;

  /// Кнопка «Оплатить с терминала» — рядом с полем суммы способа «Оплата с
  /// терминала». Что именно произойдёт, решает выбранный в Настройки →
  /// Интеграции способ (см. [paymentTerminalService]): спросить кассира,
  /// отправить сумму на терминал по кабелю или показать QR на экране.
  bool get _qrTerminal =>
      paymentTerminalService is GatewayQrTerminalService || paymentTerminalService is TinkoffSbpQrTerminalService;

  Widget _terminalPayButton() {
    return Padding(
      padding: const EdgeInsets.only(left: 8),
      child: SizedBox(
        height: 40,
        width: 40,
        child: _terminalBusy
            ? const Padding(
                padding: EdgeInsets.all(8),
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : IconButton(
                onPressed: _closeWithoutPayment ? null : _payViaTerminal,
                tooltip: _qrTerminal ? 'Показать QR для оплаты' : 'Оплатить с терминала',
                icon: Icon(_qrTerminal ? Icons.qr_code_2 : Icons.point_of_sale_outlined),
                style: IconButton.styleFrom(
                  backgroundColor: AppColors.isLight ? AppColors.surface : AppColors.surfaceElevated,
                  side: AppColors.isLight ? BorderSide(color: AppColors.palette.fieldEdge) : null,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                ),
              ),
      ),
    );
  }

  /// Депозит и долг гостя (SaaS): чем гость может заплатить, депозит
  /// стола и «погасить долг вместе со счётом» — карточкой над полями оплаты.
  /// Два юрлица: какая часть счёта уйдёт на какую кассу (до скидки —
  /// скидка делится по позициям каждого чека).
  Widget _entitiesNote() {
    var a = 0.0, b = 0.0;
    for (final l in widget.session.orderItems) {
      final v = l.price * l.qty;
      if (entityOfLine(l) == '2') {
        b += v;
      } else {
        a += v;
      }
    }
    if (b <= 0) return const SizedBox.shrink();
    final second = kassa2Name.isEmpty ? 'второе юрлицо' : '«$kassa2Name»';
    return Padding(
      key: const ValueKey('pay-entities'),
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.receipt_long_outlined, size: 18, color: AppColors.textMuted),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            a > 0
                ? 'Два кассовых чека: основное юрлицо — ${_fmt(a)} ₽, $second — ${_fmt(b)} ₽. Оплата делится между ними сама.'
                : 'Весь счёт — на кассу $second: ${_fmt(b)} ₽.',
            style: TextStyle(fontSize: 13, color: AppColors.textMuted),
          ),
        ),
      ]),
    );
  }

  Widget _walletSection() {
    final g = _guest;
    final rows = <Widget>[];
    if (widget.tableDeposit > 0) {
      final ordered = TableDeposit.orderedOf(widget.session.orderItems, widget.session.discountPercent);
      final short = TableDeposit.shortfall(widget.tableDeposit, ordered);
      final burnLine = widget.session.orderItems.where(TableDeposit.isLine).fold<double>(0, (a, i) => a + i.total);
      rows.add(_walletLine(
        Icons.table_bar_outlined,
        'Депозит стола ${walletRub(widget.tableDeposit)}',
        burnLine > 0.004
            ? 'Заказано на ${walletRub(ordered)} — недобор ${walletRub(burnLine)} уже в счёте'
            : short > 0.004
                ? 'Заказано на ${walletRub(ordered)} — до депозита ${walletRub(short)}, недобор не сгорает'
                : 'Депозит выбран: заказано на ${walletRub(ordered)}',
        AppColors.brass,
      ));
    }
    if (g == null) {
      rows.add(_walletLine(
        Icons.person_search_outlined,
        'Депозит и долг гостя',
        'Найдите гостя по телефону в «Бонусах гостя» — тогда можно оплатить с его депозита'
            '${WalletSettings.debtsOn ? ' или записать счёт в долг' : ''}.',
        AppColors.textMuted,
      ));
    } else {
      final chips = <Widget>[
        if (WalletSettings.depositsOn) _walletChip('Депозит', g.depositBalance, walletDepositColor),
        if (WalletSettings.debtsOn) _walletChip('Долг', g.debtBalance, walletDebtColor),
        if (WalletSettings.debtsOn) _walletChip('Можно в долг', debtRoom(g), AppColors.textMuted),
      ];
      rows.add(Wrap(spacing: 8, runSpacing: 8, children: chips));
      if (WalletSettings.debtsOn && WalletSettings.debtRepayOnPay && g.debtBalance > 0.004) {
        rows.add(const SizedBox(height: 4));
        rows.add(SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Погасить долг вместе со счётом', style: TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text('Гость платит сверх счёта — сумма уходит в погашение долга отдельным чеком',
              style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
          value: _repay,
          onChanged: (v) => setState(() {
            _repay = v;
            if (v && _repayCtrl.text.trim().isEmpty) _repayCtrl.text = _fmt(g.debtBalance);
          }),
        ));
        if (_repay) {
          rows.add(Row(children: [
            Expanded(
              child: TextField(
                controller: _repayCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: 'В погашение долга',
                  suffixText: AppConstants.currencySymbol,
                  helperText: 'Долг ${walletRub(g.debtBalance)}',
                ),
              ),
            ),
            const SizedBox(width: 12),
            SegmentedButton<String>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 'cash', label: Text('Наличные')),
                ButtonSegment(value: 'card', label: Text('Карта')),
              ],
              selected: {_repayMethod},
              onSelectionChanged: (v) => setState(() => _repayMethod = v.first),
            ),
          ]));
          if (_repayAmount > 0.004) {
            rows.add(Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                'Взять с гостя всего: ${walletRub(_due + _repayAmount)} — счёт ${walletRub(_due)} + долг ${walletRub(_repayAmount)}',
                style: TextStyle(fontWeight: FontWeight.w700, color: walletDebtColor),
              ),
            ));
          }
        }
      }
    }
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: Color.alphaBlend(AppColors.brass.withValues(alpha: AppColors.isLight ? 0.05 : 0.08), AppColors.surface),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: AppColors.brass.withValues(alpha: 0.35), width: 0.8),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(g == null ? 'ДЕПОЗИТ И ДОЛГ' : 'ГОСТЬ · ${g.name.isEmpty ? 'без имени' : g.name}'.toUpperCase(),
            style: AppFonts.overline.copyWith(color: AppColors.brass)),
        const SizedBox(height: 10),
        ...rows,
      ]),
    );
  }

  Widget _walletLine(IconData icon, String title, String text, Color color) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 2),
              Text(text, style: TextStyle(fontSize: 13, color: AppColors.textMuted, height: 1.3)),
            ]),
          ),
        ]),
      );

  Widget _walletChip(String label, double amount, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: color.withValues(alpha: AppColors.isLight ? 0.08 : 0.12),
          borderRadius: BorderRadius.circular(40),
          border: Border.all(color: color.withValues(alpha: 0.35), width: 0.8),
        ),
        child: Text.rich(TextSpan(children: [
          TextSpan(text: '$label  ', style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
          TextSpan(
              text: walletRub(amount),
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
        ])),
      );

  Widget _amountField(_PaymentMethod method, {required bool enabled, Widget? trailing}) {
    final revealed = _revealed.contains(method);
    final field = TextField(
      controller: method.controller,
      focusNode: method.focusNode,
      enabled: enabled,
      // Пока сумма ещё не перенесена первым тапом, поле только на чтение —
      // это не даёт системе показать клавиатуру, даже если поле получит
      // фокус. После первого тапа (revealed == true) поле становится
      // обычным редактируемым.
      readOnly: !revealed,
      showCursor: revealed,
      onTap: revealed ? () => _onEditingTap(method) : null,
      textAlign: TextAlign.right,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      inputFormatters: [
        FilteringTextInputFormatter.allow(RegExp(r'[0-9,.]')),
      ],
      style: TextStyle(fontSize: 16, color: enabled ? AppColors.textPrimary : AppColors.textMuted),
      decoration: InputDecoration(
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        filled: true,
        fillColor: enabled ? AppColors.surface : AppColors.surfaceElevated,
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(6),
          borderSide: BorderSide(color: AppColors.isLight ? AppColors.palette.fieldEdge : AppColors.textMuted),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(6),
          borderSide: BorderSide(color: AppColors.accent, width: 1.6),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(6),
          borderSide: BorderSide(color: AppColors.border),
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(child: Text(method.label, style: const TextStyle(fontSize: 16))),
          SizedBox(
            width: kSaasMode ? 132 : 180,
            child: GestureDetector(
              // Перехватываем самый первый тап поверх поля, пока оно ещё
              // read-only: AbsorbPointer ниже не даёт этому тапу дойти до
              // самого TextField (а значит — не даёт ему поймать фокус и
              // открыть клавиатуру), а этот обработчик просто переносит
              // сумму в поле. Как только сумма перенесена (revealed),
              // GestureDetector.onTap отключается и тапы идут напрямую в
              // TextField как обычно.
              behavior: HitTestBehavior.translucent,
              onTap: (!enabled || revealed) ? null : () => _revealAmount(method),
              child: AbsorbPointer(
                absorbing: enabled && !revealed,
                child: field,
              ),
            ),
          ),
          if (trailing != null) trailing,
        ],
      ),
    );
  }

  Widget _contactField() {
    if (kSaasMode) {
      // Письмо шлёт почта заведения; не подключена — адрес нужен только
      // онлайн-кассе: электронный чек гостю отправит ОФД.
      final own = VenueService.instance.cached.mailReceipts;
      if (!own && !kassaService.isAvailable) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: TextField(
          key: const Key('pay-email'),
          controller: _contactCtrl,
          keyboardType: TextInputType.emailAddress,
          autocorrect: false,
          onChanged: (_) => _contactTyped = true,
          decoration: InputDecoration(
            labelText: 'Чек на почту гостю',
            hintText: 'anna@mail.ru, необязательно',
            helperText: own ? null : 'Отправит оператор фискальных данных вашей кассы',
            helperMaxLines: 2,
            prefixIcon: const Icon(Icons.forward_to_inbox_outlined),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          const Expanded(child: Text('Номер телефона / email гостя:', style: TextStyle(fontSize: 16))),
          SizedBox(
            width: 180,
            child: TextField(
              controller: _contactCtrl,
              textAlign: TextAlign.right,
              keyboardType: TextInputType.emailAddress,
              style: TextStyle(fontSize: 16, color: AppColors.textPrimary),
              decoration: InputDecoration(
                isDense: true,
                // Не «0», как у сумм выше: поле необязательное и не денежное —
                // сюда касса отправит электронный чек.
                hintText: 'необязательно',
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                filled: true,
                fillColor: AppColors.surface,
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(6),
                  borderSide: BorderSide(color: AppColors.isLight ? AppColors.palette.fieldEdge : AppColors.textMuted),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(6),
                  borderSide: BorderSide(color: AppColors.accent, width: 1.6),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Переключается нажатием на всю строку, а не только на сам маленький
  /// переключатель — на планшете в спешке по нему легко промахнуться.
  Widget _toggleRow(String label, bool value, void Function(bool) onChanged, {String? hint}) {
    return MergeSemantics(
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => onChanged(!value),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: hint == null
                    ? Text(label, style: const TextStyle(fontSize: 16))
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(label, style: const TextStyle(fontSize: 15)),
                          Text(hint, style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
                        ],
                      ),
              ),
              Switch(value: value, onChanged: onChanged),
            ],
          ),
        ),
      ),
    );
  }
}

/// Кому и сколько чаевых добавить к счёту (кассир вводит со слов гостя).
class _AddTipDialog extends StatefulWidget {
  final List<TipTeamMember> team;
  final double bill;
  final String Function(double) fmt;
  const _AddTipDialog({required this.team, required this.bill, required this.fmt});

  @override
  State<_AddTipDialog> createState() => _AddTipDialogState();
}

class _AddTipDialogState extends State<_AddTipDialog> {
  final _amount = TextEditingController();

  /// id получателя; '' — всей смене.
  late String _to = widget.team.length == 1 ? widget.team.first.id : '';

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final amount = parseNumber(_amount.text.replaceAll(',', '.').trim()) ?? 0;
    return AlertDialog(
      scrollable: true,
      title: const Text('Чаевые к счёту'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DropdownButtonFormField<String>(
              isExpanded: true,
              initialValue: _to,
              decoration: const InputDecoration(labelText: 'Кому'),
              items: [
                if (widget.team.length != 1) const DropdownMenuItem(value: '', child: Text('Всей смене (поровну)')),
                for (final m in widget.team)
                  DropdownMenuItem(
                    value: m.id,
                    child: Text([
                      m.name,
                      AppConstants.positionGuestLabel(m.position),
                    ].where((e) => e.isNotEmpty).join(' · ')),
                  ),
              ],
              onChanged: (v) => setState(() => _to = v ?? ''),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _amount,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9,.]'))],
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(labelText: 'Сумма', suffixText: '₽'),
            ),
            if (widget.bill > 0) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                children: [
                  for (final p in const [5, 10, 15])
                    ActionChip(
                      label: Text('$p% · ${widget.fmt(tipFromPercent(widget.bill, p))}'),
                      onPressed: () => setState(() => _amount.text = widget.fmt(tipFromPercent(widget.bill, p))),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(
          onPressed: amount <= 0
              ? null
              : () {
                  final to = widget.team.where((m) => m.id == _to && _to.isNotEmpty).firstOrNull;
                  Navigator.pop(context, (to: to, amount: amount));
                },
          child: const Text('Добавить'),
        ),
      ],
    );
  }
}
