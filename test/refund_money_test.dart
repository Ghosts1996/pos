import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/refund_money.dart';

void main() {
  SessionModel check({double cash = 0, double terminal = 0, double card = 0, double online = 0, double deposit = 0, double debt = 0}) =>
      SessionModel(
          id: 's', tableId: 't', tableName: '1', employeeName: '', startTime: DateTime(2026), plannedEnd: DateTime(2026),
          paymentCash: cash, paymentTerminal: terminal, paymentCard: card, guestPaidTotal: online,
          paymentDeposit: deposit, paymentDebt: debt);

  test('каждый способ оплаты — своя подсказка, онлайн не считаем картой', () {
    expect(refundMoneyHints(check()), isEmpty);
    final all = refundMoneyHints(check(cash: 100, terminal: 700.3, card: 50, online: 200.1, deposit: 30, debt: 20));
    expect(all.length, 5);
    expect(all[1], allOf(startsWith('Картой 550'), contains('на терминале')), reason: '700,30 + 50 − 200,10');
    expect(all[2], allOf(contains('200'), contains('попросит банк')));
    expect(refundMoneyHints(check(terminal: 50), terminalLinked: true).single, contains('отправит возврат на терминал'));
    expect(refundMoneyHints(check(terminal: 200, online: 200)).single, startsWith('Онлайн'));
  });
}
