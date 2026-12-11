import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/printer_service.dart';

void main() {
  // Комментарий гостя с командой «открыть денежный ящик» (ESC p) и отрезом (GS V).
  const evil = 'Без лука\u001Bp\u0000\u0019ú\u001DV\u0001\nи соли';

  test('SaaS: управляющие байты из текста не доходят до принтера, перевод строки остаётся', () {
    for (final bytes in [Cp866Codec.encodeString(evil), Cp1251Codec.encodeString(evil)]) {
      if (kSaasMode) {
        expect(bytes.where((b) => b == 0x1B || b == 0x1D || b == 0x00), isEmpty);
        expect(bytes, contains(0x0A));
      } else {
        expect(bytes, contains(0x1B), reason: 'hookah-pos — как раньше');
      }
    }
    expect(stripPrinterControls(evil).contains('\u001B'), isFalse);
    expect(stripPrinterControls('Стол 5\nбез лука'), 'Стол 5\nбез лука');
  });
}
