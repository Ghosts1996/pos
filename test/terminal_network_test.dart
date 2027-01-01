// Терминал в сети (протокол INPAS SmartSale): кадры сверены с записью
// настоящего обмена, дальше — подставной терминал и программа банка.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/printer_service.dart' show Cp1251Codec;
import 'package:hookah_pos/services/terminal/inpas.dart';

List<int> hex(String s) => [for (final x in s.split(' ')) int.parse(x, radix: 16)];

List<int> frame(Map<int, String> f) {
  final body = <int>[];
  f.forEach((id, v) {
    final b = const Cp1251Codec().encode(v);
    body.addAll([id, b.length & 0xff, b.length >> 8, ...b]);
  });
  final head = [0x02, body.length & 0xff, body.length >> 8, ...body];
  final crc = inpasCrc(head);
  return [...head, crc >> 8, crc & 0xff];
}

/// Терминал: [answer] получает поля запроса и соединение.
class FakeTerminal {
  FakeTerminal(this.answer);
  Future<void> Function(Map<int, String> q, Socket s) answer;
  late final ServerSocket server;
  final asked = <Map<int, String>>[];
  final bytes = <int>[];

  Future<void> start() async {
    server = await ServerSocket.bind('127.0.0.1', 0);
    server.listen((s) {
      final buf = <int>[];
      s.listen((d) {
        bytes.addAll(d);
        buf.addAll(d);
        while (buf.isNotEmpty && buf.first != 0x02) {
          buf.removeAt(0);
        }
        if (buf.length < 3) return;
        final len = buf[1] | buf[2] << 8;
        if (buf.length < len + 5) return;
        final q = inpasFields(buf.sublist(3, 3 + len));
        expect(buf[3 + len] << 8 | buf[4 + len], inpasCrc(buf.sublist(0, 3 + len)));
        buf.removeRange(0, len + 5);
        asked.add(q);
        unawaited(answer(q, s).catchError((Object _) {}));
      }, onError: (Object _) {});
    });
  }

  InpasLink get link => InpasLink(host: '127.0.0.1', port: server.port, kind: InpasKind.terminal, tid: '00330677');
  NetworkTerminalService get service => NetworkTerminalService(address: '127.0.0.1:${server.port}', tid: '00330677', bank: 'Райффайзен');
}

void main() {
  setUp(() {
    InpasLink.ackWait = const Duration(milliseconds: 700);
    InpasLink.payWait = const Duration(seconds: 3);
  });

  final ok = {0: '125050', 14: '000000000042', 15: '00', 19: 'ОДОБРЕНО', 25: '1', 27: '00330677', 39: '1', 10: '************4242'};

  Future<FakeTerminal> terminal(Future<void> Function(Map<int, String> q, Socket s) a) async {
    final t = FakeTerminal(a);
    await t.start();
    addTearDown(() => t.server.close());
    return t;
  }

  test('кадры — как в записи настоящего обмена', () {
    expect(inpasFrame({25: '26', 49: '1', 90: 'Test'}), hex('02 10 00 19 02 00 32 36 31 01 00 31 5A 04 00 54 65 73 74')..addAll([
      inpasCrc(hex('02 10 00 19 02 00 32 36 31 01 00 31 5A 04 00 54 65 73 74')) >> 8,
      inpasCrc(hex('02 10 00 19 02 00 32 36 31 01 00 31 5A 04 00 54 65 73 74')) & 0xff,
    ]));
    for (final s in [
      '02 10 00 19 02 00 32 36 35 01 00 31 5A 04 00 54 65 73 74 0C 60',
      '02 0E 00 19 02 00 36 33 41 02 00 31 36 43 01 00 30 1D 3C',
      '02 0E 00 19 02 00 36 33 40 01 00 31 41 02 00 31 37 8E A6',
    ]) {
      final b = hex(s);
      expect(inpasCrc(b.sublist(0, b.length - 2)), b[b.length - 2] << 8 | b.last, reason: s);
      expect(inpasFrame(inpasFields(b.sublist(3, b.length - 2))), b, reason: s);
    }
    // 26 с полем 53 = 1 — «проверка связи только с терминалом»: 0x35 = 53.
    expect(inpasFields(hex('19 02 00 32 36 35 01 00 31')), {25: '26', 53: '1'});
  });

  test('оплата прошла: сумма, валюта, номер терминала; промежуточный кадр не ответ', () async {
    final t = await terminal((q, s) async {
      s.add([0x06]);
      s.add(frame({19: 'ВВЕДИТЕ ПИН', 25: '1'}));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // По кускам: сеть режет кадр как хочет.
      final f = frame(ok);
      s.add(f.sublist(0, 7));
      await s.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      s.add(f.sublist(7));
    });
    final r = await t.service.pay(1250.5);
    expect([r.success, r.operationId, r.maskedCardNumber, r.bank], [true, '000000000042', '•• 4242', 'Райффайзен']);
    final q = t.asked.single;
    expect([q[0], q[4], q[25], q[27]], ['125050', '643', '1', '00330677']);
    expect(NetworkTerminalService.link.value.ok, isTrue);
  });

  test('отказ банка и отмена гостем — отказ, деньги не взяты', () async {
    for (final a in [
      {0: '10000', 15: '51', 19: 'НЕДОСТАТОЧНО СРЕДСТВ', 25: '1', 27: '00330677', 39: '16'},
      {0: '10000', 19: 'ОПЕРАЦИЯ ПРЕРВАНА', 25: '1', 27: '00330677', 39: '53'},
    ]) {
      final t = await terminal((q, s) async => s..add([0x06])..add(frame(a)));
      final r = await t.service.pay(100);
      expect(r.success, isFalse);
      expect(r.errorMessage, a[19]);
      expect(t.asked, hasLength(1));
    }
  });

  test('связь оборвалась, молчание, чужая сумма, противоречие — не отказ и не повтор, а «посмотрите на терминал»', () async {
    for (final (name, a) in <(String, Future<void> Function(Map<int, String>, Socket))>[
      ('оборвалось', (q, s) async {
        s.add([0x06]);
        await s.flush();
        s.destroy();
      }),
      ('молчит', (q, s) async => s.add([0x06])),
      ('даже не подтвердил', (q, s) async {}),
      ('другая сумма', (q, s) async => s..add([0x06])..add(frame({...ok, 0: '999'}))),
      ('другой терминал', (q, s) async => s..add([0x06])..add(frame({...ok, 27: '00000001'}))),
      ('одобрено, но код отказа', (q, s) async => s..add([0x06])..add(frame({...ok, 15: '51'}))),
      ('не на тот запрос', (q, s) async => s..add([0x06])..add(frame({...ok, 25: '4'}))),
    ]) {
      final t = await terminal(a);
      await expectLater(t.link.sale(125050).then((r) => r.outcome == InpasOutcome.unsure ? throw const InpasUnsure('') : r),
          throwsA(isA<InpasUnsure>()), reason: name);
      final r = await t.service.pay(1250.5);
      expect(r.success, isFalse, reason: name);
      expect(r.errorMessage, contains('Посмотрите на терминале, прошла ли оплата'), reason: name);
      expect(t.asked, hasLength(2), reason: '$name: сумму сами второй раз не шлём');
    }
  });

  test('терминал выключен — деньги точно не тронуты', () async {
    final s = await ServerSocket.bind('127.0.0.1', 0);
    final port = s.port;
    await s.close();
    final t = NetworkTerminalService(address: '127.0.0.1:$port');
    final r = await t.pay(10);
    expect(r.success, isFalse);
    expect(r.errorMessage, allOf(contains('не отвечает'), isNot(contains('Посмотрите'))));
    expect(await t.reach(), isFalse);
    expect(NetworkTerminalService.link.value.ok, isFalse);
  });

  test('испорченный ответ переспрашиваем, не принятый кадр шлём ещё раз', () async {
    var tries = 0;
    final t = await terminal((q, s) async {
      if (++tries == 1) return s.add([0x15]);
      s.add([0x06]);
      final bad = frame(ok);
      bad[bad.length - 1] ^= 0xff;
      s.add(bad);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      s.add(frame(ok));
    });
    expect((await t.link.sale(125050)).outcome, InpasOutcome.approved);
    expect(t.bytes.where((b) => b == 0x15), isNotEmpty, reason: 'просим повторить ответ');
  });

  test('отменить с кассы: терминал прерывает и отвечает', () async {
    late Socket sock;
    final t = await terminal((q, s) async => (sock = s).add([0x06]));
    final l = t.link;
    final f = l.sale(5000);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await l.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(t.bytes.last, 0x04);
    sock.add(frame({0: '5000', 19: 'ОПЕРАЦИЯ ПРЕРВАНА', 25: '1', 27: '00330677', 39: '53'}));
    expect((await f).outcome, InpasOutcome.declined);
  });

  test('терминал без интернета просит кассу соединить — говорим, что сделать', () async {
    final t = await terminal((q, s) async => s..add([0x06])..add(frame({25: '63', 64: '1', 65: '16', 70: '10.0.0.1;1978;'})));
    await expectLater(t.link.bank(), throwsA(isA<InpasUnsure>().having((e) => e.message, 'что делать', contains('Wi-Fi'))));
  });

  group('программа банка DualConnector', () {
    Future<(HttpServer, List<String>)> dc(List<String> answers) async {
      final s = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => s.close(force: true));
      final asked = <String>[];
      s.listen((r) async {
        final b = await r.fold<List<int>>([], (a, x) => a..addAll(x));
        asked.add('${r.uri.path} ${latin1.decode(b)}');
        r.response.headers.contentType = ContentType('text', 'xml', charset: 'windows-1251');
        r.response.add(const Cp1251Codec().encode('<?xml version="1.0" encoding="windows-1251" standalone="no"?><response>${answers.length > 1 ? answers.removeAt(0) : answers.first}</response>'));
        await r.response.close();
      });
      return (s, asked);
    }

    const yes = '<field id="0">10000</field><field id="14">77</field><field id="15">000</field><field id="19">ОДОБРЕНО</field><field id="25">1</field><field id="27">00199991</field><field id="39">1</field>';
    NetworkTerminalService of(HttpServer s) => NetworkTerminalService(address: '127.0.0.1:${s.port}', kind: 'connector', tid: '00199991');

    test('оплата, занятый терминал — подождать, русский текст ответа', () async {
      final (s, asked) = await dc(['<errorcode>16</errorcode><errordescription>busy</errordescription>', yes]);
      final r = await of(s).pay(100);
      expect([r.success, r.operationId], [true, '77']);
      expect(asked, hasLength(2));
      expect(asked.last, allOf(contains('<field id="0">10000</field>'), contains('<field id="27">00199991</field>'), contains('<sessionID>')));
    });

    test('терминал не открылся — не тронуты; любая другая ошибка — посмотреть на терминал', () async {
      final (a, _) = await dc(["<errorcode>13</errorcode><errordescription>Can't open device /192.168.1.100:9000null</errordescription>"]);
      expect((await of(a).pay(100)).errorMessage, allOf(contains('не видит терминал'), isNot(contains('Посмотрите'))));
      for (final code in ['0', '1', '4', '13', '15']) {
        final (b, asked) = await dc(['<errorcode>$code</errorcode><errordescription>x</errordescription>']);
        expect((await of(b).pay(100)).errorMessage, contains('Посмотрите на терминале'), reason: code);
        expect(asked, hasLength(1), reason: 'сами не повторяем');
      }
    });

    test('поиск сам узнаёт, кто ответил, и номер терминала', () async {
      final (s, asked) = await dc(['<field id="25">26</field><field id="27">00199991</field><field id="39">1</field>']);
      final f = (await InpasLink.detect(InpasAddress('127.0.0.1', s.port)))!;
      expect([f.link.kind, f.link.tid], [InpasKind.connector, '00199991']);
      expect(asked.last, contains('<field id="53">1</field>'), reason: 'проверка связи деньги не трогает');
      final t = await terminal((q, x) async => x..add([0x06])..add(frame({25: '26', 27: '00330677'})));
      final g = (await InpasLink.detect(InpasAddress('127.0.0.1', t.server.port)))!;
      expect([g.link.kind, g.link.tid], [InpasKind.terminal, '00330677']);
    });
  });

  test('адрес — только из сети заведения', () {
    expect('${InpasAddress.parse(' 192.168.1.50:27015 ')}', '192.168.1.50:27015');
    expect('${InpasAddress.parse('http://10.0.0.7:9015/')}', '10.0.0.7:9015');
    expect('${InpasAddress.parse('192.168.1.50')}', '192.168.1.50');
    for (final bad in ['', '8.8.8.8:80', '192.168.1.500', '192.168.1.5:99999', 'terminal.local', '192.168.1.5:27015/x?y']) {
      expect(InpasAddress.parse(bad), isNull, reason: bad);
    }
  });

  test('настройки: терминал в сети, а кривой адрес — «не подключён»', () {
    final t = buildTerminalService({'terminalProvider': 'network', 'terminalNetAddress': '192.168.1.50:27015', 'terminalNetTid': '00330677', 'terminalBanks': ['vtb']});
    expect(t, isA<NetworkTerminalService>().having((x) => x.isAvailable, 'готов', isTrue).having((x) => x.bank, 'банк', 'ВТБ'));
    expect(buildTerminalService({'terminalProvider': 'network'}).isAvailable, isFalse);
  });
}
