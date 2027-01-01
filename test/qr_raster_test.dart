// QR на чеке картинкой: код читается камерой (проверяем по клеткам), поля вокруг
// есть, на 58 мм помещается, и встроенный принтер Эвотора его видит.
import 'package:esc_pos_utils_plus/esc_pos_utils_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/evotor/evotor.dart';
import 'package:hookah_pos/services/printer_service.dart';
import 'package:hookah_pos/services/printers/raster_text.dart';
import 'package:image/image.dart' as img;
import 'package:qr_flutter/qr_flutter.dart' show QrCode, QrErrorCorrectLevel, QrImage;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final url = 'https://pii.zalpos.ru/saas/pay/#${'Ab3' * 8}';

  for (final paper in [PaperSize.mm58, PaperSize.mm80]) {
    for (final size in [QRSize.size4, QRSize.size7, QRSize.size8]) {
      test('клетки на месте: ${paper.width} точек, размер ${size.value}', () async {
        final g = RasterGenerator(paper, await CapabilityProfile.load());
        final b = g.qrcode(url, size: size);
        expect(b.sublist(0, 3), [0x1D, 0x76, 0x30]);
        final rowBytes = b[4] | b[5] << 8, h = b[6] | b[7] << 8;
        expect(rowBytes * 8, paper.width);
        expect(b, hasLength(8 + rowBytes * h));
        bool dark(int x, int y) => b[8 + y * rowBytes + (x >> 3)] & (0x80 >> (x & 7)) != 0;
        final qr = QrImage(QrCode.fromData(data: url, errorCorrectLevel: QrErrorCorrectLevel.M));
        final n = qr.moduleCount, px = h ~/ (n + 8), left = (paper.width - h) ~/ 2;
        expect(px, greaterThanOrEqualTo(4), reason: 'клетка не мельче 0,5 мм');
        for (var y = -4; y < n + 4; y++) {
          for (var x = -4; x < n + 4; x++) {
            final want = x >= 0 && y >= 0 && x < n && y < n && qr.isDark(y, x);
            expect(dark(left + (x + 4) * px + px ~/ 2, (y + 4) * px + px ~/ 2), want, reason: 'клетка $x,$y');
          }
        }
      });
    }
  }

  test('предчек: QR только когда есть адрес; Эвотор получает его в картинке', () async {
    final was = printEncoding;
    addTearDown(() => printEncoding = was);
    printEncoding = 'image';
    PrecheckData data(String? pay) => PrecheckData(
        venueName: 'Кафе', tableName: 'Стол 4', at: DateTime(2027), lines: const [PrecheckLine('Паста', 1, 700)], subtotal: 700, total: 700, payUrl: pay);
    int height(List<int> b) => img.decodePng(escPosRasterToPng(b)!)!.height;
    final plain = await buildPrecheckBytes(data(null)), qr = await buildPrecheckBytes(data(url));
    expect(height(qr) - height(plain), greaterThan(250));
  }, skip: const bool.fromEnvironment('SAAS_MODE') ? null : 'предчек с QR — только SaaS');
}
