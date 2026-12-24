// Разбор кодов с упаковок: штрихкоды, «Честный знак» с GS и без, пачки и
// блоки табака, короба, этикетки весов, акцизные марки, ветдокументы.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/utils/scan_code.dart';

const gs = '\u001D';

/// Цифры штрихкода с контрольной на конце.
String ean(String d) {
  for (var i = 0; i < 10; i++) {
    if (ScanCode.checkDigitOk('$d$i')) return '$d$i';
  }
  throw StateError(d);
}

void main() {
  final cola = ean('460700912345'), key = '0$cola';
  // Номера упаковок: 13 знаков (внутри бывает «93»), 6 и 7.
  const s13 = '5aabb9311bbcc', s6 = '5!aabb', s7 = '5!aabbQ';
  const tail = '93dGVz', tailGs = '${gs}93dGVz';

  test('штрихкоды: EAN-13, EAN-8, UPC, короб ITF-14, свой код', () {
    for (final (raw, want) in [(cola, key), (' $cola\r\n', key), (']E0$cola', key), ('46009333', '00000046009333')]) {
      final c = ScanCode.parse(raw);
      expect([c.kind, c.key, c.once], [ScanKind.barcode, want, false], reason: raw);
    }
    final box = ScanCode.parse(ean('1460700912345'));
    expect([box.kind, box.key.length, box.isBoxGtin], [ScanKind.barcode, 14, true]);
    expect(ScanCode.parse(cola).isBoxGtin, isFalse);
    final own = ScanCode.parse('100245');
    expect([own.kind, own.key], [ScanKind.barcode, '100245']);
    // Опечатка в контрольной цифре — это уже другой код, а не наша кола.
    final wrong = cola.substring(0, 12) + '${(int.parse(cola[12]) + 1) % 10}';
    expect(ScanCode.parse(wrong).key, '0$wrong');
  });

  test('вода и напитки: номер 13 знаков — с GS, без GS, с префиксом', () {
    final withGs = '01${key}21$s13$tailGs';
    for (final raw in [withGs, withGs.replaceAll(gs, ''), ']d2$withGs', '$gs$withGs', withGs.replaceAll(gs, '<GS>')]) {
      final c = ScanCode.parse(raw);
      expect([c.kind, c.key, c.serial, c.once], [ScanKind.mark, key, s13, true], reason: raw);
      expect(c.gs1, withGs, reason: 'в кассу — всегда с разделителем');
      expect(c.onceKey, '$key|$s13', reason: 'один код с камеры и «пистолета» — одна упаковка');
    }
    // Тот же код, как его печатают словами.
    expect(ScanCode.parse('(01)$key(21)$s13(93)dGVz').onceKey, '$key|$s13');
  });

  test('молочное: номер 6 знаков, вес и срок годности из кода', () {
    final a = ScanCode.parse('01${key}21$s6$tail');
    expect([a.serial, a.gs1], [s6, '01${key}21$s6$tailGs']);
    for (final sep in [gs, '']) {
      final cheese = ScanCode.parse('01${key}21$s6${sep}93dGVz${sep}3103001245');
      expect([cheese.serial, cheese.weightKg], [s6, 1.245], reason: 'разделитель «$sep»');
    }
    final kefir = ScanCode.parse('01${key}1727030521$s6$tailGs');
    expect([kefir.expires, kefir.serial], [DateTime(2027, 3, 5), s6]);
    expect(ScanCode.parse('01${key}1727020021$s6$tailGs').expires, DateTime(2027, 2, 28), reason: 'день 00 — конец месяца');
  });

  test('длинный криптохвост 91+92: обувь, консервы', () {
    final crypto = 'Qx7=' * 11;
    final c = ScanCode.parse('01${key}21${s13}91EE0592$crypto');
    expect(c.serial, s13);
    expect(c.gs1, '01${key}21$s13${gs}91EE05${gs}92$crypto');
  });

  test('табак: пачка без идентификаторов и блок', () {
    // Цена на пачке записана четырьмя знаками: ACVU — 145 ₽.
    final raw = '$key${s7}ACVUx3Zd';
    final pack = ScanCode.parse(raw);
    expect([pack.kind, pack.key, pack.serial, pack.mrc], [ScanKind.mark, key, s7, 145.0]);
    expect(pack.gs1, raw, reason: 'в пачке разделителей нет');
    // В накладных — без проверочного кода; это та же пачка.
    expect(ScanCode.parse('$key${s7}ACVU').onceKey, pack.onceKey);
    for (final sep in [gs, '']) {
      final block = ScanCode.parse('01${key}21$s7${sep}8005145000${sep}93x3Zd');
      expect([block.serial, block.mrc], [s7, 1450.0], reason: 'разделитель «$sep»');
      expect(block.gs1, '01${key}21$s7${gs}8005145000${gs}93x3Zd');
    }
  });

  test('короб с количеством, транспортная этикетка, кега с объёмом', () {
    final box = ScanCode.parse('02${key}3724');
    expect([box.kind, box.key, box.count, box.once], [ScanKind.box, key, 24, false]);
    final dated = ScanCode.parse('02${key}172703053712');
    expect([dated.count, dated.expires], [12, DateTime(2027, 3, 5)]);
    final sscc = ean('14607009123456789');
    expect(ScanCode.parse('00$sscc').kind, ScanKind.transport);
    expect(ScanCode.parse(sscc).kind, ScanKind.transport);
    final keg = ScanCode.parse('01${key}21$s7$tailGs${gs}3353030000');
    expect([keg.serial, keg.liters], [s7, 30.0]);
  });

  test('этикетка весов: код товара и граммы', () {
    final c = ScanCode.parse(ean('221234501245'));
    expect([c.kind, c.key, c.weightKg], [ScanKind.weighed, '2212345', 1.245]);
  });

  test('алкоголь: старая марка хранит алкокод, новая — нет', () {
    const code = '0100000003940000012';
    final body = BigInt.parse(code).toRadixString(36).toUpperCase().padLeft(16, '0');
    final old = '22N$body${'0A1B2C3' * 7}';
    expect(old.length, 68);
    final c = ScanCode.parse(old.toLowerCase());
    expect([c.kind, c.key, c.once, c.raw], [ScanKind.alcohol, code, true, old]);
    final fresh = ScanCode.parse('1A2B3C4D5E' * 15);
    expect([fresh.kind, fresh.key], [ScanKind.alcohol, '']);
    expect(ScanCode.parse(code).kind, ScanKind.alcohol, reason: 'алкокод, вписанный руками');
  });

  test('ветдокумент, кассовый чек, ссылка — не товар', () {
    const id = '11112222-0000-4111-8222-aaaabbbbcccc';
    for (final raw in [id, id.toUpperCase(), 'https://mercury.vetrf.ru/pub/operatorui?_action=find&uuid=$id']) {
      final c = ScanCode.parse(raw);
      expect([c.kind, c.uuid], [ScanKind.vet, id], reason: raw);
    }
    expect(ScanCode.parse('t=20261224T1030&s=590.00&fn=1&i=2&fp=3&n=1').kind, ScanKind.receipt);
    expect(ScanCode.parse('https://example.ru/menu').kind, ScanKind.other);
    expect(ScanCode.parse('').kind, ScanKind.other);
  });

  test('русская раскладка на компьютере не мешает', () {
    // «Пистолет» при русской раскладке печатает кириллицу с тех же клавиш.
    expect(ScanCode.parse('01${key}21фисфисaabbccd$tail').serial, 'abcabcaabbccd');
  });
}
