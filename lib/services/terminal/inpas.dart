import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../printers/lan_scan.dart' show isPrivateLan, scanLanPrinters;
import '../printer_service.dart' show Cp1251Codec;

/// Обмен с банковским терминалом по протоколу SmartSale (INPAS) — его знают
/// терминалы PAX, Verifone и Ingenico у многих банков. Два пути, оба по сети:
///
///   • сам терминал ([InpasKind.terminal]) — по Wi-Fi или сетевому кабелю;
///   • программа банка DualConnector на компьютере ([InpasKind.connector]),
///     к которому терминал подключён кабелем: HTTP, порт 9015.
///
/// Кадр: `02`, длина (2 байта, младший первый), поля, CRC-16 (0x8005, старший
/// первый) от начала кадра. Поле: номер, длина (2 байта), значение. Каждый
/// принятый кадр подтверждают байтом `06`.
enum InpasKind { terminal, connector }

/// Чем кончилась оплата. [unsure] — деньги могли уйти: второй раз не берём,
/// пока человек не посмотрит на терминал.
enum InpasOutcome { approved, declined, unsure }

/// До терминала не дошли: деньги точно не тронуты.
class InpasOffline implements Exception {
  const InpasOffline(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Сумма ушла на терминал, а ответа нет или он непонятен.
class InpasUnsure implements Exception {
  const InpasUnsure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Номера полей, которыми пользуемся.
class InpasField {
  static const amount = 0, currency = 4, pan = 10, rrn = 14, host = 15, text = 19, op = 25, trx = 26, tid = 27;
  static const status = 39, linkOnly = 53, mode = 64, mode2 = 65, result = 67, model = 89;
}

class InpasReply {
  const InpasReply(this.fields);
  final Map<int, String> fields;
  String operator [](int id) => (fields[id] ?? '').trim();

  /// Ответ терминала, а не промежуточный кадр («введите ПИН»).
  bool get isFinal => this[InpasField.status].isNotEmpty || this[InpasField.host].isNotEmpty;

  InpasOutcome get outcome {
    final st = this[InpasField.status], host = this[InpasField.host], res = this[InpasField.result];
    final hostOk = const {'00', '000', 'R00'}.contains(host.toUpperCase());
    if (st == '1' || st == '17') {
      return (host.isEmpty || hostOk) && (res.isEmpty || res == '0') ? InpasOutcome.approved : InpasOutcome.unsure;
    }
    if (const {'16', '34', '53'}.contains(st)) return hostOk ? InpasOutcome.unsure : InpasOutcome.declined;
    final t = this[InpasField.text].toLowerCase();
    if (st == '0' && !hostOk && RegExp('прерван|отменен|отменён|cancel').hasMatch(t) && !t.contains('одобр')) return InpasOutcome.declined;
    return InpasOutcome.unsure;
  }

  /// Последние цифры карты; номер целиком касса не хранит.
  String? get card {
    final d = this[InpasField.pan].replaceAll(RegExp('[^0-9]'), '');
    return d.length < 4 ? null : '•• ${d.substring(d.length - 4)}';
  }
}

int inpasCrc(List<int> data) {
  var crc = 0;
  for (final b in data) {
    crc ^= b << 8;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x8005) & 0xffff : (crc << 1) & 0xffff;
    }
  }
  return crc;
}

Uint8List inpasFrame(Map<int, String> fields) {
  final body = BytesBuilder();
  for (final id in fields.keys.toList()..sort()) {
    final v = const Cp1251Codec().encode(fields[id]!);
    body.add([id, v.length & 0xff, v.length >> 8]);
    body.add(v);
  }
  final b = body.toBytes();
  final head = [0x02, b.length & 0xff, b.length >> 8, ...b];
  final crc = inpasCrc(head);
  return Uint8List.fromList([...head, crc >> 8, crc & 0xff]);
}

/// Поля из тела кадра. Повтор с другим значением — ответу верить нельзя.
Map<int, String> inpasFields(List<int> body) {
  final out = <int, String>{};
  for (var i = 0; i < body.length;) {
    if (i + 3 > body.length) throw const InpasUnsure('ответ терминала оборван');
    final id = body[i], len = body[i + 1] | body[i + 2] << 8;
    i += 3;
    if (i + len > body.length) throw const InpasUnsure('ответ терминала оборван');
    final v = const Cp1251Codec().decode(body.sublist(i, i + len));
    if (out[id] != null && out[id] != v && id != 90) throw const InpasUnsure('терминал ответил противоречиво');
    out[id] = v;
    i += len;
  }
  return out;
}

/// Где терминал: `192.168.1.50:27015`.
class InpasAddress {
  const InpasAddress(this.host, this.port);
  final String host;
  final int? port;

  static InpasAddress? parse(String raw) {
    final m = RegExp(r'^(?:https?://)?([0-9]{1,3}(?:\.[0-9]{1,3}){3})(?::([0-9]{1,5}))?/?$').firstMatch(raw.trim());
    if (m == null) return null;
    final host = m[1]!, port = int.tryParse(m[2] ?? '');
    if (host.split('.').any((x) => int.parse(x) > 255) || (port != null && (port < 1 || port > 65535))) return null;
    return isPrivateLan(host) || host.startsWith('127.') ? InpasAddress(host, port) : null;
  }

  @override
  String toString() => port == null ? host : '$host:$port';
}

/// Один терминал (или компьютер с DualConnector) и операции с ним.
class InpasLink {
  InpasLink({required this.host, required this.port, required this.kind, this.tid = ''});
  final String host;
  final int port;
  final InpasKind kind;
  final String tid;

  /// Порты, на которых терминалы и DualConnector обычно ждут кассу.
  static const ports = [27015, 9015, 9000];

  static Duration connectWait = const Duration(seconds: 4);
  static Duration ackWait = const Duration(seconds: 10);

  static Duration cancelWait = const Duration(seconds: 15);

  /// Гость ищет карту, вводит ПИН — минуты.
  static Duration payWait = const Duration(minutes: 3);

  Socket? _socket;
  DateTime _until = DateTime(0);

  String get address => '$host:$port';

  /// Открыт ли порт: терминал включён и в сети.
  Future<bool> reach() async {
    try {
      (await Socket.connect(host, port, timeout: const Duration(seconds: 2))).destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Связь с самим терминалом, без банка: его номер и модель.
  Future<InpasReply> hello() => _run({InpasField.op: '26', InpasField.linkOnly: '1'}, const Duration(seconds: 20));

  /// Связь терминала с банком.
  Future<InpasReply> bank() => _run({InpasField.op: '26'}, const Duration(seconds: 75));

  Future<InpasReply> sale(int kop, {DateTime? now}) => _money('1', kop, now);

  /// Возврат на карту: терминал просит приложить ту, которой платили.
  Future<InpasReply> refund(int kop, {DateTime? now}) => _money('29', kop, now);

  /// Сверка итогов с банком (закрытие дня на терминале).
  Future<InpasReply> settle() => _run({InpasField.op: '59'}, payWait);

  Future<InpasReply> _money(String op, int kop, DateTime? now) async {
    final t = now ?? DateTime.now();
    final trx = [t.hour, t.minute, t.second].map((x) => '$x'.padLeft(2, '0')).join();
    final r = await _run({InpasField.amount: '$kop', InpasField.currency: '643', InpasField.op: op, InpasField.trx: trx}, payWait, money: true);
    final sum = r[InpasField.amount];
    if (sum.isNotEmpty && int.tryParse(sum) != kop) throw const InpasUnsure('терминал ответил про другую сумму');
    if (tid.isNotEmpty && r[InpasField.tid].isNotEmpty && r[InpasField.tid] != tid) throw const InpasUnsure('ответил другой терминал');
    return r;
  }

  /// Прервать оплату на терминале. Чем она кончилась, скажет его ответ.
  Future<void> cancel() async {
    // Отменили: терминал отвечает сразу, минуты больше не ждём.
    _until = DateTime.now().add(cancelWait);
    if (kind == InpasKind.terminal) {
      _socket?.add([0x04]);
      return;
    }
    final c = HttpClient()..connectionTimeout = connectWait;
    try {
      final q = await c.postUrl(Uri.http(address, '/command/closeOpenConnection', {'TerminalId': tid}));
      await (await q.close()).drain<void>().timeout(const Duration(seconds: 10));
    } catch (_) {
      // Не прервали — ждём ответа терминала.
    } finally {
      c.close(force: true);
    }
  }

  Future<InpasReply> _run(Map<int, String> fields, Duration wait, {bool money = false}) async {
    final f = {...fields, if (tid.isNotEmpty) InpasField.tid: tid};
    final r = kind == InpasKind.terminal ? await _tcp(f, wait) : await _http(f, wait);
    final op = r[InpasField.op];
    if (op != f[InpasField.op] && (money || op.isNotEmpty)) throw const InpasUnsure('терминал ответил не на тот запрос');
    return r;
  }

  // ------------------------------------------------------------ сам терминал

  Future<InpasReply> _tcp(Map<int, String> f, Duration wait) async {
    final Socket s;
    try {
      s = _socket = await Socket.connect(host, port, timeout: connectWait);
    } catch (_) {
      throw InpasOffline('терминал $address не отвечает. Проверьте, что он включён и в той же сети, что касса');
    }
    final bytes = _Bytes(s);
    try {
      final frame = inpasFrame(f);
      var stx = false;
      send:
      for (var i = 0;; i++) {
        s.add(frame);
        while (true) {
          switch (await bytes.next(ackWait)) {
            case 0x06:
              break send;
            case 0x05:
              s.add([0x06]);
              break send;
            case 0x02:
              stx = true;
              break send;
            case 0x15:
              if (i == 2) throw const InpasOffline('терминал не принял запрос. Проверьте, что на нём включена связь с кассой');
              continue send;
          }
        }
      }
      _until = DateTime.now().add(wait);
      for (var bad = 0;;) {
        while (!stx) {
          final left = _until.difference(DateTime.now()).inMilliseconds;
          if (left <= 0) throw const InpasUnsure('терминал не ответил вовремя');
          final int b;
          try {
            b = await bytes.next(Duration(milliseconds: min(left, 1000)));
          } on TimeoutException {
            continue;
          }
          if (b == 0x05) s.add([0x06]);
          stx = b == 0x02;
        }
        stx = false;
        final lo = await bytes.next(ackWait), len = lo | await bytes.next(ackWait) << 8;
        final body = [for (var i = 0; i < len; i++) await bytes.next(ackWait)];
        final crc = await bytes.next(ackWait) << 8 | await bytes.next(ackWait);
        if (crc != inpasCrc([0x02, len & 0xff, len >> 8, ...body])) {
          if (++bad > 3) throw const InpasUnsure('ответ терминала приходит с ошибками');
          s.add([0x15]);
          continue;
        }
        s.add([0x06]);
        final r = InpasReply(inpasFields(body));
        if (r[InpasField.op] == '63' && f[InpasField.op] != '63') {
          // Терминал без своего интернета просит кассу соединить его с банком.
          if (r[InpasField.mode] != '1' || r[InpasField.mode2] != '16') continue;
          s.add([0x04]);
          throw const InpasUnsure('у терминала нет своего интернета. Подключите его к Wi-Fi или сети и попросите банк включить на нём связь с банком напрямую');
        }
        if (r.isFinal || (f[InpasField.op] == '26' && r[InpasField.op] == '26')) return r;
      }
    } on SocketException {
      throw const InpasUnsure('связь с терминалом оборвалась');
    } on TimeoutException {
      throw const InpasUnsure('терминал не ответил вовремя');
    } on StateError {
      throw const InpasUnsure('терминал закрыл связь, не ответив');
    } finally {
      _socket = null;
      await s.flush().catchError((Object _) {});
      await bytes.close();
      s.destroy();
    }
  }

  // ------------------------------------------------------------ DualConnector

  Future<InpasReply> _http(Map<int, String> f, Duration wait) async {
    for (var i = 0;; i++) {
      final c = HttpClient()..connectionTimeout = connectWait;
      try {
        final HttpClientRequest q;
        try {
          q = await c.postUrl(Uri.parse('http://$address/'));
        } catch (_) {
          throw InpasOffline('компьютер $address с программой банка не отвечает. Проверьте, что он включён и DualConnector запущен');
        }
        q.headers
          ..set('Content-Type', 'text/xml; charset=windows-1251')
          ..set('Accept', 'text/xml');
        final body = latin1.encode('<?xml version="1.0" encoding="windows-1251"?><request>'
            '${[for (final e in f.entries) '<field id="${e.key}">${e.value}</field>'].join()}'
            '<timeout>${wait.inSeconds}</timeout><sessionID>${DateTime.now().millisecondsSinceEpoch}</sessionID></request>');
        q.contentLength = body.length;
        q.add(body);
        final resp = await q.close().timeout(wait + const Duration(seconds: 15));
        final data = await resp.fold<BytesBuilder>(BytesBuilder(), (b, x) => b..add(x)).timeout(const Duration(seconds: 20));
        final xml = const Cp1251Codec().decode(data.toBytes());
        final code = RegExp(r'<errorcode>\s*(\d+)').firstMatch(xml)?[1];
        final why = RegExp(r'<errordescription>([^<]*)').firstMatch(xml)?[1] ?? '';
        // Занят: прошлый обмен ещё закрывается секунду-две.
        if (code == '16' && i < 2) {
          await Future<void>.delayed(const Duration(seconds: 2));
          continue;
        }
        if (code == '16') throw const InpasOffline('терминал занят другой оплатой. Повторите через минуту');
        if (code == '13' && why.toLowerCase().contains("can't open device")) {
          throw const InpasOffline('программа банка не видит терминал. Проверьте кабель и что терминал включён');
        }
        if (code == '17') throw const InpasOffline('программа банка не приняла запрос. Повторите');
        if (code != null) throw InpasUnsure('программа банка сообщила об ошибке $code');
        final r = <int, String>{
          for (final m in RegExp(r'<field id="(\d+)"[^>]*>([^<]*)</field>').allMatches(xml)) int.parse(m[1]!): _unescape(m[2]!),
        };
        if (r.isEmpty) throw const InpasUnsure('ответила не программа банка');
        return InpasReply(r);
      } on InpasOffline {
        rethrow;
      } on InpasUnsure {
        rethrow;
      } catch (_) {
        throw const InpasUnsure('связь с программой банка оборвалась');
      } finally {
        c.close(force: true);
      }
    }
  }

  static String _unescape(String s) => s
      .replaceAllMapped(RegExp(r'&#(\d+);'), (m) => String.fromCharCode(int.parse(m[1]!)))
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&amp;', '&');

  // ------------------------------------------------------------ поиск

  /// Кто отвечает по адресу: терминал или программа банка. null — никто из них.
  static Future<({InpasLink link, InpasReply reply})?> detect(InpasAddress a) async {
    for (final port in a.port == null ? ports : [a.port!]) {
      if (!await InpasLink(host: a.host, port: port, kind: InpasKind.terminal).reach()) continue;
      for (final kind in port == 9015 ? [InpasKind.connector, InpasKind.terminal] : [InpasKind.terminal, InpasKind.connector]) {
        try {
          final r = await InpasLink(host: a.host, port: port, kind: kind).hello();
          return (link: InpasLink(host: a.host, port: port, kind: kind, tid: r[InpasField.tid]), reply: r);
        } catch (_) {
          // Не он — пробуем дальше.
        }
      }
    }
    return null;
  }

  /// Терминалы в сети заведения.
  static Future<List<({InpasLink link, InpasReply reply})>> scan({List<String>? hosts}) async {
    final out = <({InpasLink link, InpasReply reply})>[];
    for (final port in ports) {
      for (final host in await scanLanPrinters(port: port, hosts: hosts)) {
        final f = await detect(InpasAddress(host, port));
        if (f != null) out.add(f);
      }
    }
    return out;
  }
}

/// Байты из соединения по одному — с ожиданием.
class _Bytes {
  _Bytes(Socket s) {
    _sub = s.listen((d) {
      _buf.addAll(d);
      _wake();
    }, onError: (Object _) => _end(), onDone: _end, cancelOnError: true);
  }
  late final StreamSubscription<Uint8List> _sub;
  final _buf = <int>[];
  int _at = 0;
  bool _done = false;
  Completer<void>? _wait;

  void _wake() {
    final w = _wait;
    _wait = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  void _end() {
    _done = true;
    _wake();
  }

  Future<int> next(Duration wait) async {
    while (_at >= _buf.length) {
      if (_done) throw StateError('закрыто');
      await (_wait ??= Completer<void>()).future.timeout(wait);
    }
    return _buf[_at++];
  }

  Future<void> close() => _sub.cancel();
}
