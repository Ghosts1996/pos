import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/screens/admin/hardware_screen.dart';
import 'package:hookah_pos/services/egais_service.dart';
import 'package:hookah_pos/services/hookah/photo_prep.dart';
import 'package:hookah_pos/services/notification_service.dart';
import 'package:hookah_pos/services/scanner_service.dart';
import 'package:hookah_pos/services/win/signature_token.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/win_alerts.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

/// Касса на моноблоке Windows умеет то же, что на планшете: вместо камеры —
/// сканер или клавиатура, фото любого размера, Рутокен и УТМ на нём самом.
void main() {
  Future<void> onWindows(WidgetTester t, Future<void> Function() body) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  group('код вместо камеры', () {
    testWidgets('с клавиатуры и сканером', (t) async {
      await onWindows(t, () async {
        String? got;
        await t.pumpWidget(MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () async => got = await showCameraScanner(c, title: 'Код на кеге'),
              child: const Text('скан'),
            ),
          ),
        ));
        await t.tap(find.text('скан'));
        await t.pumpAndSettle();
        await t.enterText(find.byKey(const Key('code-entry')), '4600680025887');
        await t.tap(find.text('Принять'));
        await t.pumpAndSettle();
        expect(got, '4600680025887');

        got = null;
        await t.tap(find.text('скан'));
        await t.pumpAndSettle();
        for (final k in [LogicalKeyboardKey.digit4, LogicalKeyboardKey.digit6, LogicalKeyboardKey.digit0, LogicalKeyboardKey.digit1]) {
          await t.sendKeyEvent(k);
        }
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();
        expect(got, '4601');
        expect(find.byKey(const Key('code-entry')), findsNothing, reason: 'окно закрылось один раз');
        expect(find.text('скан'), findsOneWidget);
      });
    }, skip: !kSaasMode);

    testWidgets('приход: много кодов подряд, ошибка видна', (t) async {
      await onWindows(t, () async {
        final codes = <String>[];
        await t.pumpWidget(MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () => showCameraScannerLoop(c, title: 'Приход', onCode: (_, code) async {
                codes.add(code);
                return codes.length == 2 ? const ScanNote('Уже посчитана', ok: false) : ScanNote('Кола, ${codes.length} шт');
              }),
              child: const Text('скан'),
            ),
          ),
        ));
        await t.tap(find.text('скан'));
        await t.pumpAndSettle();
        for (final c in ['111111', '222222', '333333']) {
          await t.enterText(find.byKey(const Key('code-entry')), c);
          await t.tap(find.text('Принять'));
          await t.pumpAndSettle();
        }
        expect(codes, ['111111', '222222', '333333']);
        expect(find.text('Кола, 3 шт'), findsOneWidget);
        await t.tap(find.text('Готово'));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('code-entry')), findsNothing);
      });
    }, skip: !kSaasMode);
  });

  test('фото с фотоаппарата ужимается до того, что примет сервер', () async {
    final big = img.Image(width: 4000, height: 3000);
    for (final p in big) {
      p.setRgb((p.x * 7 + p.y * 3) % 256, (p.x ^ p.y) % 256, (p.x * p.y) % 256);
    }
    final src = Uint8List.fromList(img.encodeJpg(big, quality: 98));
    expect(src.length, greaterThan(900 * 1024));
    final out = (await fitMenuPhoto(src))!;
    expect(out.length, lessThanOrEqualTo(900 * 1024));
    final im = img.decodeJpg(out)!;
    expect(im.width / im.height, closeTo(4 / 3, 0.02));
    // Прозрачный логотип ложится на белое, а не на чёрное.
    final clear = Uint8List.fromList(img.encodePng(img.Image(width: 60, height: 60, numChannels: 4)));
    final flat = img.decodeJpg((await fitMenuPhoto(clear))!)!;
    expect(flat.getPixel(30, 30).r, greaterThan(240));
    expect(await fitMenuPhoto(Uint8List.fromList(utf8.encode('не картинка'))), isNull);
  });

  group('Рутокен', () {
    final now = DateTime(2026, 12, 26);
    String out(List<String> r, List<List<String>> c) =>
        jsonEncode({'r': r, 'c': [for (final x in c) {'s': x[0], 'u': x[1]}]});

    test('вставлен, подпись действует — владелец и срок', () {
      final (ok, text) = SignatureToken.parse(out(['Microsoft Usbccid Smartcard Reader', 'Aktiv Rutoken ECP 0'], [
        ['CN="ООО ""Ромашка""", O=x, C=RU', '2027-06-01'],
        ['CN=Старая подпись, C=RU', '2025-01-01'],
      ])).describe(now);
      expect(ok, isTrue);
      expect(text, contains('ООО "Ромашка"'));
      expect(text, contains('01.06.2027'));
    });
    test('один сертификат PowerShell отдаёт не списком', () {
      final t = SignatureToken.parse('{"r":"Aktiv Rutoken ECP 0","c":{"s":"CN=ИП Иванов","u":"2027-01-10"}}');
      expect(t.readers, hasLength(1));
      expect(t.describe(now).$2, contains('осталось 15 дн.'));
    });
    test('не вставлен, подпись кончилась, пустой ответ', () {
      expect(SignatureToken.parse(out([], [])).describe(now).$1, isFalse);
      expect(SignatureToken.parse('').describe(now).$1, isFalse);
      final (ok, text) = SignatureToken.parse(out(['Rutoken'], [['CN=ИП', '2026-11-01']])).describe(now);
      expect(ok, isFalse);
      expect(text, contains('закончилась 01.11.2026'));
    });

    testWidgets('на Windows есть в «Подключении оборудования», на Android нет', (t) async {
      SharedPreferences.setMockInitialValues({});
      SignatureToken.run = (_) async => out(['Aktiv Rutoken ECP 0'], [['CN=ИП Иванов', '2036-01-10']]);
      t.view.physicalSize = const Size(1366, 2400);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await onWindows(t, () async {
        await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: const HardwareScreen()));
        await t.pumpAndSettle();
        await t.tap(find.text('Рутокен'));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('hw-signature-check')));
        await t.pumpAndSettle();
        expect(find.textContaining('ИП Иванов'), findsOneWidget);
      });
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: const HardwareScreen()));
      await t.pumpAndSettle();
      expect(find.text('Рутокен'), findsNothing);
    }, skip: !kSaasMode);
  });

  group('УТМ', () {
    test('ключ: чей и до какого числа', () {
      final k = EgaisKeyInfo.parse('{"version":"4.2.0","db":{"ownerId":"030000123456"},'
          '"rsa":{"expireDate":"2027-01-15 09:32:32 +0300"},"gost":{"expireDate":"2027-03-01 00:00:00 +0300"}}')!;
      expect(k.fsrarId, '030000123456');
      expect(k.expires, DateTime(2027, 1, 15));
      expect(k.note(DateTime(2026, 12, 26)), contains('перевыпустите заранее'));
      expect(k.note(DateTime(2027, 2, 1)), contains('вышел 15.01.2027'));
      expect(EgaisKeyInfo.parse('<diagnosis><CN>030000123456</CN></diagnosis>')!.fsrarId, '030000123456');
      expect(EgaisKeyInfo.parse('<html>что-то другое</html>'), isNull);
    });

    test('находит УТМ и берёт ФСРАР ИД; чужой ключ — предупреждает', () async {
      // testWidgets подменяет HTTP заглушкой — здесь нужен настоящий запрос.
      HttpOverrides.global = null;
      final s = await HttpServer.bind('127.0.0.1', 0);
      s.listen((r) {
        r.response.headers.contentType = ContentType('text', 'plain', charset: 'utf-8');
        r.response.write(switch (r.uri.path) {
          '/opt/out' => '<A></A>',
          '/api/info/list' => '{"db":{"ownerId":"030000123456"},"gost":{"expireDate":"2036-01-01 00:00:00"}}',
          _ => '',
        });
        r.response.close();
      });
      final real = await EgaisUtmService(utmHost: '127.0.0.1', utmPort: s.port).checkConnection();
      expect(real.ok, isTrue);
      expect(real.fsrarId, '030000123456');
      final wrong = await EgaisUtmService(utmHost: '127.0.0.1', utmPort: s.port, fsrarId: '030000999999').checkConnection();
      expect(wrong.ok, isFalse);
      expect(wrong.message, contains('другой организации'));
      expect(await EgaisUtmService.find(scan: (_) async => const [], port: s.port), isNotEmpty);
      await s.close(force: true);
    });
  });

  testWidgets('уведомления: вызов и бронь — карточкой со звуком, снимаются и ждут своего часа', (t) async {
    final heard = <bool>[];
    final sound = WinAlerts.attention;
    WinAlerts.attention = ({required bool urgent}) => heard.add(urgent);
    addTearDown(() => WinAlerts.attention = sound);
    await onWindows(t, () async {
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.current,
        builder: (_, child) => WinAlertsHost(child: child!),
        home: const Scaffold(body: Text('зал')),
      ));
      final n = NotificationService.instance;
      await n.showUrgent(id: 1, title: 'Стол 3 зовёт официанта', body: 'Счёт, пожалуйста');
      await n.showUrgent(id: 1, title: 'Стол 3 зовёт официанта', body: 'Счёт, пожалуйста');
      await n.scheduleAt(id: 2, when: DateTime.now().add(const Duration(minutes: 40)), title: 'Скоро бронь', body: 'Стол 5');
      await n.scheduleAt(id: 3, when: DateTime.now().add(const Duration(minutes: 40)), title: 'Отменённая бронь', body: '');
      await n.cancel(3);
      await t.pump();
      expect(find.text('Стол 3 зовёт официанта'), findsOneWidget);
      expect(heard, [true], reason: 'одно событие — один звук');
      await t.tap(find.text('Стол 3 зовёт официанта'));
      await t.pump();
      expect(find.text('Стол 3 зовёт официанта'), findsNothing);
      await t.pump(const Duration(minutes: 40, seconds: 2));
      await t.pump();
      expect(find.text('Скоро бронь'), findsOneWidget);
      expect(find.text('Отменённая бронь'), findsNothing);
      await t.pump(const Duration(minutes: 1));
      expect(find.text('Скоро бронь'), findsNothing, reason: 'сама уходит с экрана');
    });
  });
}
