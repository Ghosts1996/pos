import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/camera_app_launcher.dart';
import 'package:hookah_pos/widgets/camera_remote_help.dart';

// «Как смотреть из дома» (23.12.2026): без сервера ZalPOS — приложение
// камеры, белый IP, Keenetic. Телефон 360, шрифт ×1 и ×1,3, настоящий Onest.
void main() {
  setUpAll(() async {
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
  });

  for (final scale in [1.0, 1.3]) {
    testWidgets('подсказка: три способа, кнопка приложения камеры — ×$scale', (t) async {
      t.view.physicalSize = const Size(720, 1280);
      t.view.devicePixelRatio = 2;
      t.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(() {
        t.view.reset();
        t.platformDispatcher.clearTextScaleFactorTestValue();
      });
      CameraOfficialApp? opened;
      final old = openCameraApp;
      openCameraApp = (a) async {
        opened = a;
        return true;
      };
      addTearDown(() => openCameraApp = old);
      await t.pumpWidget(MaterialApp(
          theme: ThemeData(fontFamily: 'Onest'),
          home: Builder(
              builder: (c) => Scaffold(
                  body: Center(
                      child: TextButton(
                          onPressed: () => CameraRemoteHelp.show(c, vendor: 'tapo'), child: const Text('открыть')))))));
      await t.tap(find.text('открыть'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('remote-help-app')));
      expect(opened?.name, 'Tapo');
      final list = find.descendant(of: find.byType(CameraRemoteHelp), matching: find.byType(Scrollable)).first;
      await t.scrollUntilVisible(find.textContaining('Белый IP'), 200, scrollable: list);
      await t.scrollUntilVisible(find.textContaining('Роутер Keenetic'), 200, scrollable: list);
      expect(find.textContaining('Роутер Keenetic'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
}
