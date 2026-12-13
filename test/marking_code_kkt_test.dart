import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/marking_code.dart';

void main() {
  const gs = '\u001D';
  test('код для кассы: GS восстанавливается, префикс сканера убирается', () {
    if (!kSaasMode) return;
    // Сканер-«пистолет» потерял GS.
    final a = MarkingCode.tryParse('010460043952693621ABC9312345678' '93' 'dGVz')!;
    expect(a.serial, 'ABC9312345678', reason: 'серийник 13 знаков с «93» внутри');
    expect(a.forKkt, '010460043952693621ABC9312345678${gs}93dGVz');
    // С настоящим GS — как есть.
    const withGs = '010460043952693621SPecu2/hSFxWq${gs}93zPHt';
    expect(MarkingCode.tryParse(withGs)!.forKkt, withGs);
    // Префикс символики.
    expect(MarkingCode.tryParse(']d2$withGs')!.forKkt, withGs);
  });
}
