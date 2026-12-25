// Сообщение «чек не напечатался» живёт дольше экрана оплаты: «Что делать»
// обязано открываться, когда экран, который его показал, уже закрыт.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/printer_issue_snack.dart';

void main() {
  const why = 'Принтер 192.168.0.250 не отвечает — по этому адресу никого нет. Узнайте адрес принтера.';

  Future<void> closedScreen(WidgetTester t, {Future<void> Function()? retry}) async {
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
      theme: AppTheme.current,
      home: Scaffold(
        body: Builder(
          builder: (home) => TextButton(
            onPressed: () => Navigator.of(home).push(MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: Builder(
                  builder: (pay) => TextButton(
                    onPressed: () {
                      showPrinterIssue(pay, 'Чек не напечатался', detail: why, retry: retry);
                      Navigator.of(pay).pop();
                    },
                    child: const Text('Оплатить'),
                  ),
                ),
              ),
            )),
            child: const Text('Стол'),
          ),
        ),
      ),
    ));
    await t.tap(find.text('Стол'));
    await t.pumpAndSettle();
    await t.tap(find.text('Оплатить'));
    await t.pumpAndSettle();
    expect(find.text('Оплатить'), findsNothing);
  }

  testWidgets('«Что делать» открывается после закрытия оплаты', (t) async {
    await closedScreen(t);
    expect(find.text('Принтер не отвечает'), findsOneWidget, reason: 'в сообщении — без адреса и обрезки');
    await t.tap(find.text('Что делать'));
    await t.pumpAndSettle();
    expect(find.text(why), findsOneWidget, reason: 'причина целиком — в окне');
    expect(find.text('Напечатать ещё раз'), findsNothing);
    expect(find.text('Настройки принтера'), findsNothing, reason: 'настройки — только администратору');
    expect(t.takeException(), isNull);
  });

  testWidgets('нажатие на сам текст тоже открывает окно; повтор печати', (t) async {
    var tries = 0;
    await closedScreen(t, retry: () async {
      if (++tries == 1) throw 'Кончилась бумага';
    });
    await t.tap(find.text('Чек не напечатался'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('printer-again')));
    await t.pumpAndSettle();
    expect(find.text('Кончилась бумага'), findsOneWidget);
    await t.tap(find.byKey(const ValueKey('printer-again')));
    await t.pumpAndSettle();
    expect(find.text('Напечатано'), findsOneWidget);
    expect(tries, 2);
    await t.tap(find.text('Готово'));
    await t.pumpAndSettle();
    expect(find.text('Напечатано'), findsNothing);
  });

  testWidgets('крупный шрифт на узком экране не ломает окно', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
      theme: AppTheme.current,
      builder: (c, child) =>
          MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: const TextScaler.linear(1.6)), child: child!),
      home: Scaffold(
        body: Builder(
          builder: (c) => TextButton(
              onPressed: () => showPrinterIssue(c, 'Принтер не подключён',
                  detail: 'Админ → «Интеграции» → «Чековый принтер»', setup: true),
              child: const Text('х')),
        ),
      ),
    ));
    await t.tap(find.text('х'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await t.tap(find.text('Принтер не подключён'));
    await t.pumpAndSettle();
    expect(find.textContaining('Найти в сети'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  test('короткая причина', () {
    expect(shortPrinterDetail(why), 'Принтер не отвечает');
    expect(shortPrinterDetail('Админ → «Интеграции» → «Чековый принтер»'), contains('Интеграции'));
    expect(shortPrinterDetail(null), '');
  });
}
