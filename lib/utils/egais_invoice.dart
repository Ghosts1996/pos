import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../models/inventory_models.dart';
import '../models/invoice_doc.dart';
import '../services/egais_service.dart';
import '../services/egais_stock.dart';
import 'pack_size.dart';
import 'parse.dart';

/// Накладная ЕГАИС → приход: бутылки штуками, разливное (кеги) — литрами: в
/// ЕГАИС оно в декалитрах. [real] — сколько приехало по акту расхождений.
InvoiceDoc invoiceFromWaybill(EgaisWaybill wb, {Map<String, dynamic> real = const {}}) {
  final day = DateTime.tryParse(wb.date);
  String two(int v) => v.toString().padLeft(2, '0');
  return InvoiceDoc(
    via: 'egais',
    fixedKey: 'egais|${wb.regId.isEmpty ? wb.identity : wb.regId}',
    supplier: wb.shipper,
    number: wb.number,
    date: day == null ? wb.date : '${two(day.day)}.${two(day.month)}.${day.year}',
    lines: [
      for (final p in wb.positions) _line(p, real[p.identity] is num ? real[p.identity] as num : p.quantity),
    ].whereType<InvoiceLine>().toList(),
  );
}

/// Чего нет на складе кассы, но числится в ЕГАИС, — приходом без цены и
/// поставщика. Один раз в день: второй такой приход касса не проведёт.
InvoiceDoc invoiceFromRests(List<EgaisMatch> missing, DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return InvoiceDoc(
    via: 'egais',
    fixedKey: 'egais|rests|${now.year}-${two(now.month)}-${two(now.day)}|${sha1.convert(utf8.encode(([for (final m in missing) m.rest.product.alcCode]..sort()).join(','))).toString().substring(0, 12)}',
    number: 'Остатки ЕГАИС',
    date: '${two(now.day)}.${two(now.month)}.${now.year}',
    lines: [
      for (final m in missing)
        _line(EgaisPosition(identity: m.rest.product.alcCode, name: m.rest.name, quantity: 0, product: m.rest.product), m.warehouse + m.shop),
    ].whereType<InvoiceLine>().toList(),
  );
}

InvoiceLine? _line(EgaisPosition p, num qty) {
  if (qty <= 0) return null;
  final product = p.product;
  final draught = product != null && !product.packed;
  final strong = (double.tryParse((product?.alcVolume ?? '').replaceAll(',', '.')) ?? 0) >= 15;
  final name = bottleName(p.name, draught ? '' : product?.capacity ?? '');
  return InvoiceLine(
    name: name,
    qty: (draught ? qty * 10 : qty).toDouble(),
    unitLabel: draught ? 'л' : 'шт',
    unit: draught ? InventoryUnit.l : InventoryUnit.pcs,
    price: (draught ? p.price / 10 : p.price).toDouble(),
    codes: [if ((product?.alcCode ?? '').isNotEmpty) product!.alcCode],
    fixed: true,
    // Крепкое наливают порциями — новый продукт сразу ведём в литрах.
    newUnit: !draught && strong && PackSize.fromName(name) != null ? InventoryUnit.l : null,
    category: 'Алкоголь',
  );
}

/// «Виски Jameson 0,7 л» — в ЕГАИС объём записан отдельно («0.7000»).
String bottleName(String name, String capacity) {
  final liters = double.tryParse(capacity.replaceAll(',', '.')) ?? 0;
  final clean = name.trim();
  if (liters <= 0 || PackSize.fromName(clean) != null) return clean;
  return '$clean ${qtyText(liters)} л';
}
