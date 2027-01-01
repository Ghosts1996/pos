import 'dart:convert';
import 'dart:io' show Socket;

import 'app_scope.dart';
import 'device_hub.dart';
import 'printers/lan_scan.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

/// ЕГАИС в заведении общепита — только если продаётся алкоголь.
///
/// Общепит не передаёт в ЕГАИС каждую продажу: он принимает накладные
/// (ТТН), переводит продукцию в торговый зал и отмечает вскрытие бутылок
/// крепкого. Документы подписываются ключом организации в УТМ — программе
/// ФСРАР на компьютере заведения, касса обращается к ней по сети.
///
/// Здесь: проверка связи, список входящих документов (`/opt/out`),
/// накладная поставщика с номером в ЕГАИС (из справки FORM2REGINFO) и ответ
/// на неё — акт приёмки `WayBillAct_v4` (принять, отказать или принять с
/// расхождениями по количеству). Подписывает и отправляет в ЕГАИС сам УТМ.
class EgaisUtmService {
  final String utmHost;
  final int utmPort;

  /// Идентификатор организации в ЕГАИС (ФСРАР ИД, 12 цифр) — из УТМ или
  /// личного кабинета ЕГАИС.
  final String fsrarId;

  EgaisUtmService({required this.utmHost, this.utmPort = 8080, this.fsrarId = ''});

  Uri get _outUri => Uri.parse('http://$utmHost:$utmPort/opt/out');

  /// Айфон до УТМ не достучится — за него спрашивает касса заведения.
  static http.Client _client() => DeviceHub.remote ? HubHttpClient('utm') : http.Client();
  static Duration _wait(int sec) => Duration(seconds: DeviceHub.remote ? sec + 60 : sec);

  static Future<http.Response> _get(Uri uri, int sec) {
    final c = _client();
    return c.get(uri).timeout(_wait(sec)).whenComplete(c.close);
  }

  /// Видит ли это устройство компьютер с УТМ.
  Future<bool> reachable() async {
    try {
      (await Socket.connect(utmHost, utmPort, timeout: const Duration(seconds: 3))).destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<EgaisConnectionStatus> checkConnection() async {
    try {
      final resp = await _get(_outUri, 5);
      if (resp.statusCode != 200 || !resp.body.contains('<A')) {
        return EgaisConnectionStatus(ok: false, message: 'Адрес отвечает, но это не УТМ (код ${resp.statusCode})');
      }
      final docs = parseIncoming(resp.body);
      final waybills = docs.where((d) => d.isWaybill).length;
      final key = await keyInfo();
      final id = key?.fsrarId ?? '';
      final wrong = fsrarId.isNotEmpty && id.isNotEmpty && id != fsrarId;
      return EgaisConnectionStatus(
        ok: !wrong,
        message: 'УТМ на связи. Входящих документов: ${docs.length}'
            '${waybills > 0 ? ', из них накладных поставщиков: $waybills' : ''}.'
            '${fsrarId.isEmpty && id.isEmpty ? ' Укажите ФСРАР ИД организации.' : ''}'
            '${wrong ? ' В компьютер вставлен ключ другой организации: ФСРАР ИД $id, а в настройках $fsrarId.' : ''}'
            '${key?.note() ?? ''}',
        fsrarId: id,
      );
    } catch (e) {
      return EgaisConnectionStatus(
        ok: false,
        message: 'Нет связи с УТМ по адресу $utmHost:$utmPort — проверьте, что '
            'компьютер с УТМ включён, в той же сети, крипто-ключ вставлен, а порт '
            '$utmPort не закрыт файрволом. ($e)',
      );
    }
  }

  /// Что УТМ знает о вставленном ключе (Рутокен, JaCarta): чей он и до
  /// какого числа. Старые версии УТМ этого не сообщают — тогда null.
  Future<EgaisKeyInfo?> keyInfo() async {
    for (final path in const ['/api/info/list', '/diagnosis']) {
      try {
        final r = await _get(Uri.parse('http://$utmHost:$utmPort$path'), 4);
        if (r.statusCode != 200) continue;
        final k = EgaisKeyInfo.parse(utf8.decode(r.bodyBytes, allowMalformed: true));
        if (k != null) return k;
      } catch (_) {/* этой страницы у него нет */}
    }
    return null;
  }

  /// Найти УТМ: на самом компьютере с кассой, затем в сети заведения.
  /// Возвращает адреса, которые и правда ответили как УТМ.
  static Future<List<String>> find({Future<List<String>> Function(int port)? scan, int port = 8080}) async {
    Future<bool> isUtm(String h) async {
      try {
        final r = await http.get(Uri.parse('http://$h:$port/opt/out')).timeout(const Duration(seconds: 3));
        return r.statusCode == 200 && r.body.contains('<A');
      } catch (_) {
        return false;
      }
    }

    // Адрес компьютера в сети нужен и ему самому: по «localhost» другие кассы УТМ не найдут.
    final here = await isUtm('127.0.0.1');
    final hosts = {
      ...(await localNetworkInfo()).own.where(isPrivateLan),
      ...await (scan ?? (p) => scanLanPrinters(port: p, timeout: const Duration(milliseconds: 800)))(port),
    }.toList();
    final found = [for (final (i, ok) in (await Future.wait(hosts.map(isUtm))).indexed) if (ok) hosts[i]];
    return found.isEmpty && here ? const ['127.0.0.1'] : found;
  }

  /// Входящие документы из УТМ (новые сверху).
  Future<List<EgaisIncomingDoc>> incomingDocuments() async {
    final resp = await _get(_outUri, 10);
    if (resp.statusCode != 200) {
      throw EgaisException('УТМ ответил кодом ${resp.statusCode}');
    }
    return parseIncoming(resp.body).reversed.toList();
  }

  /// Документ из УТМ по его адресу из списка.
  /// Идём только к своему УТМ: чужой адрес из списка не открываем.
  Future<String> fetch(String url) async {
    final path = Uri.tryParse(url)?.path ?? '';
    if (!path.startsWith('/opt/out/')) throw EgaisException('УТМ прислал непонятный адрес документа');
    final resp = await _get(Uri(scheme: 'http', host: utmHost, port: utmPort, path: path), 15);
    if (resp.statusCode != 200) throw EgaisException('УТМ не отдал документ (код ${resp.statusCode})');
    return utf8.decode(resp.bodyBytes);
  }

  static bool _isReg(EgaisIncomingDoc d) => d.type.toLowerCase().startsWith('form2reginfo');
  static bool _isBill(EgaisIncomingDoc d) => d.isWaybill && !d.type.toLowerCase().startsWith('waybillact');

  /// Документы по одному; айфону, через кассу заведения, — по шесть сразу.
  Future<Map<String, String>> _fetchAll(List<String> urls) async {
    final out = <String, String>{}, step = DeviceHub.remote ? 6 : 1;
    for (var i = 0; i < urls.length; i += step) {
      final part = urls.skip(i).take(step).toList();
      final docs = await Future.wait(part.map(fetch));
      for (final (n, u) in part.indexed) {
        out[u] = docs[n];
      }
    }
    return out;
  }

  /// Накладные поставщиков с номером в ЕГАИС: накладная (WayBill) и её
  /// справка (FORM2REGINFO) сопоставляются по идентификатору документа,
  /// иначе — по номеру накладной.
  Future<List<EgaisWaybill>> waybills([List<EgaisIncomingDoc>? docs]) async {
    final list = docs ?? await incomingDocuments();
    final regs = <EgaisRegInfo>[];
    final got = await _fetchAll([for (final d in list) if (_isReg(d) || _isBill(d)) d.url]);
    for (final d in list.where(_isReg)) {
      final r = EgaisRegInfo.parse(got[d.url]!);
      if (r != null) regs.add(r);
    }
    final out = <EgaisWaybill>[];
    for (final d in list.where(_isBill)) {
      final w = EgaisWaybill.parse(got[d.url]!, url: d.url);
      if (w == null) continue;
      final reg = regs.where((r) => r.identity.isNotEmpty && r.identity == w.identity).firstOrNull ??
          regs.where((r) => r.number.isNotEmpty && r.number == w.number).firstOrNull;
      out.add(reg == null ? w : w.withReg(reg));
    }
    return out;
  }

  /// Ответ на накладную: принять целиком ([accept] true, без [real]),
  /// отказать ([accept] false) или принять с расхождениями — [real]:
  /// номер позиции в накладной → сколько пришло на самом деле. Возвращает
  /// номер запроса в УТМ (по нему придёт квитанция Ticket).
  ///
  /// [missing] — марки бутылок, которые НЕ пришли, по позициям: без них
  /// ЕГАИС акт расхождений по маркированной продукции не проводит
  /// («…количество принимаемой продукции и количество не принимаемых ШК»).
  Future<String> sendAct(EgaisWaybill wb,
      {required bool accept,
      Map<String, num> real = const {},
      Map<String, List<String>> missing = const {},
      String note = '',
      DateTime? date}) async {
    if (fsrarId.isEmpty) throw EgaisException('Укажите ФСРАР ИД организации в настройках ЕГАИС');
    if (wb.regId.isEmpty) throw EgaisException('Нет справки к накладной (номера в ЕГАИС) — дождитесь её в УТМ и обновите список');
    if (accept) {
      for (final p in wb.positions) {
        final got = real[p.identity] ?? p.quantity;
        if (got > p.quantity) {
          throw EgaisException('${p.name}: принять больше, чем в накладной, нельзя — лишнее верните поставщику');
        }
        if (p.markedFully && (missing[p.identity]?.length ?? 0) != p.quantity - got) {
          throw EgaisException('${p.name}: отметьте марки бутылок, которые не пришли');
        }
      }
    }
    final xml = buildActXml(
        fsrarId: fsrarId, wb: wb, accept: accept, real: real, missing: missing, note: note, date: date ?? DateTime.now());
    final req = http.MultipartRequest('POST', Uri.parse('http://$utmHost:$utmPort/opt/in/WayBillAct_v4'))
      ..files.add(http.MultipartFile.fromBytes('xml_file', utf8.encode(xml), filename: 'act.xml'));
    final resp = await http.Response.fromStream(await _client().send(req).timeout(_wait(30)));
    final body = utf8.decode(resp.bodyBytes);
    final err = RegExp(r'<error>([\s\S]*?)</error>').firstMatch(body)?.group(1)?.trim();
    if (resp.statusCode != 200 || err != null) {
      throw EgaisException('УТМ не принял акт: ${err ?? 'код ${resp.statusCode}'}');
    }
    return RegExp(r'<url>([^<]+)</url>').firstMatch(body)?.group(1)?.trim() ?? '';
  }

  /// Квитанции ЕГАИС на наши документы: номер запроса → ответ. УТМ принял
  /// файл — ещё не значит, что ЕГАИС его провёл.
  Future<Map<String, EgaisTicket>> tickets(Set<String> requests, [List<EgaisIncomingDoc>? docs]) async {
    final out = <String, EgaisTicket>{};
    if (requests.isEmpty) return out;
    for (final d in docs ?? await incomingDocuments()) {
      if (!d.type.toLowerCase().startsWith('ticket') || !requests.contains(d.replyId)) continue;
      final t = EgaisTicket.parse(await fetch(d.url));
      final was = out[d.replyId];
      // На документ приходят две квитанции: «загружен» и «проведён».
      out[d.replyId] = was == null || t.rejected || (t.done && !was.rejected) ? t : was;
    }
    return out;
  }

  /// Сколько секунд ждём, пока УТМ примет документ.
  @visibleForTesting
  static int postWait = 30;

  /// Отправить документ в УТМ (`/opt/in/<тип>`). Возвращает номер запроса.
  Future<String> _post(String docType, String xml) async {
    if (fsrarId.isEmpty) throw EgaisException('Укажите ФСРАР ИД организации в настройках ЕГАИС');
    final req = http.MultipartRequest('POST', Uri.parse('http://$utmHost:$utmPort/opt/in/$docType'))
      ..files.add(http.MultipartFile.fromBytes('xml_file', utf8.encode(xml), filename: '$docType.xml'));
    // Сначала смотрим, на месте ли УТМ: тогда «не отвечает» значит «точно не
    // отправили», а обрыв после отправки — «неизвестно, принял ли».
    if (!DeviceHub.remote && !await reachable()) {
      throw EgaisException('УТМ не отвечает ($utmHost:$utmPort) — проверьте, что компьютер с УТМ включён');
    }
    final http.Response resp;
    try {
      resp = await http.Response.fromStream(await _client().send(req).timeout(_wait(postWait)));
    } on DeviceHubException catch (e) {
      throw EgaisException(e.message, unsure: e.unsure);
    } catch (_) {
      throw EgaisException('УТМ получил документ, но не ответил — возможно, он его принял', unsure: true);
    }
    final body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    final err = RegExp(r'<error>([\s\S]*?)</error>').firstMatch(body)?.group(1)?.trim();
    if (resp.statusCode != 200 || err != null) {
      throw EgaisException('УТМ не принял документ: ${err ?? 'код ${resp.statusCode}'}');
    }
    return RegExp(r'<url>([^<]+)</url>').firstMatch(body)?.group(1)?.trim() ?? '';
  }

  /// Перевод продукции из накладной в торговый зал (регистр 2): общепит
  /// списывает вскрытые бутылки только из торгового зала.
  Future<String> transferToShop(List<EgaisShopLine> lines, {DateTime? date, String number = ''}) {
    if (lines.isEmpty) throw EgaisException('Нечего переводить: нет позиций со справкой Б');
    final d = date ?? DateTime.now();
    return _post('TransferToShop',
        buildTransferToShopXml(fsrarId: fsrarId, lines: lines, date: d, number: number.isEmpty ? _docNo('T', d) : number));
  }

  /// Акт списания из торгового зала — вскрытая бутылка («Реализация»),
  /// с её акцизной маркой.
  Future<String> writeOffOpened(EgaisProduct product, List<String> marks,
      {DateTime? date, String type = 'Реализация', String note = '', num price = 0}) {
    if (product.alcCode.isEmpty) throw EgaisException('У бутылки нет алкокода — примите накладную заново');
    final d = date ?? DateTime.now();
    return _post('ActWriteOffShop_v2',
        buildWriteOffShopXml(fsrarId: fsrarId, product: product, marks: marks, date: d, actNumber: _docNo('W', d), type: type, note: note, price: price));
  }

  // ---------- Остатки, марки и справки ----------

  /// Запрос в ЕГАИС: остатки, марки по справке Б, сама справка. Ответ придёт
  /// во входящие УТМ отдельным документом.
  static String buildQueryXml({required String fsrarId, required String element, String inner = ''}) =>
      '<?xml version="1.0" encoding="UTF-8"?>'
      '<ns:Documents Version="1.0" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"'
      ' xmlns:ns="http://fsrar.ru/WEGAIS/WB_DOC_SINGLE_01"'
      ' xmlns:qp="http://fsrar.ru/WEGAIS/QueryParameters"'
      ' xmlns:qf="http://fsrar.ru/WEGAIS/QueryFormF1F2">'
      '<ns:Owner><ns:FSRAR_ID>${_esc(fsrarId)}</ns:FSRAR_ID></ns:Owner>'
      '<ns:Document><ns:$element>$inner</ns:$element></ns:Document></ns:Documents>';

  /// Остатки на складе (регистр 1, со справками А и Б) или в торговом зале
  /// (регистр 2).
  Future<String> askRests({required bool shop}) {
    final t = shop ? 'QueryRestsShop_v2' : 'QueryRests_v2';
    return _post(t, buildQueryXml(fsrarId: fsrarId, element: t));
  }

  /// Акцизные марки бутылок, которые числятся по справке Б.
  Future<String> askMarks(String f2RegId) => _post(
      'QueryRestBCode',
      buildQueryXml(
          fsrarId: fsrarId,
          element: 'QueryRestBCode',
          inner: '<qp:Parameters><qp:Parameter><qp:Name>ФОРМА2</qp:Name><qp:Value>${_esc(f2RegId)}</qp:Value></qp:Parameter></qp:Parameters>'));

  /// Содержание справки: А (кто и когда произвёл) или Б (от кого получили).
  Future<String> askForm(String regId) {
    final t = regId.toUpperCase().startsWith('FA') ? 'QueryFormF1' : 'QueryFormF2';
    return _post(t, buildQueryXml(fsrarId: fsrarId, element: t, inner: '<qf:FormRegId>${_esc(regId)}</qf:FormRegId>'));
  }

  static String _docNo(String p, DateTime d) => '$p${d.millisecondsSinceEpoch % 1000000000}';

  static String _date(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  static String _num(num v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();

  /// XML перевода в торговый зал (TransferToShop) — вынесен для теста.
  static String buildTransferToShopXml(
      {required String fsrarId, required List<EgaisShopLine> lines, required DateTime date, required String number}) {
    final content = StringBuffer();
    var i = 0;
    for (final l in lines) {
      i++;
      content.write('<tts:Position><tts:Identity>$i</tts:Identity>'
          '<tts:ProductCode>${_esc(l.alcCode)}</tts:ProductCode>'
          '<tts:Quantity>${_num(l.quantity)}</tts:Quantity>'
          '<tts:InformF2><pref:F2RegId>${_esc(l.f2RegId)}</pref:F2RegId></tts:InformF2></tts:Position>');
    }
    return '<?xml version="1.0" encoding="UTF-8"?>'
        '<ns:Documents Version="1.0" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"'
        ' xmlns:ns="http://fsrar.ru/WEGAIS/WB_DOC_SINGLE_01"'
        ' xmlns:tts="http://fsrar.ru/WEGAIS/TransferToShop"'
        ' xmlns:pref="http://fsrar.ru/WEGAIS/ProductRef_v2"'
        ' xmlns:c="http://fsrar.ru/WEGAIS/Common">'
        '<ns:Owner><ns:FSRAR_ID>${_esc(fsrarId)}</ns:FSRAR_ID></ns:Owner>'
        '<ns:Document><ns:TransferToShop><tts:Identity>${_esc(number)}</tts:Identity>'
        '<tts:Header><tts:TransferNumber>${_esc(number)}</tts:TransferNumber>'
        '<tts:TransferDate>${_date(date)}</tts:TransferDate></tts:Header>'
        '<tts:Content>$content</tts:Content></ns:TransferToShop></ns:Document></ns:Documents>';
  }

  /// XML акта списания из торгового зала (ActWriteOffShop_v2) — вынесен для теста.
  static String buildWriteOffShopXml({
    required String fsrarId,
    required EgaisProduct product,
    required List<String> marks,
    required DateTime date,
    required String actNumber,
    String type = 'Реализация',
    String note = '',
    num price = 0,
  }) {
    final qty = marks.isEmpty ? 1 : marks.length;
    final markXml = marks.isEmpty
        ? ''
        : '<awr:MarkCodeInfo>${marks.map((m) => '<MarkCode>${_esc(m)}</MarkCode>').join()}</awr:MarkCodeInfo>';
    // MarkCode — без пространства имён, как в схеме ЕГАИС; сумма обязательна, если причина — «Реализация».
    final sum = type == 'Реализация' ? '<awr:SumSale>${(price * qty).toStringAsFixed(2)}</awr:SumSale>' : '';
    return '<?xml version="1.0" encoding="UTF-8"?>'
        '<ns:Documents Version="1.0" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"'
        ' xmlns:ns="http://fsrar.ru/WEGAIS/WB_DOC_SINGLE_01"'
        ' xmlns:awr="http://fsrar.ru/WEGAIS/ActWriteOffShop_v2"'
        ' xmlns:pref="http://fsrar.ru/WEGAIS/ProductRef_v2"'
        ' xmlns:oref="http://fsrar.ru/WEGAIS/ClientRef_v2"'
        ' xmlns:ce="http://fsrar.ru/WEGAIS/CommonEnum">'
        '<ns:Owner><ns:FSRAR_ID>${_esc(fsrarId)}</ns:FSRAR_ID></ns:Owner>'
        '<ns:Document><ns:ActWriteOffShop_v2><awr:Identity>${_esc(actNumber)}</awr:Identity>'
        '<awr:Header><awr:ActNumber>${_esc(actNumber)}</awr:ActNumber><awr:ActDate>${_date(date)}</awr:ActDate>'
        '<awr:TypeWriteOff>${_esc(type)}</awr:TypeWriteOff>'
        '<awr:Note>${_esc(note.isEmpty ? 'Вскрытие тары' : note)}</awr:Note></awr:Header>'
        '<awr:Content><awr:Position><awr:Identity>1</awr:Identity>${product.toXml()}'
        '<awr:Quantity>$qty</awr:Quantity>$sum$markXml</awr:Position></awr:Content>'
        '</ns:ActWriteOffShop_v2></ns:Document></ns:Documents>';
  }

  static String _esc(String v) => v.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

  /// XML акта приёмки WayBillAct_v4 (вынесен для теста).
  static String buildActXml({
    required String fsrarId,
    required EgaisWaybill wb,
    required bool accept,
    Map<String, num> real = const {},
    Map<String, List<String>> missing = const {},
    String note = '',
    required DateTime date,
  }) {
    final diffs = accept ? real.entries.where((e) => wb.positions.any((p) => p.identity == e.key && p.quantity != e.value)).toList() : const <MapEntry<String, num>>[];
    final mode = !accept ? 'Rejected' : diffs.isEmpty ? 'Accepted' : 'Differences';
    final d = '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
    final actNo = 'A${date.millisecondsSinceEpoch % 100000000}';
    final content = StringBuffer();
    for (final e in diffs) {
      final p = wb.positions.firstWhere((p) => p.identity == e.key);
      content.write('<wa:Position><wa:Identity>${_esc(p.identity)}</wa:Identity>'
          '<wa:InformF2RegId>${_esc(p.informF2RegId)}</wa:InformF2RegId>'
          '<wa:RealQuantity>${_num(e.value)}</wa:RealQuantity>'
          '${(missing[e.key] ?? const []).isEmpty ? '' : '<wa:MarkInfo>${missing[e.key]!.map((m) => '<ce:amc>${_esc(m)}</ce:amc>').join()}</wa:MarkInfo>'}'
          '</wa:Position>');
    }
    return '<?xml version="1.0" encoding="UTF-8"?>'
        '<ns:Documents Version="1.0" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"'
        ' xmlns:ns="http://fsrar.ru/WEGAIS/WB_DOC_SINGLE_01"'
        ' xmlns:wa="http://fsrar.ru/WEGAIS/ActTTNSingle_v4"'
        ' xmlns:ce="http://fsrar.ru/WEGAIS/CommonV3">'
        '<ns:Owner><ns:FSRAR_ID>${_esc(fsrarId)}</ns:FSRAR_ID></ns:Owner>'
        '<ns:Document><ns:WayBillAct_v4><wa:Header>'
        '<wa:IsAccept>$mode</wa:IsAccept>'
        '<wa:ACTNUMBER>$actNo</wa:ACTNUMBER>'
        '<wa:ActDate>$d</wa:ActDate>'
        '<wa:WBRegId>${_esc(wb.regId)}</wa:WBRegId>'
        '<wa:Note>${_esc(note.isEmpty ? (accept ? 'Принято' : 'Отказ от накладной') : note)}</wa:Note>'
        '</wa:Header><wa:Content>$content</wa:Content></ns:WayBillAct_v4></ns:Document></ns:Documents>';
  }

  /// УТМ 4.2 пишет у документа и другие пометки (время, номер файла), а
  /// replyId у остатков не пишет вовсе.
  static final _urlRe = RegExp(r'<url(\s[^>]*)?>([^<]+)</url>');
  static final _replyRe = RegExp(r'replyId="([^"]*)"');

  /// Разбор ответа `/opt/out` (вынесен для теста без УТМ).
  static List<EgaisIncomingDoc> parseIncoming(String xml) => _urlRe.allMatches(xml).map((m) {
        final url = m.group(2)!.trim();
        final parts = Uri.tryParse(url)?.pathSegments ?? const <String>[];
        final i = parts.indexOf('out');
        final type = (i >= 0 && i + 1 < parts.length) ? parts[i + 1] : '';
        return EgaisIncomingDoc(type: type, url: url, replyId: _replyRe.firstMatch(m.group(1) ?? '')?.group(1) ?? '');
      }).toList();
}

String _xmlEsc(String v) =>
    v.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

/// Значение тега без учёта префикса пространства имён (<wb:NUMBER>, <NUMBER>).
String _tag(String xml, String name) => _plain(
    RegExp('<(?:[\\w-]+:)?$name(?:\\s[^>]*)?>([^<]*)</(?:[\\w-]+:)?$name>').firstMatch(xml)?.group(1)?.trim() ?? '');

/// Знаки XML — обратно в обычные: «Виски &quot;Джек&quot;» → «Виски "Джек"».
String _plain(String v) => !v.contains('&')
    ? v
    : v.replaceAllMapped(RegExp(r'&(?:#(x[0-9a-fA-F]{1,5}|\d{1,6})|(lt|gt|quot|apos|amp));'), (m) {
        final n = m.group(1);
        if (n == null) return const {'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'", 'amp': '&'}[m.group(2)]!;
        final code = n.startsWith('x') ? int.parse(n.substring(1), radix: 16) : int.parse(n);
        return code > 31 && code <= 0xFFFF ? String.fromCharCode(code) : ' ';
      });

Iterable<String> _blocks(String xml, String name) =>
    RegExp('<(?:[\\w-]+:)?$name(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[\\w-]+:)?$name>').allMatches(xml).map((m) => m.group(1)!);

/// Строка перевода в торговый зал: алкокод, сколько, справка Б.
class EgaisShopLine {
  final String alcCode;
  final num quantity;
  final String f2RegId;
  const EgaisShopLine({required this.alcCode, required this.quantity, required this.f2RegId});
}

/// Продукция из накладной (ProductRef_v2): нужна в акте списания бутылки.
class EgaisProduct {
  final String fullName;
  final String shortName;
  final String alcCode;
  final String capacity;
  final String unitType;
  final String alcVolume;
  final String productVCode;

  /// Производитель: вид (UL, FL, FO, TS) и поля (ClientRegId, INN, KPP,
  /// FullName, ShortName, Country, RegionCode, description).
  final String producerKind;
  final Map<String, String> producer;

  const EgaisProduct({
    this.fullName = '',
    this.shortName = '',
    required this.alcCode,
    this.capacity = '',
    this.unitType = '',
    this.alcVolume = '',
    this.productVCode = '',
    this.producerKind = 'UL',
    this.producer = const {},
  });

  /// Крепкое/вино в бутылках (есть объём тары) — вскрытие списывается актом.
  bool get packed => unitType.isEmpty ? capacity.isNotEmpty : unitType.toLowerCase() == 'packed';

  static const _producerKinds = ['UL', 'FL', 'FO', 'TS'];
  static const _producerFields = ['ClientRegId', 'INN', 'KPP', 'FullName', 'ShortName'];
  static const _addressFields = ['Country', 'RegionCode', 'description'];

  static EgaisProduct? parse(String positionXml) {
    final p = _blocks(positionXml, 'Product').firstOrNull;
    if (p == null) return null;
    final prodBlock = _blocks(p, 'Producer').firstOrNull ?? '';
    var kind = 'UL';
    var inner = prodBlock;
    for (final k in _producerKinds) {
      final b = _blocks(prodBlock, k).firstOrNull;
      if (b != null) {
        kind = k;
        inner = b;
        break;
      }
    }
    final producer = <String, String>{};
    if (prodBlock.isNotEmpty) {
      for (final f in [..._producerFields, ..._addressFields]) {
        final v = _tag(inner, f);
        if (v.isNotEmpty) producer[f] = v;
      }
    }
    // Поля самой продукции — без тех, что внутри производителя.
    final own = p.replaceAll(RegExp(r'<(?:[\w-]+:)?Producer[\s\S]*?</(?:[\w-]+:)?Producer>'), '')
        .replaceAll(RegExp(r'<(?:[\w-]+:)?Importer[\s\S]*?</(?:[\w-]+:)?Importer>'), '');
    return EgaisProduct(
      fullName: _tag(own, 'FullName'),
      shortName: _tag(own, 'ShortName'),
      alcCode: _tag(own, 'AlcCode'),
      capacity: _tag(own, 'Capacity'),
      unitType: _tag(own, 'UnitType'),
      alcVolume: _tag(own, 'AlcVolume'),
      productVCode: _tag(own, 'ProductVCode'),
      producerKind: kind,
      producer: producer,
    );
  }

  /// Раньше касса записывала названия со знаками XML — читаем и такие.
  factory EgaisProduct.fromMap(Map<String, dynamic> m) => EgaisProduct(
        fullName: _plain('${m['fullName'] ?? ''}'),
        shortName: _plain('${m['shortName'] ?? ''}'),
        alcCode: '${m['alcCode'] ?? ''}',
        capacity: '${m['capacity'] ?? ''}',
        unitType: '${m['unitType'] ?? ''}',
        alcVolume: '${m['alcVolume'] ?? ''}',
        productVCode: '${m['productVCode'] ?? ''}',
        producerKind: '${m['producerKind'] ?? 'UL'}',
        producer: {
          for (final e in ((m['producer'] as Map?) ?? const {}).entries) '${e.key}': _plain('${e.value}'),
        },
      );

  Map<String, dynamic> toMap() => {
        'fullName': fullName,
        'shortName': shortName,
        'alcCode': alcCode,
        'capacity': capacity,
        'unitType': unitType,
        'alcVolume': alcVolume,
        'productVCode': productVCode,
        'producerKind': producerKind,
        'producer': producer,
      };

  String toXml() {
    String t(String name, String v) => v.isEmpty ? '' : '<pref:$name>${_xmlEsc(v)}</pref:$name>';
    final prod = StringBuffer();
    if (producer.isNotEmpty) {
      prod.write('<pref:Producer><oref:$producerKind>');
      for (final f in _producerFields) {
        final v = producer[f];
        if (v != null && v.isNotEmpty) prod.write('<oref:$f>${_xmlEsc(v)}</oref:$f>');
      }
      if (_addressFields.any((f) => (producer[f] ?? '').isNotEmpty)) {
        prod.write('<oref:address>');
        for (final f in _addressFields) {
          final v = producer[f];
          if (v != null && v.isNotEmpty) prod.write('<oref:$f>${_xmlEsc(v)}</oref:$f>');
        }
        prod.write('</oref:address>');
      }
      prod.write('</oref:$producerKind></pref:Producer>');
    }
    return '<awr:Product>${t('FullName', fullName)}${t('ShortName', shortName)}${t('AlcCode', alcCode)}'
        '${t('Capacity', capacity)}${t('UnitType', unitType)}${t('AlcVolume', alcVolume)}'
        '${t('ProductVCode', productVCode)}$prod</awr:Product>';
  }
}

/// Позиция накладной.
class EgaisPosition {
  final String identity;
  final String name;
  final num quantity;
  final String informF2RegId;

  /// Справка А: производство или ввоз этой партии.
  final String informF1RegId;

  /// Продукция (алкокод, объём, производитель) — для списания бутылки.
  final EgaisProduct? product;

  /// Акцизные марки бутылок позиции (если поставщик их передал).
  final List<String> marks;

  /// Цена за единицу накладной, ₽ (0 — не указана).
  final num price;

  const EgaisPosition({
    required this.identity,
    required this.name,
    required this.quantity,
    this.informF2RegId = '',
    this.informF1RegId = '',
    this.product,
    this.marks = const [],
    this.price = 0,
  });

  /// Марка есть на каждую бутылку.
  bool get markedFully => marks.isNotEmpty && marks.length == quantity;

  EgaisPosition withF2(String f2) => EgaisPosition(
      identity: identity, name: name, quantity: quantity, informF2RegId: f2, informF1RegId: informF1RegId, product: product, marks: marks, price: price);
}

/// Все акцизные марки в куске XML (`<ce:amc>…</ce:amc>`).
List<String> egaisMarksIn(String xml) => [
      for (final m in RegExp(r'<(?:[\w-]+:)?amc>\s*([^<\s]+)\s*</(?:[\w-]+:)?amc>').allMatches(xml)) m.group(1)!,
    ];

/// Справка к накладной (FORM2REGINFO): номер накладной в ЕГАИС и справки Б
/// по позициям.
class EgaisRegInfo {
  final String identity;
  final String number;
  final String regId;
  final Map<String, String> informF2ByPosition;
  const EgaisRegInfo({required this.identity, required this.number, required this.regId, required this.informF2ByPosition});

  static EgaisRegInfo? parse(String xml) {
    final regId = _tag(xml, 'WBRegId');
    if (regId.isEmpty) return null;
    final header = _blocks(xml, 'Header').firstOrNull ?? xml;
    return EgaisRegInfo(
      identity: _tag(header, 'Identity'),
      number: _tag(header, 'WBNUMBER'),
      regId: regId,
      informF2ByPosition: {
        for (final p in _blocks(xml, 'Position'))
          if (_tag(p, 'Identity').isNotEmpty) _tag(p, 'Identity'): _tag(p, 'InformF2RegId'),
      },
    );
  }
}

/// Накладная поставщика (WayBill_v4).
class EgaisWaybill {
  final String url;
  final String identity;
  final String number;
  final String date;
  final String shipper;
  final List<EgaisPosition> positions;

  /// Номер накладной в ЕГАИС (из справки) — нужен для акта приёмки.
  final String regId;

  const EgaisWaybill({
    required this.url,
    required this.identity,
    required this.number,
    required this.date,
    required this.shipper,
    required this.positions,
    this.regId = '',
  });

  static EgaisWaybill? parse(String xml, {String url = ''}) {
    final header = _blocks(xml, 'Header').firstOrNull;
    if (header == null) return null;
    final shipperBlock = _blocks(header, 'Shipper').firstOrNull ?? '';
    return EgaisWaybill(
      url: url,
      identity: _tag(xml, 'Identity'),
      number: _tag(header, 'NUMBER'),
      date: _tag(header, 'Date'),
      shipper: _tag(shipperBlock, 'ShortName').isNotEmpty ? _tag(shipperBlock, 'ShortName') : _tag(shipperBlock, 'FullName'),
      positions: [
        for (final p in _blocks(xml, 'Position'))
          EgaisPosition(
            identity: _tag(p, 'Identity'),
            name: _tag(p, 'FullName').isNotEmpty ? _tag(p, 'FullName') : _tag(p, 'ShortName'),
            quantity: num.tryParse(_tag(p, 'Quantity').replaceAll(',', '.')) ?? 0,
            informF1RegId: _tag(p, 'FARegId'),
            product: EgaisProduct.parse(p),
            marks: egaisMarksIn(p),
            price: num.tryParse(_tag(p, 'Price').replaceAll(',', '.')) ?? 0,
          ),
      ],
    );
  }

  EgaisWaybill withReg(EgaisRegInfo reg) => EgaisWaybill(
        url: url,
        identity: identity,
        number: number,
        date: date,
        shipper: shipper,
        regId: reg.regId,
        positions: [
          for (final p in positions) p.withF2(reg.informF2ByPosition[p.identity] ?? ''),
        ],
      );
}

class EgaisIncomingDoc {
  final String type;
  final String url;
  final String replyId;
  const EgaisIncomingDoc({required this.type, required this.url, this.replyId = ''});

  bool get isWaybill => type.startsWith('WayBill') || type.startsWith('WAYBILL');

  /// Понятное название типа документа.
  String get label {
    final t = type.toLowerCase();
    if (t.startsWith('waybillact')) return 'Акт к накладной';
    if (t.startsWith('waybill')) return 'Накладная поставщика — примите в УТМ/ЕГАИС';
    if (t.startsWith('form2reginfo') || t.startsWith('formbreginfo') || t.startsWith('form1reginfo')) {
      return 'Справка к накладной';
    }
    if (t.startsWith('ticket')) return 'Квитанция ЕГАИС о приёме документа';
    if (t.startsWith('replyrestbcode')) return 'Марки бутылок по справке Б';
    if (t.startsWith('replyform1')) return 'Справка А';
    if (t.startsWith('replyform2')) return 'Справка Б';
    if (t.startsWith('replyrestsshop')) return 'Остатки в торговом зале';
    if (t.startsWith('replyrests')) return 'Остатки на складе';
    if (t.startsWith('replypartner') || t.startsWith('replyclient')) return 'Справочник организаций';
    if (t.startsWith('actwriteoff')) return 'Акт списания';
    if (t.startsWith('transfertoshop') || t.startsWith('transferfromshop')) return 'Перемещение между регистрами';
    return type.isEmpty ? 'Документ' : type;
  }
}

/// Остаток в ЕГАИС: продукция и сколько её. На складе — по справкам, в
/// торговом зале справок нет, только алкокод.
class EgaisRest {
  final EgaisProduct product;
  final num quantity;
  final String f1RegId, f2RegId;
  const EgaisRest({required this.product, required this.quantity, this.f1RegId = '', this.f2RegId = ''});

  String get name => product.fullName.isNotEmpty ? product.fullName : product.shortName;

  Map<String, dynamic> toMap() => {
        'product': product.toMap(),
        'qty': quantity,
        if (f1RegId.isNotEmpty) 'f1': f1RegId,
        if (f2RegId.isNotEmpty) 'f2': f2RegId,
      };

  factory EgaisRest.fromMap(Map<String, dynamic> m) => EgaisRest(
        product: EgaisProduct.fromMap(Map<String, dynamic>.from(m['product'] as Map? ?? const {})),
        quantity: (m['qty'] as num?) ?? 0,
        f1RegId: '${m['f1'] ?? ''}',
        f2RegId: '${m['f2'] ?? ''}',
      );
}

/// Ответ на запрос остатков (ReplyRests_v2 или ReplyRestsShop_v2).
class EgaisRests {
  final String date;
  final List<EgaisRest> rows;
  const EgaisRests(this.date, this.rows);

  static EgaisRests parse(String xml) => EgaisRests(_tag(xml, 'RestsDate'), [
        for (final p in [..._blocks(xml, 'StockPosition'), ..._blocks(xml, 'ShopPosition')])
          if (EgaisProduct.parse(p) case final EgaisProduct product when product.alcCode.isNotEmpty)
            if (_number(_tag(p, 'Quantity')) case final num q when q > 0)
              EgaisRest(product: product, quantity: q, f1RegId: _tag(p, 'InformF1RegId'), f2RegId: _tag(p, 'InformF2RegId')),
      ]);
}

num _number(String v) => num.tryParse(v.replaceAll(',', '.')) ?? 0;

/// Ответ о марках по справке Б (ReplyRestBCode).
class EgaisMarks {
  final String f2RegId;
  final List<String> marks;
  const EgaisMarks(this.f2RegId, this.marks);
  static EgaisMarks parse(String xml) => EgaisMarks(_tag(xml, 'Inform2RegId'), egaisMarksIn(xml));
}

/// Справка А (ReplyForm1) или Б (ReplyForm2) — для показа.
class EgaisForm {
  final String regId;
  final Map<String, String> fields;
  const EgaisForm(this.regId, this.fields);

  static EgaisForm parse(String xml) {
    final f1 = _tag(xml, 'InformF1RegId');
    String day(String tag) {
      final d = DateTime.tryParse(_tag(xml, tag));
      return d == null ? '' : '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}.${d.year}';
    }

    String who(String block) {
      final b = _blocks(xml, block).firstOrNull ?? '';
      return _tag(b, 'ShortName').isNotEmpty ? _tag(b, 'ShortName') : _tag(b, 'FullName');
    }

    String doc(String number, String date) => [_tag(xml, number), if (day(date).isNotEmpty) 'от ${day(date)}'].where((x) => x.isNotEmpty).join(' ');
    return EgaisForm(f1.isNotEmpty ? f1 : _tag(xml, 'InformF2RegId'), {
      for (final e in (f1.isNotEmpty
              ? {
                  'Производитель или импортёр': who('OriginalClient'),
                  'Дата розлива': day('BottlingDate'),
                  'Документ о производстве': doc('OriginalDocNumber', 'OriginalDocDate'),
                  'Таможенная декларация': doc('GTDNUMBER', 'GTDDate'),
                  'Запись в ЕГАИС': doc('EGAISNumber', 'EGAISDate'),
                  'Партия': _tag(xml, 'Quantity'),
                }
              : {
                  'Поставщик': who('Shipper'),
                  'Накладная': doc('TTNNumber', 'TTNDate'),
                  'Отгружено': day('ShippingDate'),
                  'Получили': _tag(xml, 'Quantity'),
                })
          .entries)
        if (e.value.isNotEmpty) e.key: e.value,
    });
  }
}

/// Квитанция ЕГАИС (Ticket) на отправленный документ.
class EgaisTicket {
  /// ЕГАИС отказал — документ не проведён.
  final bool rejected;

  /// Документ проведён, а не только загружен.
  final bool done;
  final String comment;
  const EgaisTicket({required this.rejected, required this.done, this.comment = ''});

  static EgaisTicket parse(String xml) {
    final load = _tag(xml, 'Conclusion').toLowerCase();
    // Блок и поле в нём называются одинаково: OperationResult.
    final op = RegExp(r'<(?:[\w-]+:)?OperationResult>\s*(Accepted|Rejected)\s*<', caseSensitive: false).firstMatch(xml)?.group(1)?.toLowerCase() ?? '';
    return EgaisTicket(
      rejected: load == 'rejected' || op == 'rejected',
      done: op == 'accepted',
      comment: op == 'rejected' ? _tag(xml, 'OperationComment') : _tag(xml, 'Comments'),
    );
  }
}

class EgaisConnectionStatus {
  final bool ok;
  final String message;

  /// ФСРАР ИД вставленного ключа, если УТМ его назвал.
  final String fsrarId;
  const EgaisConnectionStatus({required this.ok, required this.message, this.fsrarId = ''});
}

/// Ключ организации, вставленный в компьютер с УТМ.
class EgaisKeyInfo {
  final String fsrarId;

  /// Раньше всего закончится (на носителе два сертификата: ГОСТ и RSA).
  final DateTime? expires;
  const EgaisKeyInfo({this.fsrarId = '', this.expires});

  /// Что сказать о сроке; пусто — всё в порядке.
  String note([DateTime? now]) {
    final e = expires;
    if (e == null) return '';
    final days = e.difference(now ?? DateTime.now()).inDays;
    final date = '${'${e.day}'.padLeft(2, '0')}.${'${e.month}'.padLeft(2, '0')}.${e.year}';
    if (e.isBefore(now ?? DateTime.now())) {
      return ' Срок ключа на Рутокене вышел $date — ЕГАИС не примет документы. Перевыпустите ключ: '
          'электронную подпись — в налоговой, ключ ЕГАИС — в личном кабинете на egais.ru.';
    }
    if (days <= 30) return ' Ключ на Рутокене действует до $date — перевыпустите заранее.';
    return ' Ключ действует до $date.';
  }

  static EgaisKeyInfo? parse(String body) {
    var id = '';
    final dates = <DateTime>[];
    void walk(Object? v, String key) {
      if (v is Map) {
        v.forEach((k, x) => walk(x, '$k'));
      } else if (v is List) {
        for (final x in v) {
          walk(x, key);
        }
      } else if (v != null) {
        final k = key.toLowerCase(), s = '$v'.trim();
        if (id.isEmpty && const {'ownerid', 'cn', 'fsrarid'}.contains(k) && RegExp(r'^\d{12}$').hasMatch(s)) id = s;
        final d = k == 'expiredate' ? RegExp(r'^(\d{4})-(\d\d)-(\d\d)').firstMatch(s) : null;
        if (d != null) dates.add(DateTime(int.parse(d[1]!), int.parse(d[2]!), int.parse(d[3]!)));
      }
    }

    try {
      walk(jsonDecode(body), '');
    } catch (_) {
      id = RegExp(r'<CN>\s*(\d{12})\s*</CN>', caseSensitive: false).firstMatch(body)?[1] ?? '';
    }
    if (id.isEmpty && dates.isEmpty) return null;
    dates.sort();
    return EgaisKeyInfo(fsrarId: id, expires: dates.firstOrNull);
  }
}

class EgaisException implements Exception {
  final String message;

  /// Документ ушёл в УТМ, а ответа нет: принят он или нет — неизвестно.
  final bool unsure;
  EgaisException(this.message, {this.unsure = false});
  @override
  String toString() => message;
}

/// Подключённый УТМ — null, пока в заведении не включён ЕГАИС (Настройки →
/// Интеграции → «В заведении продаётся алкоголь») или не указан адрес УТМ.
EgaisUtmService? activeEgaisService;

EgaisUtmService? buildEgaisService(Map<String, dynamic> data) {
  final host = (data['utmHost'] as String?)?.trim() ?? '';
  // Старые настройки без переключателя: адрес УТМ указан — значит включено.
  final enabled = data['egaisEnabled'] as bool? ?? host.isNotEmpty;
  if (!enabled || host.isEmpty) return null;
  return EgaisUtmService(utmHost: host, fsrarId: (data['egaisFsrarId'] as String?)?.trim() ?? '');
}

/// Подтягивает сохранённые настройки ЕГАИС (settings/integrations) — один
/// раз при старте, как и остальные интеграции.
Future<void> loadSavedEgaisSettings() async {
  try {
    final doc = await AppScope.col('settings').doc('integrations').get();
    activeEgaisService = buildEgaisService(doc.data() ?? const {});
  } catch (_) {
    // Нет сети/документа при первом запуске — ЕГАИС остаётся выключенным
    // до захода в Настройки → Интеграции.
  }
}
