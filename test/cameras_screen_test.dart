// Касса · Админ → «Камеры» (SaaS): список с сервера, добавление камеры,
// адрес без логина и пароля, понятная ошибка, шаблон ссылки — как на
// сервере (antifraud.js patternOf), крупный шрифт не ломает экран.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/screens/admin/cameras_screen.dart';
import 'package:hookah_pos/utils/camera_links.dart';

final _anya = Employee(id: 'e1', name: 'Аня', pinCode: '1111', role: 'admin');

void main() {
  test('шаблон ссылки — как на сервере', () {
    expect(cameraPattern(vendor: 'hikvision', host: 'admin:1@192.168.1.64/x', channel: '1'),
        'rtsp://192.168.1.64:554/Streaming/tracks/101?starttime={start:hik}&endtime={end:hik}');
    expect(cameraPattern(vendor: 'dahua', host: '10.0.0.5:8554', channel: '3'),
        'rtsp://10.0.0.5:8554/cam/playback?channel=3&subtype=0&starttime={start:dahua}&endtime={end:dahua}');
    expect(cameraPattern(vendor: 'timeonly'), '');
    expect(cameraProblem(vendor: 'hikvision', host: ''), isNotNull);
    expect(cameraProblem(vendor: 'template', template: 'rtsp://1.2.3.4/{cmd}'), contains('{cmd}'));
    expect(cameraProblem(vendor: 'template', template: 'rtsp://u:p@1.2.3.4/x'), isNotNull, reason: 'без логина и пароля');
    expect(cameraProblem(vendor: 'template', template: 'rtsp://1.2.3.4/p?s={start:iso}'), isNull);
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
    setUp(() {
      calls = [];
      stored = [
        {'name': 'Касса', 'vendor': 'hikvision', 'host': '192.168.1.64', 'channel': '1'},
      ];
      CamerasScreen.gatewayPost = (path, body) async {
        calls.add({'path': path, ...body});
        if (body['action'] == 'saveCameras') {
          stored = [for (final c in body['cameras'] as List) Map<String, dynamic>.from(c as Map)];
        }
        return {'cameras': stored, 'vendors': []};
      };
    });

    Future<void> pump(WidgetTester t, double w, double scale) async {
      await t.binding.setSurfaceSize(Size(w, 780));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
        theme: ThemeData(fontFamily: 'Onest'),
        home: MediaQuery(
          data: MediaQueryData(size: Size(w, 780), textScaler: TextScaler.linear(scale)),
          child: CamerasScreen(employee: _anya),
        ),
      ));
      await t.pumpAndSettle();
    }

    for (final (w, scale) in [(360.0, 1.0), (360.0, 1.6), (1024.0, 1.0)]) {
      testWidgets('список и окно камеры без переполнения: $w, ×$scale', (t) async {
        await pump(t, w, scale);
        expect(find.text('Касса'), findsOneWidget);
        await t.tap(find.text('Камера'));
        await t.pumpAndSettle();
        expect(find.text('Новая камера'), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    }

    testWidgets('добавить камеру: ошибка адреса, затем сохранение без пароля', (t) async {
      await pump(t, 412, 1);
      await t.tap(find.text('Камера'));
      await t.pumpAndSettle();
      await t.tap(find.text('Сохранить'));
      await t.pumpAndSettle();
      expect(find.textContaining('Впишите адрес регистратора'), findsOneWidget, reason: 'без адреса — подсказка, окно не закрылось');
      await t.enterText(find.widgetWithText(TextFormField, 'Адрес регистратора в сети заведения'), 'admin:12345@192.168.1.70');
      await t.enterText(find.widgetWithText(TextFormField, 'Название'), 'Бар');
      await t.tap(find.text('Сохранить'));
      await t.pumpAndSettle();
      final save = calls.lastWhere((c) => c['action'] == 'saveCameras');
      expect(save['employeeName'], 'Аня');
      final cams = save['cameras'] as List;
      expect(cams.length, 2);
      expect((cams[1] as Map)['host'], '192.168.1.70', reason: 'логин и пароль не уходят на сервер');
      expect(find.text('Бар'), findsOneWidget);
      expect(find.text('Камера добавлена'), findsOneWidget);
    });
  });
}
