import 'package:cloud_firestore/cloud_firestore.dart';

import '../build_info.dart';
import '../data/app_db.dart';
import '../models/fiscal_receipt.dart';
import '../models/session_model.dart';
import 'app_scope.dart';
import 'fiscal_failed.dart';
import 'fiscal_hub.dart';
import 'fiscal_queue.dart';
import 'guest_receipt.dart';
import 'kassa_service.dart';
import 'people_directory.dart';

/// Кассовый чек до оплаты (SaaS). С 1 марта 2025 года общепит выдаёт гостю
/// бумажный кассовый чек до расчёта (54-ФЗ, ст. 1.2, п. 5.11), предчек его не
/// заменяет. Настройка `kassaBillFirst` в settings/integrations, по
/// умолчанию включена.
bool get billFirst => kSaasMode && _billFirst;
bool _billFirst = true;
void applyBillFirst(Map<String, dynamic> settings) => _billFirst = settings['kassaBillFirst'] != false;

/// Чек, который касса пробила до оплаты, — `sessions.billReceipt`. Счёт ещё
/// открыт; после оплаты [settle] говорит, что пробить ещё.
///
/// Два вида, как в рекомендациях ФНС для общепита: «полный расчёт» с
/// выбранным способом оплаты или, когда гость ещё не решил, чем платит, —
/// «передача в кредит», а после оплаты «оплата кредита».
class BillReceipt {
  /// По чеку на каждое юрлицо.
  final List<FiscalReceipt> parts;
  final DateTime at;
  final FiscalReceiptResult? result;

  /// Касса не ответила: пробит чек или нет, неизвестно. Повтор — с тем же
  /// номером, второй раз касса его не пробьёт.
  final bool unsure;
  const BillReceipt(this.parts, this.at, {this.result, this.unsure = false});

  double get total => _k(parts.fold(0, (a, p) => a + p.total));
  bool get credit => parts.every((p) => p.creditOnly);

  static double _k(double v) => (v * 100).roundToDouble() / 100;

  static BillReceipt? of(Object? raw) {
    if (raw is! Map || raw['parts'] is! List) return null;
    final parts = [
      for (final p in raw['parts'] as List)
        if (p is Map) FiscalReceipt.fromJson(Map<String, dynamic>.from(p)),
    ];
    if (parts.isEmpty) return null;
    String? t(String k) => raw[k] as String?;
    return BillReceipt(
      parts,
      DateTime.fromMillisecondsSinceEpoch((raw['at'] as num?)?.toInt() ?? 0),
      unsure: raw['unsure'] == true,
      result: t('fd') == null
          ? null
          : FiscalReceiptResult.success(fiscalDocumentNumber: t('fd'), fiscalSign: t('fp'), fnNumber: t('fn'), receiptUrl: t('url')),
    );
  }

  /// Что пробить после оплаты: [fin] — чек, каким он должен быть.
  ///
  /// Совпал — ничего. Чек был «в кредит» — «оплата кредита» тем, чем гость
  /// заплатил. Поменяли блюда, скидку или способ оплаты — возврат прежнего и
  /// новый чек. Ответа кассы не было — сначала тот же чек ещё раз.
  static List<FiscalReceipt> settle(BillReceipt? before, List<FiscalReceipt> fin) =>
      [if (before != null && before.unsure) ...before.parts, ...changes(before, fin)];

  /// Чем [fin] отличается от уже пробитого.
  static List<FiscalReceipt> changes(BillReceipt? before, List<FiscalReceipt> fin) {
    if (before == null) return fin;
    final out = <FiscalReceipt>[];
    for (final e in {for (final p in before.parts) p.entity, for (final p in fin) p.entity}) {
      final was = before.parts.where((p) => p.entity == e).firstOrNull;
      final now = fin.where((p) => p.entity == e).firstOrNull;
      if (was == null) {
        out.add(now!);
      } else if (now == null) {
        out.add(was.asRefund());
      } else if (_same(was.items, now.items, (i) => '${i.toJson()}') && _same(_pays(was), _pays(now), (p) => '${p.type}|${_k(p.amount)}')) {
        continue;
      } else if (was.creditOnly && _same(was.items, now.items, (i) => '${i.toJson()}')) {
        final paid = [for (final p in _pays(now)) if (p.type != 'credit') p];
        final sum = _k(paid.fold(0, (a, p) => a + p.amount));
        if (sum > 0.004) out.add(_creditPaid(was, now, paid, sum));
      } else {
        out
          ..add(was.asRefund())
          ..add(now);
      }
    }
    return out;
  }

  static FiscalReceipt _creditPaid(FiscalReceipt was, FiscalReceipt now, List<FiscalPayment> paid, double sum) => FiscalReceipt(
        receiptId: '${was.receiptId}-pay',
        items: [
          FiscalReceiptItem(
            name: 'Оплата счёта',
            price: sum,
            quantity: 1,
            vat: was.entity == '2' ? kassa2DefaultVat : kassaDefaultVat,
            paymentObject: FiscalPaymentObject.payment,
            entity: was.entity,
          ),
        ],
        payments: paid,
        buyerContact: now.buyerContact,
        cashier: now.cashier,
        entity: was.entity,
        creditPayment: true,
      );

  static List<FiscalPayment> _pays(FiscalReceipt r) =>
      [for (final p in r.payments) if (p.amount > 0.004) p]..sort((a, b) => a.type.compareTo(b.type));

  static bool _same<T>(List<T> a, List<T> b, String Function(T) key) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (key(a[i]) != key(b[i])) return false;
    }
    return true;
  }

  // ------------------------------------------------------------ касса

  /// Пробить [parts] до оплаты и запомнить в счёте.
  ///
  /// Чек записывается в счёт раньше, чем уходит в кассу: погас экран или
  /// пропал ответ — следующая попытка спросит кассу о том же чеке, а не
  /// пробьёт второй. Другая касса успела пробить — вернётся её чек и null.
  static Future<(BillReceipt?, FiscalReceiptResult?)> issue(SessionModel s, List<FiscalReceipt> parts, {required int number, String by = ''}) async {
    final ref = AppScope.col('sessions').doc(s.id);
    BillReceipt named(int n) => BillReceipt(
        [for (final p in parts) p.copyWith(receiptId: '${s.id}-b$n${p.entity == '2' && parts.length > 1 ? '-2' : ''}')], DateTime.now(),
        unsure: true);
    final (other, bill) = await AppDb.instance.runTransaction((tx) async {
      final d = (await tx.get(ref)).data() ?? const <String, dynamic>{};
      final there = of(d['billReceipt']);
      if (there != null) return (there, null);
      final last = (d['billReceiptNo'] as num?)?.toInt() ?? 0;
      final n = last >= number ? last + 1 : number;
      final mine = named(n);
      tx.update(ref, {'billReceipt': _map(mine, by), 'billReceiptNo': n});
      return (null, mine);
    }).timeout(const Duration(seconds: 15));
    if (other != null) return (other, null);
    return send(s, bill!, by: by);
  }

  static Map<String, dynamic> _map(BillReceipt b, String by) => {
        // Почта и телефон гостя — только в справочнике.
        'parts': [for (final d in b.parts) {...d.toJson()}..remove('buyerContact')],
        'at': b.at.millisecondsSinceEpoch,
        'by': Pd.who(by),
        if (b.unsure) 'unsure': true,
        if (b.result?.fiscalDocumentNumber != null) ...{
          'fd': b.result!.fiscalDocumentNumber,
          'fp': b.result!.fiscalSign,
          'fn': b.result!.fnNumber,
          'url': b.result!.receiptUrl,
        },
      };

  /// Отправить записанный чек. null — касса отказала, чека нет.
  static Future<(BillReceipt?, FiscalReceiptResult)> send(SessionModel s, BillReceipt bill, {String by = ''}) async {
    final ref = AppScope.col('sessions').doc(s.id);
    final done = <FiscalReceipt>[];
    FiscalReceiptResult? first;
    for (final r in bill.parts) {
      // Мимо очереди: чек нужен сейчас, а не когда касса проснётся.
      final res = FiscalHub.remote ? await FiscalHub.send(r) : await FiscalQueue.sendSafe(kassaFor(r), r);
      if (res.unreachable || res.queued) return (bill, res);
      if (!res.success) {
        // Одна касса из двух пробила, вторая нет: первый чек вернём.
        await ref.update({'billReceipt': FieldValue.delete()});
        for (final d in done) {
          await refund(d, s);
        }
        return (null, res);
      }
      first ??= res;
      done.add(r);
      await GuestReceipt.saveFiscal(r, res, sessionId: s.id);
    }
    final ok = BillReceipt(bill.parts, bill.at, result: first);
    await ref.update({'billReceipt': _map(ok, by)});
    return (ok, first!);
  }

  static Future<void> refund(FiscalReceipt r, SessionModel s) async {
    final back = r.asRefund();
    final res = await FiscalQueue.send(back);
    if (!res.success && !res.queued) await FiscalFailed.keep(back, res.errorMessage ?? 'без описания', table: s.tableName);
  }

  /// Гость платить не будет или счёт закрывают без оплаты: чек возврата на
  /// каждый пробитый.
  static Future<void> cancel(SessionModel s, BillReceipt bill) async {
    await AppScope.col('sessions').doc(s.id).update({'billReceipt': FieldValue.delete(), 'fiscalResult': FieldValue.delete()});
    for (final p in bill.parts) {
      if (bill.unsure) {
        // Не знаем, пробит ли: сначала тот же чек. Отказ — возвращать нечего.
        final res = await FiscalQueue.send(p);
        if (!res.success && !res.queued) continue;
      }
      await refund(p, s);
    }
  }
}
