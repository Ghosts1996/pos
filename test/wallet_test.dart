import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/widgets/guest_wallet_card.dart';
import 'package:hookah_pos/models/client_models.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/services/atol_local_kassa.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/wallet_service.dart';
import 'package:hookah_pos/utils/service_charge.dart';
import 'package:hookah_pos/utils/table_deposit.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/widgets/wallet_widgets.dart';

// Депозиты и долги гостей (SaaS): лимиты, депозит стола, чеки по 54-ФЗ.
void main() {
  tearDown(WalletSettings.reset);

  ClientProfile guest({double dep = 0, double debt = 0, double? limit}) => ClientProfile(
        uid: 'g',
        createdAt: DateTime(2026),
        depositBalance: dep,
        debtBalance: debt,
        debtLimit: limit,
        debtSince: debt > 0 ? DateTime(2026, 11, 20) : null,
      );

  test('настройки: значения по умолчанию и разбор сумм', () {
    WalletSettings.apply(const {});
    expect(WalletSettings.debtLimit, 5000);
    expect(WalletSettings.debtShowGuest, isTrue);
    expect(WalletSettings.debtRepayOnPay, isTrue);
    expect(WalletSettings.tableDepositBurn, isFalse);
    WalletSettings.apply({'debtLimit': '7 500', 'debtShowGuest': false, 'tableDepositOn': true, 'tableDepositBurn': true});
    expect(WalletSettings.debtLimit, 7500);
    expect(WalletSettings.debtShowGuest, isFalse);
    expect(WalletSettings.tableDepositBurn, isTrue);
    expect(WalletSettings.cleanMoney('2500,50'), 2500.5);
    expect(WalletSettings.cleanMoney('-5', fallback: 9), 9);
  });

  test('лимит долга: общий, свой у гостя, исчерпан', () {
    WalletSettings.apply({'debtsOn': true, 'depositsOn': true, 'debtLimit': 5000});
    expect(debtRoom(guest()), 5000);
    expect(debtRoom(guest(debt: 4000)), 1000);
    expect(debtRoom(guest(debt: 6000)), 0);
    expect(debtRoom(guest(limit: 20000, debt: 1000)), 19000);
    expect(walletPaymentProblem(guest: guest(debt: 5000), deposit: 0, debt: 100, canGiveDebt: true), contains('исчерпан'));
    expect(walletPaymentProblem(guest: guest(dep: 300), deposit: 500, debt: 0, canGiveDebt: true), contains('300'));
    expect(walletPaymentProblem(guest: guest(dep: 300), deposit: 300, debt: 0, canGiveDebt: true), isNull);
    WalletSettings.apply({'debtsOn': false});
    expect(walletPaymentProblem(guest: guest(), deposit: 0, debt: 100, canGiveDebt: true), contains('выключены'));
  });

  test('ручной долг в истории: «+» к долгу, списание — «−»', () {
    WalletOp op(String k) => WalletOp(id: 'x', clientUid: 'g', kind: k, amount: 100, createdAt: DateTime(2026));
    expect(op('debt_manual').adds, isTrue);
    expect(op('debt_manual').isDebt, isTrue);
    expect(op('debt_writeoff').adds, isFalse);
    expect(walletOpTitle('debt_manual'), 'Долг записан вручную');
    expect(walletOpTitle('debt_writeoff'), 'Долг списан');
  });

  OrderItem item(String id, double price, {int qty = 1}) => OrderItem(menuItemId: id, name: id, price: price, qty: qty);

  test('депозит стола: недобор сгорает — строка в счёте, не сгорает — строки нет', () {
    final items = [item('a', 1200), item('b', 800)];
    expect(TableDeposit.syncList(items, deposit: 5000, burn: true), isTrue);
    expect(items.where(TableDeposit.isLine).single.price, 3000);
    // Дозаказали — недобор пересчитался.
    items.add(item('c', 1000));
    expect(TableDeposit.syncList(items, deposit: 5000, burn: true), isTrue);
    expect(items.where(TableDeposit.isLine).single.price, 2000);
    expect(TableDeposit.syncList(items, deposit: 5000, burn: true), isFalse, reason: 'уже верно');
    // Выбрали депозит — строка уходит.
    items.add(item('d', 2500));
    expect(TableDeposit.syncList(items, deposit: 5000, burn: true), isTrue);
    expect(items.any(TableDeposit.isLine), isFalse);
    // Не сгорает — строки нет никогда.
    final small = [item('a', 100)];
    expect(TableDeposit.syncList(small, deposit: 5000, burn: false), isFalse);
    expect(small.any(TableDeposit.isLine), isFalse);
    // Скидка 10%: заказ 4 000 зачитывается как 3 600.
    final disc = [item('a', 4000)];
    TableDeposit.syncList(disc, deposit: 5000, burn: true, discountPercent: 10);
    expect(disc.where(TableDeposit.isLine).single.price, 1400);
  });

  test('процент за обслуживание не берётся с недобора депозита', () {
    final items = [item('a', 1000), TableDeposit.line(4000)];
    expect(ServiceCharge.baseOf(items, 0), 1000);
  });

  test('чеки: в долг — «передача в кредит» или «частичный расчёт и кредит», погашение — «оплата кредита»', () {
    const goods = [FiscalReceiptItem(name: 'Цезарь', price: 600, quantity: 1)];
    const allCredit = FiscalReceipt(receiptId: 'a', items: goods, payments: [FiscalPayment('credit', 600)]);
    const part = FiscalReceipt(receiptId: 'b', items: goods, payments: [FiscalPayment('cash', 200), FiscalPayment('credit', 400)]);
    const deposit = FiscalReceipt(receiptId: 'c', items: goods, payments: [FiscalPayment('prepayment', 600)]);
    final repay = debtRepayReceipt(id: 'd', amount: 400, pay: 'card');

    expect(atolPaymentMethod(allCredit), 'credit');
    expect(atolPaymentMethod(part), 'partial_payment');
    expect(atolPaymentMethod(deposit), 'full_payment', reason: 'оплата с депозита — полный расчёт с зачётом аванса');
    expect(atolPaymentMethod(repay), 'credit_payment');
    expect(orangeDataPaymentMethod(allCredit), 6);
    expect(orangeDataPaymentMethod(part), 5);
    expect(orangeDataPaymentMethod(repay), 7);
    expect(AtolLocalKassaService.itemPaymentMethod(part), 'partialPayment');
    expect(AtolLocalKassaService.itemPaymentMethod(repay), 'creditPayment');
    expect(atolPaymentTypeCode('credit'), 3);
    expect(atolPaymentTypeCode('prepayment'), 2);
    expect(orangeDataPaymentTypeCode('credit'), 15);
    expect(AtolLocalKassaService.paymentType('credit'), 'credit');
    expect(repay.items.single.paymentObject, FiscalPaymentObject.payment);
    // Переплату наличными снимают с наличных, а не с «в долг».
    final balanced = balancePayments(const [FiscalPayment('cash', 500), FiscalPayment('credit', 400)], 600);
    expect(balanced.firstWhere((p) => p.type == 'credit').amount, 400);
    expect(balanced.firstWhere((p) => p.type == 'cash').amount, 200);
    // Чек в очереди переживает перезапуск с признаком «оплата кредита».
    expect(FiscalReceipt.fromJson(repay.toJson()).creditPayment, isTrue);
  });

  for (final scale in [1.0, 1.6]) {
    testWidgets('карточки кассы и гостя без переполнений (шрифт ×$scale)', (tester) async {
      WalletSettings.apply({'debtsOn': true, 'depositsOn': true});
      await tester.binding.setSurfaceSize(const Size(360, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final g = guest(dep: 125000, debt: 4800);
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 900), textScaler: TextScaler.linear(scale)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: Column(children: [
                WalletBalances(guest: g),
                WalletOpTile(
                  op: WalletOp(id: 'o', clientUid: 'g', kind: 'debt_give', amount: 4800, tableName: 'Диван у окна', by: 'Администратор Анна', createdAt: DateTime(2026, 11, 20, 21, 5)),
                ),
                if (kSaasMode) GuestWalletCard(profile: g),
              ]),
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('125'), findsWidgets);
      expect(find.text('Счёт в долг'), findsOneWidget);
    });
  }
}
