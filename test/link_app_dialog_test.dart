// Окно «Привязать приложение»: сначала показываем, чьё приложение нашли, и
// только по второй кнопке переносим; чужой номер — предупреждение; ошибка
// остаётся в окне, введённый ID не пропадает.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/client_models.dart';
import 'package:hookah_pos/services/guest_link_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/link_app_dialog.dart';

class _Service extends Fake implements GuestLinkService {
  ClientProfile? found;
  Object? fail;
  final linked = <String>[];
  @override
  Future<ClientProfile?> findApp(String input) async => found;
  @override
  Future<void> linkApp({required ClientProfile guest, required ClientProfile app, String? phone}) async {
    if (fail != null) throw fail!;
    linked.add('${guest.uid}>${app.uid}');
  }
}

ClientProfile _p(String uid, {String name = '', String phone = '', int visits = 0, double bonus = 0}) =>
    ClientProfile(uid: uid, name: name, phone: phone, visits: visits, bonusBalance: bonus, createdAt: DateTime(2026));

void main() {
  for (final scale in [1.0, 1.6]) {
    testWidgets('найти, проверить, привязать (шрифт ×$scale)', (t) async {
      t.view.physicalSize = const Size(360, 640);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final service = _Service();
      bool? done;
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.current,
        builder: (c, w) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () async => done = await showLinkApp(c, _p('old', name: 'Роман', phone: '79045153623', visits: 3, bonus: 86), service: service),
            child: const Text('го'),
          ),
        ),
      ));
      await t.tap(find.text('го'));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), 'к7');
      await t.tap(find.text('Найти'));
      await t.pumpAndSettle();
      expect(find.text('В ID устройства 6 знаков'), findsOneWidget);
      await t.enterText(find.byType(TextField), 'к7qm4x');
      await t.tap(find.text('Найти'));
      await t.pumpAndSettle();
      expect(find.textContaining('ID K7QM4X не найдено'), findsOneWidget);
      service.found = _p('app', phone: '79990001122');
      await t.tap(find.text('Найти'));
      await t.pumpAndSettle();
      expect(service.linked, isEmpty, reason: 'без подтверждения ничего не переносим');
      expect(find.textContaining('другой номер: 79990001122'), findsOneWidget);
      service.fail = StateError('Нет связи');
      await t.tap(find.text('Привязать'));
      await t.pumpAndSettle();
      expect(find.textContaining('Нет связи'), findsOneWidget);
      service.fail = null;
      await t.tap(find.text('Привязать'));
      await t.pumpAndSettle();
      expect(service.linked, ['old>app']);
      expect(done, isTrue);
      expect(t.takeException(), isNull);
    });
  }
}
