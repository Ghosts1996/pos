// Касса · Админ → «Настройки» → «Камеры» (SaaS): живой просмотр сверху
// (пилюли камер, «Все 2×2», LIVE, «Нет связи» с «Повторить»), список и
// подключение снизу; первая камера — только с галочкой 152-ФЗ; поиск камер
// в облаке; адрес без логина и пароля; шаблон — как на сервере; крупный
// шрифт и узкий экран не ломают вёрстку.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hookah_pos/widgets/cam_relay_hold_card.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/screens/admin/cameras_screen.dart';
import 'package:hookah_pos/services/camera_onvif.dart';
import 'package:hookah_pos/services/printers/lan_scan.dart';
import 'package:hookah_pos/utils/camera_links.dart';
import 'package:hookah_pos/widgets/camera_live_view.dart';

final _anya = Employee(id: 'e1', name: 'Аня', pinCode: '1111', role: 'admin');

// Самый маленький настоящий JPEG (1×1, серый) — кадр «с камеры».
final _jpeg = Uint8List.fromList(base64Decode1x1());
List<int> base64Decode1x1() => const [
      0xFF, 0xD8, 0xFF, 0xDB, 0x00, 0x43, 0x00, 0x08, 0x06, 0x06, 0x07, 0x06, 0x05, 0x08, 0x07, 0x07, 0x07, 0x09, 0x09, 0x08, 0x0A, 0x0C,
      0x14, 0x0D, 0x0C, 0x0B, 0x0B, 0x0C, 0x19, 0x12, 0x13, 0x0F, 0x14, 0x1D, 0x1A, 0x1F, 0x1E, 0x1D, 0x1A, 0x1C, 0x1C, 0x20, 0x24, 0x2E,
      0x27, 0x20, 0x22, 0x2C, 0x23, 0x1C, 0x1C, 0x28, 0x37, 0x29, 0x2C, 0x30, 0x31, 0x34, 0x34, 0x34, 0x1F, 0x27, 0x39, 0x3D, 0x38, 0x32,
      0x3C, 0x2E, 0x33, 0x34, 0x32, 0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x01, 0x00, 0x01, 0x01, 0x01, 0x11, 0x00, 0xFF, 0xC4, 0x00, 0x14,
      0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x09, 0xFF, 0xC4,
      0x00, 0x14, 0x10, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xDA,
      0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00, 0x2A, 0x9F, 0xFF, 0xD9,
    ];

void main() {
  // Карточка «Этот телефон передаёт камеры» проверяется отдельно.
  CamRelayHoldCard.supported = () => false;
  test('шаблон ссылки — как на сервере', () {
    expect(cameraPattern(vendor: 'hikvision', host: 'admin:1@192.168.1.64/x', channel: '1'),
        'rtsp://192.168.1.64:554/Streaming/tracks/101?starttime={start:hik}&endtime={end:hik}');
    expect(cameraPattern(vendor: 'dahua', host: '10.0.0.5:8554', channel: '3'),
        'rtsp://10.0.0.5:8554/cam/playback?channel=3&subtype=0&starttime={start:dahua}&endtime={end:dahua}');
    expect(cameraPattern(vendor: 'timeonly'), '');
    expect(cameraProblem(vendor: 'hikvision', host: ''), isNotNull);
    expect(cameraProblem(vendor: 'template', template: 'rtsp://1.2.3.4/{cmd}'), contains('{cmd}'));
    expect(cameraProblem(vendor: 'template', template: 'rtsp://u:p@1.2.3.4/x'), isNotNull, reason: 'без логина и пароля');
    expect(cameraProblem(vendor: 'template', template: 'rtsp://1.2.3.4/p?s={start:unixms}'), isNull);
  });

  group('экран «Камеры»', () {
    setUpAll(() async {
      final l = FontLoader('Onest');
      for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
        l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
      }
      await l.load();
    });

    late List<Map<String, dynamic>> calls;
    late List<Map<String, dynamic>> stored;
    late bool legal;
    late StreamController<Uint8List> frames;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      CameraSecrets.debugReset();
      CamerasScreen.scanSupported = () => false;
      calls = [];
      legal = false;
      stored = [
        {'name': 'Касса 1', 'vendor': 'hikvision', 'host': '192.168.1.64', 'channel': '1', 'liveUrl': 'http://192.168.1.64/mjpeg', 'bind': {'kind': 'pos', 'id': 'kassa', 'name': 'Касса'}},
        {'name': 'Зал', 'provider': 'ivideon', 'cameraId': '100-a:0', 'liveUrl': 'http://192.168.1.65/snapshot.jpg'},
      ];
      frames = StreamController<Uint8List>.broadcast();
      CameraLiveView.frames = (url, kind) => frames.stream;
      CamerasScreen.openChecks = () => Stream.value([
            SessionModel(id: 's1', tableId: 't1', tableName: 'Стол 1', status: 'active', startTime: DateTime(2026, 12, 5, 20), plannedEnd: DateTime(2026, 12, 5, 22), employeeName: 'Аня', orderItems: [OrderItem(menuItemId: 'm', name: 'Чай', price: 450, qty: 2)]),
          ]);
      CamerasScreen.tables = () => Stream.value(<TableModel>[]);
      CamerasScreen.gatewayPost = (path, body) async {
        calls.add({'path': path, ...body});
        if (body['action'] == 'saveCameras') {
          if (!legal && body['legalAccepted'] != true) throw Exception('412');
          legal = true;
          stored = [for (final c in body['cameras'] as List) Map<String, dynamic>.from(c as Map)];
        }
        if (body['action'] == 'discover') {
          return {'cameras': [{'cameraId': '100-b:0', 'name': 'Бар', 'status': 'online'}, {'cameraId': '100-b:1', 'name': 'Вход', 'status': 'offline'}]};
        }
        return {'cameras': stored, if (legal) 'legal': {'acceptedAt': 1}};
      };
    });
    tearDown(() => frames.close());

    Future<void> pump(WidgetTester t, double w, double scale) async {
      await t.binding.setSurfaceSize(Size(w, 820));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
        theme: ThemeData(fontFamily: 'Onest'),
        home: MediaQuery(
          data: MediaQueryData(size: Size(w, 820), textScaler: TextScaler.linear(scale)),
          child: CamerasScreen(employee: _anya),
        ),
      ));
      await t.pump();
      await t.pump();
      // Кнопка «＋ Камера» въезжает анимацией — до её конца нажатия мимо.
      await t.pump(const Duration(milliseconds: 600));
    }

    for (final (w, scale) in [(360.0, 1.0), (360.0, 1.6), (1024.0, 1.0)]) {
      testWidgets('просмотр сверху и список без переполнения: $w, ×$scale', (t) async {
        await pump(t, w, scale);
        expect(find.text('Подключаемся…'), findsOneWidget, reason: 'скелетон, пока нет первого кадра');
        frames.add(_jpeg);
        await t.pump();
        expect(find.text('LIVE • В эфире'), findsOneWidget);
        expect(find.textContaining('Открытых чеков: 1'), findsOneWidget, reason: 'плашка открытого чека кассы');
        expect(find.text('Все 2×2'), findsOneWidget);
        expect(find.text('Касса 1'), findsWidgets);
        expect(t.takeException(), isNull);
        await t.tap(find.text('Все 2×2'));
        await t.pump();
        expect(t.takeException(), isNull);
        await t.tap(find.byTooltip('Действия').first);
        await t.pumpAndSettle();
        expect(find.text('Привязать к кассе или столу'), findsOneWidget);
        await t.tapAt(const Offset(5, 5));
        await t.pumpAndSettle();
        await t.tap(find.text('Камера'));
        await t.pumpAndSettle();
        expect(find.text('Новая камера'), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    }

    testWidgets('нет связи с камерой — понятный экран и «Повторить»', (t) async {
      await pump(t, 412, 1);
      frames.addError(Exception('SocketException'));
      await t.pump();
      expect(find.text('Нет связи с камерой'), findsOneWidget);
      expect(find.text('Повторить'), findsOneWidget);
      await t.tap(find.text('Повторить'));
      await t.pump();
      frames.add(_jpeg);
      await t.pump();
      expect(find.text('LIVE • В эфире'), findsOneWidget);
    });

    testWidgets('касса свёрнута — поток на паузе', (t) async {
      await pump(t, 412, 1);
      expect(frames.hasListener, isTrue);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await t.pump();
      expect(frames.hasListener, isFalse, reason: 'видео с камеры не тянем, пока касса свёрнута');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(frames.hasListener, isTrue);
    });

    testWidgets('первая камера: без галочки 152-ФЗ «Сохранить» не нажимается', (t) async {
      stored = [];
      await pump(t, 412, 1);
      expect(find.textContaining('Камер пока нет'), findsOneWidget);
      await t.tap(find.text('Камера'));
      await t.pumpAndSettle();
      await t.tap(find.text('Вручную'));
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextFormField, 'Адрес регистратора в сети заведения'), 'admin:12345@192.168.1.70');
      await t.enterText(find.widgetWithText(TextFormField, 'Название'), 'Бар');
      final save = find.widgetWithText(FilledButton, 'Сохранить');
      await t.scrollUntilVisible(save, 200,
          scrollable: find.descendant(of: find.byType(BottomSheet), matching: find.byType(Scrollable)).first);
      await t.ensureVisible(save);
      expect(t.widget<FilledButton>(save).onPressed, isNull, reason: 'без галочки — кнопка выключена');
      await t.ensureVisible(find.byType(CheckboxListTile));
      await t.tap(find.byType(CheckboxListTile));
      await t.pump();
      expect(t.widget<FilledButton>(save).onPressed, isNotNull);
      await t.ensureVisible(save);
      await t.pumpAndSettle();
      await t.tap(save);
      await t.pumpAndSettle();
      final call = calls.lastWhere((c) => c['action'] == 'saveCameras');
      expect(call['legalAccepted'], isTrue);
      expect(call['employeeName'], 'Аня');
      expect(((call['cameras'] as List).single as Map)['host'], '192.168.1.70', reason: 'логин и пароль не уходят на сервер');
      expect(find.text('Бар'), findsOneWidget);
    });

    testWidgets('найти камеры в облаке по токену и добавить выбранные', (t) async {
      legal = true;
      await pump(t, 412, 1);
      await t.tap(find.text('Камера'));
      await t.pumpAndSettle();
      expect(find.byType(CheckboxListTile), findsNothing, reason: 'галочка уже стоит — второй раз не спрашиваем');
      await t.enterText(find.widgetWithText(TextField, 'Токен Ivideon'), 'tok_1234');
      await t.tap(find.text('Найти камеры автоматически'));
      await t.pumpAndSettle();
      final disc = calls.lastWhere((c) => c['action'] == 'discover');
      expect([disc['provider'], disc['apiKey']], ['ivideon', 'tok_1234']);
      expect(find.text('в сети'), findsOneWidget);
      expect(find.text('не в сети'), findsOneWidget);
      await t.tap(find.text('Добавить выбранные'));
      await t.pumpAndSettle();
      final saved = calls.lastWhere((c) => c['action'] == 'saveCameras')['cameras'] as List;
      expect(saved.length, 4);
      expect((saved[2] as Map)['cameraId'], '100-b:0');
      expect(find.text('Камер добавлено: 2'), findsOneWidget);
    });
    testWidgets('«Найти в сети»: выбрали найденный регистратор — адрес и марка подставились', (t) async {
      legal = true;
      CamerasScreen.lanScan = () async => const [
            LanCamera('192.168.1.64', {554, 8000}, 'hikvision'),
            LanCamera('192.168.1.80', {554, 37777}, 'dahua'),
          ];
      await pump(t, 412, 1);
      await t.tap(find.text('Камера'));
      await t.pumpAndSettle();
      await t.tap(find.text('Вручную'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('cam-find-lan')));
      await t.pumpAndSettle();
      expect(find.text('Похоже на Dahua / Imou / RVi'), findsOneWidget);
      await t.tap(find.text('192.168.1.80'));
      await t.pumpAndSettle();
      await t.enterText(find.widgetWithText(TextFormField, 'Название'), 'Бар');
      final save = find.widgetWithText(FilledButton, 'Сохранить');
      await t.ensureVisible(save);
      await t.tap(save);
      await t.pumpAndSettle();
      final cam = ((calls.lastWhere((c) => c['action'] == 'saveCameras')['cameras'] as List).last as Map);
      expect([cam['host'], cam['vendor']], ['192.168.1.80', 'dahua']);
    });

    testWidgets('логин и пароль камеры: марка, название и снимок подставились сами, пароль не уходит на сервер', (t) async {
      legal = true;
      SharedPreferences.setMockInitialValues({});
      CameraSecrets.debugReset();
      String? asked;
      CamerasScreen.onvif = (h, u, p) async {
        asked = '$h|$u|$p';
        return const OnvifInfo(
          manufacturer: 'HIKVISION',
          model: 'DS-2CD1023',
          host: '192.168.1.90',
          rtspUrl: 'rtsp://192.168.1.90:554/Streaming/Channels/101',
          snapshotUrl: 'http://192.168.1.90/onvif-http/snapshot?Profile_1',
          streams: 2,
        );
      };
      await pump(t, 360, 1.6);
      await t.tap(find.text('Камера'));
      await t.pumpAndSettle();
      await t.tap(find.text('Вручную'));
      await t.pumpAndSettle();
      if (!kSaasMode) {
        expect(find.byKey(const ValueKey('cam-connect')), findsNothing);
        return;
      }
      await t.enterText(find.widgetWithText(TextFormField, 'Адрес регистратора в сети заведения'), '192.168.1.90');
      await t.ensureVisible(find.byKey(const ValueKey('cam-onvif-open')));
      await t.tap(find.byKey(const ValueKey('cam-onvif-open')));
      await t.pumpAndSettle();
      await t.ensureVisible(find.byKey(const ValueKey('cam-user')));
      await t.enterText(find.byKey(const ValueKey('cam-user')), 'admin');
      await t.enterText(find.byKey(const ValueKey('cam-pass')), 'secret');
      await t.ensureVisible(find.byKey(const ValueKey('cam-connect')));
      await t.tap(find.byKey(const ValueKey('cam-connect')));
      await t.pumpAndSettle();
      expect(asked, '192.168.1.90|admin|secret');
      expect(find.textContaining('HIKVISION DS-2CD1023'), findsWidgets);
      expect(find.text('Открыть видео в VLC'), findsOneWidget);
      expect(t.takeException(), isNull);
      final save = find.widgetWithText(FilledButton, 'Сохранить');
      await t.scrollUntilVisible(save, 200,
          scrollable: find.descendant(of: find.byType(BottomSheet), matching: find.byType(Scrollable)).first);
      await t.pumpAndSettle();
      await t.tap(save);
      await t.pumpAndSettle();
      final call = calls.lastWhere((c) => c['action'] == 'saveCameras');
      final cam = (call['cameras'] as List).last as Map;
      expect([cam['vendor'], cam['host'], cam['name'], cam['liveUrl']],
          ['hikvision', '192.168.1.90', 'HIKVISION DS-2CD1023', 'rtsp://192.168.1.90:554/Streaming/Channels/101'],
          reason: 'видео RTSP касса играет сама — оно лучше снимков');
      expect(call.toString().contains('secret'), isFalse, reason: 'пароль камеры не уходит на сервер');
      expect((await CameraSecrets.of('192.168.1.90'))?['password'], 'secret');
    });

    testWidgets('логин и пароль без адреса: касса сама ищет камеру в сети, ошибки — под кнопкой', (t) async {
      legal = true;
      SharedPreferences.setMockInitialValues({});
      CameraSecrets.debugReset();
      final asked = <String>[];
      CamerasScreen.lanScan = () async => const [
            LanCamera('192.168.1.70', {554}, null),
            LanCamera('192.168.1.88', {554, 2020}, 'tapo'),
          ];
      var good = false;
      CamerasScreen.onvif = (h, u, p) async {
        asked.add('$h|$u');
        if (!good) throw const OnvifException('Неверный логин или пароль камеры');
        return const OnvifInfo(manufacturer: 'TP-Link', model: 'Tapo C200', host: '192.168.1.88:2020', rtspUrl: 'rtsp://192.168.1.88:554/stream1');
      };
      await pump(t, 360, 1.6);
      await t.tap(find.text('Камера'));
      await t.pumpAndSettle();
      await t.tap(find.text('Вручную'));
      await t.pumpAndSettle();
      if (!kSaasMode) return;
      await t.ensureVisible(find.byKey(const ValueKey('cam-onvif-open')));
      await t.tap(find.byKey(const ValueKey('cam-onvif-open')));
      await t.pumpAndSettle();
      await t.ensureVisible(find.byKey(const ValueKey('cam-user')));
      await t.enterText(find.byKey(const ValueKey('cam-user')), 'owner@example.com');
      await t.enterText(find.byKey(const ValueKey('cam-pass')), 'cloud');
      await t.ensureVisible(find.byKey(const ValueKey('cam-connect')));
      await t.tap(find.byKey(const ValueKey('cam-connect')));
      await t.pumpAndSettle();
      // Сначала Tapo (порт ONVIF 2020), на неверном пароле перебор останавливается.
      expect(asked, ['192.168.1.88|owner@example.com']);
      final msg = find.byKey(const ValueKey('cam-onvif-msg'));
      expect(msg, findsOneWidget);
      expect((t.widget<Text>(msg)).data, allOf(contains('Неверный логин'), contains('Учётная запись камеры')));
      good = true;
      await t.enterText(find.byKey(const ValueKey('cam-user')), 'cam');
      await t.ensureVisible(find.byKey(const ValueKey('cam-connect')));
      await t.tap(find.byKey(const ValueKey('cam-connect')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('cam-onvif-msg')), findsNothing);
      expect(find.textContaining('TP-Link Tapo C200'), findsWidgets);
      expect(t.takeException(), isNull);
    });

    testWidgets('все камеры заведения сами: пароль подключённой подошёл — добавлена; не подошёл — «Подключить их»', (t) async {
      legal = true;
      stored = [
        {'name': 'Касса', 'vendor': 'tapo', 'liveUrl': 'rtsp://192.168.1.88:554/stream1'},
      ];
      await CameraSecrets.save('192.168.1.88', user: 'cam', password: 'p1');
      CamerasScreen.scanSupported = () => true;
      CamerasScreen.lanScan = () async => const [
            LanCamera('192.168.1.88', {554, 2020}, 'tapo'),
            LanCamera('192.168.1.89', {554, 2020}, 'tapo'),
            LanCamera('192.168.1.90', {554, 2020}, 'tapo'),
          ];
      CamerasScreen.onvif = (h, u, p) async {
        final ip = h.split(':').first;
        if (ip == '192.168.1.89' && p == 'p1') {
          return const OnvifInfo(manufacturer: 'TP-Link', model: 'Tapo C200', host: '192.168.1.89:2020', rtspUrl: 'rtsp://192.168.1.89:554/stream1');
        }
        if (ip == '192.168.1.90' && p == 'p2') {
          return const OnvifInfo(manufacturer: 'TP-Link', model: 'Tapo C210', host: '192.168.1.90:2020', rtspUrl: 'rtsp://192.168.1.90:554/stream1');
        }
        throw const OnvifException('Неверный логин или пароль камеры');
      };
      await pump(t, 360, 1.6);
      await t.pumpAndSettle();
      expect(stored.length, 2, reason: 'вторая камера добавлена сама');
      expect(stored.last['liveUrl'], 'rtsp://192.168.1.89:554/stream1');
      expect(find.byKey(const ValueKey('cam-pending')), findsOneWidget);
      await t.ensureVisible(find.byKey(const ValueKey('cam-pending-connect')));
      await t.tap(find.byKey(const ValueKey('cam-pending-connect')));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const ValueKey('cam-all-pass')), 'p2');
      await t.tap(find.text('Подключить'));
      await t.pumpAndSettle();
      expect(stored.length, 3);
      expect(stored.toString(), isNot(contains('p2')), reason: 'пароль не уходит на сервер');
      expect(find.byKey(const ValueKey('cam-pending')), findsNothing);
      expect(t.takeException(), isNull);
    });

    test('порядок перебора: сначала Tapo и порты ONVIF', () {
      expect(onvifCandidates(const [
        LanCamera('a', {554}, null),
        LanCamera('b', {554, 8000}, 'hikvision'),
        LanCamera('c', {2020}, 'tapo'),
      ]), ['c', 'b', 'a']);
    });

    testWidgets('Xiaomi: только время, адрес не обязателен, подсказка где запись', (t) async {
      legal = true;
      await pump(t, 412, 1);
      await t.tap(find.text('Камера'));
      await t.pumpAndSettle();
      await t.tap(find.text('Вручную'));
      await t.pumpAndSettle();
      await t.tap(find.text(cameraVendor('hikvision').label).last);
      await t.pumpAndSettle();
      await t.tap(find.text(cameraVendor('xiaomi').label).last);
      await t.pumpAndSettle();
      expect(find.textContaining('Mi Home'), findsOneWidget);
      expect(find.widgetWithText(TextFormField, 'Адрес камеры в сети (необязательно)'), findsOneWidget);
      await t.enterText(find.widgetWithText(TextFormField, 'Название'), 'Кухня');
      final save = find.widgetWithText(FilledButton, 'Сохранить');
      await t.ensureVisible(save);
      await t.tap(save);
      await t.pumpAndSettle();
      final cam = ((calls.lastWhere((c) => c['action'] == 'saveCameras')['cameras'] as List).last as Map);
      expect(cam['vendor'], 'xiaomi');
      expect(cam.containsKey('host'), isFalse);
    });
  });
}
