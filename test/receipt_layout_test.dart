// Чек после оплаты (ZalPOS): позиции «кол-во x цена ..... сумма» одной
// строкой, собранной пробелами, — без ESC $, которую дешёвые принтеры
// не понимают (фото владельца 05.12.2026: суммы печатались строкой выше).
import 'package:esc_pos_utils_plus/esc_pos_utils_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/printer_service.dart';

bool _contains(List<int> hay, List<int> needle) {
  for (var i = 0; i + needle.length <= hay.length; i++) {
    var ok = true;
    for (var j = 0; j < needle.length; j++) {
      if (hay[i + j] != needle[j]) {
        ok = false;
        break;
      }
    }
    if (ok) return true;
  }
  return false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('строка «слева … справа» ровно по ширине ленты', () {
    expect(receiptPadRow('Стол', 'VIP 1', 32), ['Стол${' ' * 23}VIP 1']);
    expect(receiptPadRow('Стол', 'VIP 1', 32).single.length, 32);
    final long = receiptPadRow('Очень длинное название позиции в меню', '1 350', 32);
    expect(long, ['Очень длинное название позиции в меню', '1 350'.padLeft(32)]);
    expect(receiptPadRow('  без льда', '', 32), ['  без льда']);
    expect(receiptChars(PaperSize.mm80), 48);
    expect(receiptChars(PaperSize.mm58), 32);
  });

  test('чек ZalPOS: позиции и суммы одной строкой, без ESC \$', () async {
    if (!kSaasMode) return;
    final old = printEncoding;
    printEncoding = 'cp866c';
    try {
      final b = await buildReceiptBytes(ReceiptData(
        venueName: 'Колибри Лаунж',
        title: 'Кухня и бар',
        tableName: 'VIP 1',
        employeeName: 'Константин',
        closedAt: DateTime(2026, 12, 5, 20, 7),
        items: [
          ReceiptLine('Темное пиво x2', right: precheckMoney(500), name: 'Темное пиво', qty: 2, price: 250),
          ReceiptLine('Пиво нефильтрованное x1', right: precheckMoney(250), name: 'Пиво нефильтрованное', qty: 1, price: 250),
        ],
        total: 750,
        paymentMethod: 'карта 2100₽',
      ));
      const c = Cp866Codec();
      expect(_contains(b, c.encode(receiptPadRow('  2 x 250', '500', 32).single)), isTrue, reason: 'кол-во, цена и сумма одной строкой');
      expect(_contains(b, c.encode('Стол: VIP 1')), isTrue);
      expect(_contains(b, c.encode('Официант: Константин')), isTrue);
      expect(_contains(b, c.encode('Оплата всего счёта:')), isTrue, reason: 'чек разделён — оплата за весь счёт');
      expect(_contains(b, c.encode('750 р.')), isTrue);
      // ESC $ с ненулевой позицией — то, что дешёвые принтеры печатают криво.
      var shifted = false;
      for (var i = 0; i + 3 < b.length; i++) {
        if (b[i] == 0x1B && b[i + 1] == 0x24 && (b[i + 2] != 0 || b[i + 3] != 0)) shifted = true;
      }
      expect(shifted, isFalse, reason: 'без сдвига печати вправо командой');
      expect(_contains(b, const [0x1D, 0x56]), isTrue, reason: 'отрезка');
    } finally {
      printEncoding = old;
    }
  });

  test('чек ZalPOS картинкой тоже собирается', () async {
    if (!kSaasMode) return;
    final old = printEncoding;
    printEncoding = 'image';
    try {
      final b = await buildReceiptBytes(ReceiptData(
        venueName: 'Кафе', tableName: 'Стол 2', employeeName: 'Алина', closedAt: DateTime(2026, 12, 5),
        items: const [ReceiptLine('Чай x1', right: '200', name: 'Чай', qty: 1, price: 200), ReceiptLine('  без сахара')],
        total: 200, paymentMethod: 'Наличные',
      ));
      expect(b.take(3).toList(), [0x1D, 0x76, 0x30]);
    } finally {
      printEncoding = old;
    }
  });
}
