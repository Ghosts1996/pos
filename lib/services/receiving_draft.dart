import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/invoice_doc.dart';
import 'app_scope.dart';

/// Незаконченный приход в памяти устройства: позвали в зал, села батарея,
/// касса обновилась — насканированное и вписанные цены не пропали.
class ReceivingDraft {
  ReceivingDraft._();

  static String get _key => 'zal_receiving_${AppScope.tenantId}';

  static Future<(InvoiceDoc, DateTime)?> load() async {
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_key);
      if (raw == null) return null;
      final d = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      final doc = InvoiceDoc.fromJson(Map<String, dynamic>.from(d['doc'] as Map));
      if (doc.lines.isEmpty) return null;
      return (doc, DateTime.fromMillisecondsSinceEpoch((d['at'] as num).toInt()));
    } catch (_) {
      return null; // черновик не разобрать — приход просто начнётся заново
    }
  }

  static Future<void> save(InvoiceDoc doc) async {
    if (doc.lines.isEmpty) return clear();
    final p = await SharedPreferences.getInstance();
    await p.setString(_key, jsonEncode({'at': DateTime.now().millisecondsSinceEpoch, 'doc': doc.toJson()}));
  }

  static Future<void> clear() async => (await SharedPreferences.getInstance()).remove(_key);
}
