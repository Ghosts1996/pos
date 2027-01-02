// ignore_for_file: invalid_use_of_visible_for_testing_member — это тест
// Чек глазами кассы: то, что уйдёт каждой онлайн-кассе, читаем обратно в
// один вид, чтобы сверять их одинаково.
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/services/atol_local_kassa.dart';
import 'package:hookah_pos/services/evotor/evotor.dart';
import 'package:hookah_pos/services/kassa_more.dart';
import 'package:hookah_pos/services/kassa_service.dart';

int kop(num v) => (v * 100).round();

typedef SeenLine = ({int sum, int object, int unit, double qty, String code, String industry});

class Seen {
  final bool refund;
  final int method; // тег 1214
  final int total; // копейки
  final Map<String, int> pays;
  final List<SeenLine> lines;
  const Seen(this.refund, this.method, this.total, this.pays, this.lines);
  int get paid => pays.values.fold(0, (a, b) => a + b);
  int get items => lines.fold(0, (a, l) => a + l.sum);
}

Map<String, int> _sums(Iterable<(String, num)> list) {
  final out = <String, int>{};
  for (final (k, v) in list) {
    out[k] = (out[k] ?? 0) + kop(v);
  }
  return out;
}

List<Map> _maps(Object? l) => (l as List? ?? const []).cast<Map>();

final atol5 = AtolCloudKassaService(
    baseUrl: '', groupCode: 'G', login: 'l', password: 'p', companyInn: '1', companyEmail: 'a@b.ru', companyPaymentAddress: 'М');
final orange = OrangeDataKassaService(inn: '7700000000', clientCertPem: 'c', clientKeyPem: 'k');
final local = AtolLocalKassaService(address: '10.0.0.5');
final kkm = KkmServerKassaService(address: '10.0.0.5');
final cloud = CloudKassirKassaService(publicId: 'p', apiSecret: 's', inn: '7700000000');
final dreamkas = DreamkasCloudKassaService(token: 't', deviceId: 1);

const _atolMethod = {
  'full_prepayment': 1, 'prepayment': 2, 'advance': 3, 'full_payment': 4, 'partial_payment': 5, 'credit': 6, 'credit_payment': 7, //
};
const _localMethod = {
  'fullPrepayment': 1, 'prepayment': 2, 'advance': 3, 'fullPayment': 4, 'partialPayment': 5, 'credit': 6, 'creditPayment': 7, //
};
const _localObject = {
  'commodity': 1, 'excise': 2, 'job': 3, 'service': 4, 'payment': 10, 'another': 13, 'deposit': 19, //
  'exciseWithMarking': 31, 'commodityWithMarking': 33,
};

final Map<String, Seen Function(FiscalReceipt)> kassas = {
  'АТОЛ Онлайн': (r) {
    final d = atol5.buildReceiptBody(r)['receipt'] as Map;
    final items = _maps(d['items']);
    return Seen(r.refund, _atolMethod[items.first['payment_method']]!, kop(d['total'] as num),
        _sums([for (final p in _maps(d['payments'])) (const {0: 'cash', 1: 'card', 2: 'advance', 3: 'credit', 4: 'other'}[p['type']]!, p['sum'] as num)]), [
      for (final i in items)
        (
          sum: kop(i['sum'] as num), object: i['payment_object'] as int, unit: i['measure'] as int, qty: (i['quantity'] as num).toDouble(), //
          code: '${(i['mark_code'] as Map?)?.values.first ?? ''}', industry: '${_maps(i['sectoral_item_props']).firstOrNull?['value'] ?? ''}',
        ),
    ]);
  },
  'OrangeData': (r) {
    final c = orange.buildDocument(r)['content'] as Map;
    final items = _maps(c['positions']);
    return Seen(
        c['type'] == 2, items.first['paymentMethodType'] as int, r.items.fold(0, (a, i) => a + kop(i.sum)), //
        _sums([
          for (final p in _maps((c['checkClose'] as Map)['payments']))
            (const {1: 'cash', 2: 'card', 14: 'advance', 15: 'credit', 16: 'other'}[p['type']]!, p['amount'] as num),
        ]), [
      for (final (n, i) in items.indexed)
        (
          // Сумму строки OrangeData считает сама: цена × количество.
          sum: kop(r.items[n].sum), object: i['paymentSubjectType'] as int, unit: i['quantityMeasurementUnit'] as int, //
          qty: (i['quantity'] as num).toDouble(), code: '${i['itemCode'] ?? ''}', industry: '${(i['industryAttribute'] as Map?)?['value'] ?? ''}',
        ),
    ]);
  },
  'АТОЛ в зале': (r) {
    final t = local.buildTask(r);
    final items = _maps(t['items']);
    return Seen(
        t['type'] == 'sellReturn', _localMethod[items.first['paymentMethod']]!, kop(t['total'] as num), //
        _sums([
          for (final p in _maps(t['payments']))
            (
              const {'cash': 'cash', 'electronically': 'card', 'prepaid': 'advance', 'credit': 'credit', 'other': 'other'}[p['type']]!,
              p['sum'] as num
            ),
        ]), [
      for (final i in items)
        (
          sum: kop(i['amount'] as num), object: _localObject[i['paymentObject']]!, qty: (i['quantity'] as num).toDouble(), //
          unit: const {'piece': 0, 'kilogram': 11, 'liter': 41}[i['measurementUnit']]!,
          code: '${(i['imcParams'] as Map?)?['imc'] ?? ''}', industry: '${_maps(i['industryInfo']).firstOrNull?['industryAttribute'] ?? ''}',
        ),
    ]);
  },
  'kkmserver': (r) {
    final c = kkm.buildCheck(r);
    final items = [for (final s in _maps(c['CheckStrings'])) s['Register'] as Map];
    return Seen(
        c['TypeCheck'] == 1, items.first['SignMethodCalculation'] as int, items.fold(0, (a, i) => a + kop(i['Amount'] as num)), //
        _sums([
          ('cash', c['Cash'] as num), ('card', c['ElectronicPayment'] as num), ('advance', c['AdvancePayment'] as num), //
          ('credit', c['Credit'] as num), ('other', c['CashProvision'] as num),
        ]), [
      for (final i in items)
        (
          sum: kop(i['Amount'] as num), object: i['SignCalculationObject'] as int, unit: i['MeasureOfQuantity'] as int, //
          qty: (i['Quantity'] as num).toDouble(), code: '${(i['GoodCodeData'] as Map?)?['BarCode'] ?? ''}',
          industry: (i['GoodCodeData'] as Map?)?['ContainsSerialNumber'] == false ? 'mode=horeca' : '',
        ),
    ]);
  },
  'CloudKassir': (r) {
    final b = cloud.buildReceipt(r);
    final c = b['CustomerReceipt'] as Map, a = c['Amounts'] as Map;
    final items = _maps(c['Items']);
    return Seen(
        b['Type'] == 'IncomeReturn', items.first['Method'] as int, items.fold(0, (x, i) => x + kop(i['Amount'] as num)), //
        _sums([
          ('cash', a['Cash'] as num), ('card', a['Electronic'] as num), ('advance', a['AdvancePayment'] as num), //
          ('credit', a['Credit'] as num), ('other', a['Provision'] as num),
        ]), [
      for (final i in items)
        (
          sum: kop(i['Amount'] as num), object: i['Object'] as int, unit: i['UnitCode'] as int, qty: (i['Quantity'] as num).toDouble(), //
          code: '${i['RawMarkCode'] ?? ''}', industry: '${_maps(i['IndustryRequisiteCollection']).firstOrNull?['RequisiteValue'] ?? ''}',
        ),
    ]);
  },
  'Эвотор': (r) {
    final j = evotorReceiptJson(r);
    final items = _maps(j['items']);
    return Seen(
        r.refund, j['method'] as int, items.fold(0, (a, i) => a + kop(i['sum'] as num)), //
        _sums([
          for (final p in _maps(j['payments'])) (p['type'] == 'prepayment' ? 'advance' : p['type'] as String, p['sum'] as num),
        ]), [
      for (final i in items)
        (sum: kop(i['sum'] as num), object: 0, unit: 0, qty: (i['qty'] as num).toDouble(), code: '${i['mark'] ?? ''}', industry: ''),
    ]);
  },
  'Дримкас': (r) {
    final j = dreamkas.buildReceipt(r);
    return Seen(j['type'] == 'REFUND', fiscalMethodCode(r), (j['total'] as Map)['priceSum'] as int, {
      for (final p in _maps(j['payments']))
        const {'CASH': 'cash', 'CASHLESS': 'card', 'PREPAID': 'advance', 'CREDIT': 'credit', 'CONSIDERATION': 'other'}[p['type']]!: p['sum'] as int,
    }, [
      for (final i in _maps(j['positions']))
        (sum: i['priceSum'] as int, object: 0, unit: 0, qty: (i['quantity'] as int) / 1000, code: '', industry: ''),
    ]);
  },
};
