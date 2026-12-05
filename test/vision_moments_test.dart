// ИИ-разборы «Видеоконтроль и касса» (SaaS): кнопки «Смотреть момент (−7 с)»
// появляются только у меток [E1]…, которые ИИ упомянул и которые прислал
// сервер (refs), без повторов; ссылки — из refs, не из текста ИИ.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/screens/admin/ai_insights_screen.dart';

void main() {
  test('метки событий из ответа ИИ', () {
    const text = 'Проверьте [E2] и [E1], потом снова [E2]. Метки [E9] нет у сервера, [X1] — не метка.';
    expect(VisionMomentButtons.mentioned(text, ['E1', 'E2', 'E3']), ['E2', 'E1']);
    expect(VisionMomentButtons.mentioned('без меток', ['E1']), isEmpty);
  });

  testWidgets('кнопки только по известным меткам, узкий экран без переполнения', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: VisionMomentButtons(text: 'Смотрите [E1] и [E5]', refs: {
          'E1': {'label': 'Фантомная продажа', 'video_deep_links': [
            {'camera': 'Касса', 'url': 'https://x.ru/a', 'exact': false, 'local_time': '05.12.2026 20:29:53'},
          ]},
        }),
      ),
    ));
    expect(find.textContaining('E1 · Смотреть момент (−7 с)'), findsOneWidget);
    expect(find.textContaining('E5'), findsNothing);
    await t.tap(find.textContaining('Смотреть момент'));
    await t.pumpAndSettle();
    expect(find.textContaining('Запись с 05.12.2026 20:29:53 (за 7 секунд до события)'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
