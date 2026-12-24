// Два юрлица — две кассы в зале: закрытие смены снимает Z-отчёт на обеих.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/utils/z_report.dart';

class _Kkt implements KassaService, LocalKkt {
  final calls = <String>[];
  ZFiscal answer = const ZFiscal(ok: true, shiftNumber: 7);
  @override
  bool get isAvailable => true;
  @override
  Future<ZFiscal> closeShift({String uuid = ''}) async {
    calls.add(uuid);
    return answer;
  }

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) => throw UnimplementedError();
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  tearDown(() {
    kassaService = NoKassaService();
    kassaService2 = NoKassaService();
    kassa2Kinds = const {};
    kassa2Name = '';
  });

  test('касс в зале нет — закрывать нечего', () async {
    expect(hasLocalKkt, isFalse);
    expect(await closeLocalKkts('z-1'), isNull);
  });

  test('одна касса — как раньше', () async {
    final k = _Kkt();
    kassaService = k;
    final f = await closeLocalKkts('z-1');
    expect([f!.ok, f.shiftNumber, f.parts], [true, 7, isEmpty]);
    expect(k.calls, ['z-1']);
  });

  test('две кассы: закрываем обе, повтор — только той, что не закрылась', () async {
    if (!kSaasMode) return;
    final a = _Kkt(), b = _Kkt()..answer = const ZFiscal(ok: false, error: 'нет бумаги');
    kassaService = a;
    kassaService2 = b;
    kassa2Kinds = {'bar'};
    kassa2Name = 'ИП Второй';
    var f = (await closeLocalKkts('z-1'))!;
    expect(f.ok, isFalse, reason: 'закрыто — только когда закрыты обе');
    expect(f.error, 'ИП Второй — нет бумаги');
    f = ZFiscal.fromMap(f.toMap()); // как после перезапуска кассы
    b.answer = const ZFiscal(ok: true);
    f = (await closeLocalKkts('z-1-r', was: f))!;
    expect([f.ok, f.error, f.shiftNumber], [true, '', 7]);
    expect(a.calls, ['z-1'], reason: 'закрытую второй раз не трогаем');
    expect(b.calls, ['z-1-2', 'z-1-r-2']);
  });
}
