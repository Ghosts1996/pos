import '../models/session_model.dart';
import 'money.dart';

/// Как вернуть гостю деньги по этому чеку — по строке на каждый способ
/// оплаты. Наличные, депозит и долг касса возвращает сама, а карту и оплату
/// онлайн — нет: раньше окно возврата об этом молчало, и гость уходил без денег.
///
/// [terminalLinked] — терминал связан с кассой и вернёт деньги по её команде.
List<String> refundMoneyHints(SessionModel s, {bool terminalLinked = false}) {
  double left(double a, double b) => ((a - b) * 100).round() / 100;
  // Оплата гостя со стола и предоплата брони лежат в сумме терминала.
  final online = s.guestPaidTotal > s.paymentTerminal ? s.paymentTerminal : s.guestPaidTotal;
  final card = left(s.paymentTerminal + s.paymentCard, online);
  return [
    if (s.paymentCash > 0.004) 'Наличными ${rub(s.paymentCash)} — отдайте из кассы, выплата запишется сама.',
    if (card > 0.004) 'Картой ${rub(card)} — ${terminalLinked ? 'касса отправит возврат на терминал' : 'оформите возврат на терминале'}.',
    if (online > 0.004) 'Онлайн или предоплатой ${rub(online)} — онлайн-оплату касса попросит банк вернуть гостю, остальное верните так же, как приняли.',
    if (s.paymentDeposit > 0.004) 'С депозита ${rub(s.paymentDeposit)} — вернутся на депозит гостя сами.',
    if (s.paymentDebt > 0.004) 'В долг ${rub(s.paymentDebt)} — долг гостя уменьшится сам.',
    if (s.paymentAggregator > 0.004)
      'Через ${s.aggregatorName.isEmpty ? 'агрегатор' : s.aggregatorName} ${rub(s.paymentAggregator)} — возврат гостю оформляет агрегатор.',
  ];
}
