import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/cam_archive/archive_client.dart';
import 'package:hookah_pos/services/cam_archive/cam_archive.dart';
import 'package:hookah_pos/services/cam_relay.dart';
import 'package:hookah_pos/services/device_name.dart';
import 'package:hookah_pos/services/plan_capabilities.dart';
import 'package:hookah_pos/widgets/cam_archive_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUpAll(() async {
    final l = FontLoader('Onest')..addFont(rootBundle.load('assets/fonts/Onest-Regular.ttf'));
    await l.load();
  });

  test('телефон, планшет, моноблок — по экрану', () {
    expect([360.0, 411.0, 480.0].map(DeviceName.byScreen), everyElement(DeviceKind.phone));
    expect([600.0, 720.0, 800.0].map(DeviceName.byScreen), everyElement(DeviceKind.tablet));
    expect([900.0, 1080.0].map(DeviceName.byScreen), everyElement(DeviceKind.mono));
  });

  test('подписи: что это и система, без повторов', () {
    expect(DeviceName.title(DeviceKind.phone, 'Android'), 'Телефон Android');
    expect(DeviceName.title(DeviceKind.mono, 'Windows'), 'Моноблок Windows');
    expect(DeviceName.title(null, 'Android'), 'Устройство Android');
    expect(DeviceName.withName('Касса бар', DeviceKind.tablet, 'Android'), 'Касса бар, планшет Android');
    expect(DeviceName.withName('Планшет у бара', DeviceKind.tablet, 'Android'), 'Планшет у бара');
    expect(DeviceName.withName('', DeviceKind.pc, 'Windows'), 'Компьютер Windows');
    expect(DeviceKind.of('<b>'), isNull);
  });

  test('экран лимита устройств: вид с кассы, а у старых касс — по системе', () {
    String title(Map<String, dynamic> d) => DeviceSlot.fromMap('x', d).title;
    expect(title({'platform': 'windows', 'deviceKind': 'mono'}), 'Моноблок Windows');
    expect(title({'platform': 'windows'}), 'Компьютер Windows');
    expect(title({'platform': 'android', 'deviceKind': 'phone'}), 'Телефон Android');
    expect(title({'platform': 'android'}), 'Устройство Android');
    expect(title({'platform': 'android', 'deviceName': 'Бар'}), 'Бар');
  });

  test('поправили вручную — помним и не перезаписываем определённым', () async {
    SharedPreferences.setMockInitialValues({'zal_device_kind': 'tablet'});
    expect(await DeviceName.kind(), DeviceKind.tablet);
    await DeviceName.choose(DeviceKind.mono);
    expect(await DeviceName.kind(), DeviceKind.mono);
  });

  Map<String, dynamic> rec({int at = 0, int used = 3 << 30, int? free = 40 << 30, int? perDay = 4 << 30, bool full = false, int skew = 0}) => {
        'device': 'Касса, моноблок Windows',
        'ip': '192.168.0.5',
        'port': 18766,
        'pass': 'p',
        'at': at,
        'skew': skew,
        'days': 5,
        'gb': 20,
        'used': used,
        'free': free,
        'perDay': perDay,
        'full': full,
        'cams': [
          {'host': '192.168.0.154', 'from': 1000000, 'to': 9000000, 'note': 'пишется'},
          {'host': '192.168.10.126', 'from': 0, 'to': 0, 'note': 'камера не отвечает'},
        ],
      };

  test('у кого есть момент: камера, время, поправка часов', () {
    List<CamRecorder> who(int ms, {String host = '192.168.0.154', int skew = 0}) =>
        ArchiveClient.who([ArchiveClient.parse('rec_a', rec(skew: skew))], host, DateTime.fromMillisecondsSinceEpoch(ms));
    expect(who(5000000), hasLength(1));
    expect(who(500000), isEmpty, reason: 'раньше первой записи');
    expect(who(9060000), hasLength(1), reason: 'только что: отметка раз в минуту');
    expect(who(9900000), isEmpty);
    expect(who(5000000, host: '192.168.10.126'), isEmpty);
    expect(who(9900000, skew: 900000), hasLength(1));
    expect(ArchiveClient.parse('rec_b', {'cams': 'мусор', 'at': 'x', 'port': null}).cams, isEmpty);
  });

  group('карточка «Записывать камеры»', () {
    final applied = <bool>[];
    late Map<String, dynamic> doc;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      applied.clear();
      doc = rec(at: CamRelay.nowMs());
      CamArchiveCard.debugApply = ({required wipe}) async => applied.add(wipe);
      ArchiveClient.recorders = () async => [ArchiveClient.parse('rec_${await CamRelay.myId()}', doc)];
    });
    tearDown(() => CamArchiveCard.debugApply = null);

    Future<void> show(WidgetTester t, double scale) async {
      t.view.physicalSize = const Size(360, 1500);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        theme: ThemeData(fontFamily: 'Onest'),
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 1500), textScaler: TextScaler.linear(scale)),
          child: Scaffold(body: ListView(children: const [CamArchiveCard()])),
        ),
      ));
      await t.pump(const Duration(milliseconds: 100));
      await t.pump(const Duration(milliseconds: 100));
    }

    for (final scale in [1.0, 1.6]) {
      testWidgets('по умолчанию выключено; включили — срок, место, камеры, ×$scale', (t) async {
        await show(t, scale);
        expect(t.widget<SwitchListTile>(find.byType(SwitchListTile)).value, isFalse);
        expect(find.text('5 дн.'), findsNothing);
        expect(find.textContaining('не меньше 1 ГБ'), findsOneWidget);
        await t.tap(find.byType(Switch));
        await t.pump(const Duration(seconds: 3));
        await t.pump(const Duration(milliseconds: 100));
        expect((await CamArchiveConfig.load()).on, isTrue);
        expect(find.text('3,0 ГБ'), findsOneWidget);
        expect(find.text('40,0 ГБ'), findsOneWidget);
        expect(find.text('на все 5 дн.'), findsOneWidget);
        expect(find.textContaining('камера не отвечает'), findsOneWidget);
        doc = rec(at: CamRelay.nowMs(), perDay: 8 << 30, full: true, free: 1 << 30);
        await t.tap(find.byKey(const ValueKey('arc-дн.-7')));
        await t.pump(const Duration(seconds: 3));
        await t.pump(const Duration(milliseconds: 100));
        expect((await CamArchiveConfig.load()).days, 7);
        expect(find.text('примерно на 2 суток'), findsOneWidget);
        expect(find.textContaining('почти нет места'), findsOneWidget);
        // Выключили — спросили про записи; «Стереть» освобождает память.
        await t.tap(find.byType(Switch));
        await t.pumpAndSettle();
        await t.tap(find.text('Стереть'));
        await t.pump(const Duration(seconds: 3));
        expect((await CamArchiveConfig.load()).on, isFalse);
        expect(applied.last, isTrue);
        await t.pumpWidget(const SizedBox());
      }, skip: !kSaasMode, variant: TargetPlatformVariant.only(TargetPlatform.android));
    }
  });
}
