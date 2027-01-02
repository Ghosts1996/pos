// Принтер, который ведёт себя плохо: кончилась бумага, открыта крышка, связь
// рвётся посреди чека. Касса не теряет бегунок и не печатает его дважды.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/printer_service.dart';

/// Чековый принтер на 9100: датчики DLE EOT, память, бумага.
class _Printer {
  _Printer(this.ip);
  final String ip;
  late ServerSocket _s;
  final paper = <List<int>>[]; // что вышло на бумагу
  List<int>? sensors = const [0x12, 0x12]; // null — на датчики не отвечает
  bool stuck = false, dies = false;
  var asked = 0;
  Future<void> on() async {
    _s = await ServerSocket.bind(ip, 9100);
    _s.listen((c) {
      final job = <int>[];
      late StreamSubscription<List<int>> sub;
      sub = c.listen((d) {
        if (d.length == 6 && d[0] == 0x10 && d[1] == 0x04) {
          asked++;
          if (sensors != null) c.add(sensors!);
          if (stuck) sub.pause();
          return;
        }
        job.addAll(d);
        if (dies) c.destroy();
      }, onDone: () {
        if (job.isNotEmpty) paper.add(job);
        c.destroy();
      }, onError: (Object _) {});
      c.done.ignore();
    });
  }

  Future<void> off() => _s.close();
}

void main() {
  group('принтер в сети', () {
    late _Printer p;
    Future<NetworkReceiptPrinter> printer(String ip) async {
      p = _Printer(ip);
      await p.on();
      addTearDown(p.off);
      return NetworkReceiptPrinter(ip: ip, viaHub: false);
    }

    Future<String> refuse(Future<void> Function() job) async {
      try {
        await job();
      } on PrinterException catch (e) {
        return e.message;
      }
      return fail('касса решила, что напечатано');
    }

    test('бумага кончилась — чек не отправлен; вставили — вышел один раз', () async {
      final net = await printer('127.0.0.21');
      p.sensors = const [0x32, 0x72];
      expect(await refuse(() => net.printBytes([1, 2, 3])), contains('нет бумаги'));
      p.sensors = const [0x16, 0x12];
      expect(await refuse(() => net.printBytes([1, 2, 3])), contains('открыта крышка'));
      expect(p.paper, isEmpty, reason: 'принтер ничего не запомнил на потом');
      p.sensors = const [0x12, 0x1E]; // бумага заканчивается — печатать можно
      await net.printBytes([1, 2, 3]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(p.paper, [
        [1, 2, 3]
      ]);
    });

    test('принтер не отвечает на датчики — печатает, и больше его не спрашиваем', () async {
      final net = await printer('127.0.0.22');
      p.sensors = null;
      await net.printBytes([7]);
      final w = Stopwatch()..start();
      await net.printBytes([8]);
      expect(w.elapsedMilliseconds, lessThan(300));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(p.asked, 1);
      expect(p.paper, [
        [7],
        [8]
      ]);
    });

    test('принтер перестал читать посреди чека — касса не висит и говорит, что делать', () async {
      final net = await printer('127.0.0.23');
      p.stuck = true;
      final w = Stopwatch()..start();
      expect(await refuse(() => net.printBytes(List.filled(12000000, 1))), contains('не дочитал'));
      expect(w.elapsed.inSeconds, lessThan(16));
    });

    test('выключили и включили: пока нет — понятная причина, потом печатает', () async {
      final net = await printer('127.0.0.24');
      await p.off();
      expect(await refuse(() => net.printBytes([1])), contains('не отвечает'));
      await p.on();
      await net.printBytes([2]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(p.paper.single, [2]);
    });
  }, skip: !kSaasMode);
}
