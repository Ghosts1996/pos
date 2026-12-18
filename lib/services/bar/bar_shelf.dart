import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:image_picker/image_picker.dart';

import '../../data/app_db.dart';
import '../app_scope.dart';
import '../gateway_api.dart';
import '../hookah/photo_prep.dart';
import 'bar_ingredients.dart';

/// Бутылка или заготовка на барной полке: tenants/{t}/barShelf/{id}.
/// Пишет и читает только персонал (правило barShelf). По полке касса
/// подбирает коктейли и вино без ИИ.
class BarItem {
  final String id;
  final String name;
  final String brand;
  final String kind;
  final String style;
  final bool inStock;

  /// Своя заготовка бара (инфьюз, кордиал, фреш, сироп).
  final bool homemade;
  final String note;
  final int? volumeMl;

  const BarItem({
    required this.id,
    required this.name,
    this.brand = '',
    this.kind = '',
    this.style = '',
    this.inStock = true,
    this.homemade = false,
    this.note = '',
    this.volumeMl,
  });

  String get kindLabel => kind.isEmpty ? 'Вид не указан' : barLabel(kind);

  BarGroup get group => barIngredient(kind)?.group ?? BarGroup.other;

  factory BarItem.fromMap(String id, Map<String, dynamic> m) {
    final vol = m['volumeMl'];
    final kind = '${m['kind'] ?? ''}';
    return BarItem(
      id: id,
      name: '${m['name'] ?? ''}',
      brand: '${m['brand'] ?? ''}',
      kind: barIngredient(kind) != null ? kind : '',
      style: '${m['style'] ?? ''}',
      inStock: m['inStock'] != false,
      homemade: m['homemade'] == true,
      note: '${m['note'] ?? ''}',
      volumeMl: vol is num ? vol.round() : null,
    );
  }

  Map<String, dynamic> toMap() => {
        'name': name,
        'brand': brand,
        'kind': kind,
        'style': style,
        'inStock': inStock,
        'homemade': homemade,
        'note': note,
        if (volumeMl != null) 'volumeMl': volumeMl,
      };

  BarItem copyWith({String? name, String? brand, String? kind, String? style, bool? inStock, bool? homemade, String? note}) => BarItem(
        id: id,
        name: name ?? this.name,
        brand: brand ?? this.brand,
        kind: kind ?? this.kind,
        style: style ?? this.style,
        inStock: inStock ?? this.inStock,
        homemade: homemade ?? this.homemade,
        note: note ?? this.note,
        volumeMl: volumeMl,
      );
}

class BarShelf {
  BarShelf._();

  static CollectionReference<Map<String, dynamic>> _col() => AppScope.col('barShelf');

  /// Постоянный номер: вид + название (повторное фото не плодит копий).
  static String idOf(String kind, String name) {
    final raw = '${kind.trim()}_${name.trim()}'.toLowerCase().replaceAll('ё', 'е');
    final id = raw.replaceAll(RegExp(r'[^a-zа-я0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
    return id.length > 90 ? id.substring(0, 90) : (id.isEmpty ? 'item' : id);
  }

  static Stream<List<BarItem>> watch() => _col().snapshots().map((s) {
        final list = [for (final d in s.docs) BarItem.fromMap(d.id, d.data())]..removeWhere((i) => i.name.isEmpty);
        list.sort((a, b) {
          final g = a.group.index.compareTo(b.group.index);
          return g != 0 ? g : a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });
        return list;
      });

  static Future<void> save(BarItem item, {String? replacesId}) async {
    final batch = AppDb.instance.batch();
    batch.set(_col().doc(item.id), {...item.toMap(), 'updatedAt': FieldValue.serverTimestamp()});
    if (replacesId != null && replacesId != item.id) batch.delete(_col().doc(replacesId));
    await batch.commit();
  }

  static Future<void> setInStock(BarItem item, bool v) =>
      _col().doc(item.id).set({'inStock': v, 'updatedAt': FieldValue.serverTimestamp()}, SetOptions(merge: true));

  static Future<void> delete(BarItem item) => _col().doc(item.id).delete();

  /// Сохранить распознанные бутылки: повторы обновляются и снова «в наличии».
  static Future<int> saveAll(List<BarItem> items) async {
    if (items.isEmpty) return 0;
    final batch = AppDb.instance.batch();
    for (final i in items) {
      batch.set(_col().doc(i.id), {...i.toMap(), 'inStock': true, 'updatedAt': FieldValue.serverTimestamp()}, SetOptions(merge: true));
    }
    await batch.commit();
    return items.length;
  }

  /// Ответ сервера → бутылки. Вид от ИИ проверяется справочником; нет вида —
  /// определяется по названию. Без ИИ (via: ocr) — по строкам этикеток.
  static List<BarItem> itemsFromScan(Map<String, dynamic> res) {
    final out = <BarItem>[];
    final seen = <String>{};
    void add(String name, String brand, String kind, String style, int? vol) {
      final n = name.trim();
      if (n.length < 2) return;
      final k = barIngredient(kind) != null && kind != 'other' ? kind : kindOfName('$brand $n');
      final id = idOf(k, n);
      if (!seen.add(id)) return;
      out.add(BarItem(id: id, name: n, brand: brand.trim(), kind: k, style: style.trim(), volumeMl: vol));
    }

    for (final m in (res['items'] as List? ?? const [])) {
      if (m is! Map) continue;
      final vol = m['volumeMl'];
      add('${m['name'] ?? ''}', '${m['brand'] ?? ''}', '${m['kind'] ?? ''}', '${m['style'] ?? ''}', vol is num ? vol.round() : null);
    }
    if (out.isEmpty) {
      // Без ИИ: строка этикетки, в которой узнаётся напиток, — бутылка.
      for (final l in (res['lines'] as List? ?? const [])) {
        final line = '$l'.trim();
        final k = kindOfName(line);
        if (k.isEmpty || line.length > 60) continue;
        add(line, '', k, '', null);
      }
    }
    return out;
  }

  /// Фото полки → бутылки (ИИ заведения на сервере, без ИИ — распознавание
  /// надписей). 1–4 снимка, все вместе — в лимит сервера 0,9 МБ.
  static Future<List<BarItem>> scan(List<XFile> photos) async {
    if (photos.isEmpty) return const [];
    final list = photos.take(4).toList();
    final budget = 940000 ~/ list.length;
    final pages = <Map<String, dynamic>>[];
    for (final photo in list) {
      final bytes = await photo.readAsBytes();
      final prepared = await preparePhoto(bytes, maxSide: list.length > 1 ? 1400 : 2048, maxBase64: budget)
          .catchError((Object _) => null);
      final data = prepared?.base64 ?? base64Encode(bytes);
      final type = prepared?.mediaType ?? 'image/jpeg';
      if (data.length > budget + 20000) {
        throw GatewayException('Фото слишком подробное — снимите полку частями');
      }
      pages.add({'mediaType': type, 'data': data});
    }
    final res = await scanOnServer(pages);
    return itemsFromScan(res);
  }

  /// Задание на сервере: scanStart → scanResult раз в 3 с, до 4 минут.
  static Future<Map<String, dynamic>> scanOnServer(List<Map<String, dynamic>> pages) async {
    final start = await gatewayPost('barShelf', {'action': 'scanStart', 'pages': pages}, const Duration(seconds: 90));
    final job = start['job'];
    if (job is! String || job.isEmpty) throw GatewayException('Сервер не принял снимок — попробуйте ещё раз');
    final until = DateTime.now().add(const Duration(minutes: 4));
    var misses = 0;
    while (DateTime.now().isBefore(until)) {
      await Future<void>.delayed(scanPollEvery);
      Map<String, dynamic> r;
      try {
        r = await gatewayPost('barShelf', {'action': 'scanResult', 'job': job}, const Duration(seconds: 25));
      } on GatewayException catch (e) {
        if (!e.message.startsWith('Нет связи') || ++misses > 10) rethrow;
        continue;
      }
      misses = 0;
      switch (r['status']) {
        case 'done':
          return r;
        case 'failed':
          throw GatewayException((r['error'] ?? 'Полка не прочитана').toString());
      }
    }
    throw GatewayException('Полка читается дольше 4 минут — снимите её частями');
  }

  static Future<Map<String, dynamic>> Function(String path, Map<String, dynamic> body, Duration timeout) gatewayPost =
      GatewayApi.post;

  static Duration scanPollEvery = const Duration(seconds: 3);
}
