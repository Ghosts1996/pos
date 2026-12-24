import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/screens/employee/mix_training_tab.dart';
import 'package:hookah_pos/services/ai/study_knowledge.dart';
import 'package:hookah_pos/services/bar/bar_bible.dart';
import 'package:hookah_pos/services/hookah/hookah_bible.dart';
import 'package:hookah_pos/services/hookah/packing.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';

// «Библия мастера миксов» (обучение на полке миксов), новые главы
// «Библии бармена» и ответы ассистента по обоим справочникам без ИИ.
void main() {
  group('справочник мастера миксов', () {
    test('главы не пустые, без повторов', () {
      expect(kHookahAllChapters.map((c) => c.id).toSet().length, kHookahAllChapters.length);
      for (final c in kHookahAllChapters) {
        expect(c.title, isNotEmpty);
        expect(c.lead, isNotEmpty);
        expect(c.points, isNotEmpty, reason: c.id);
      }
    });

    test('у бармена главы без повторов и стало больше', () {
      final all = [...kBarEncyclopedia, ...kBarMixology];
      expect(all.map((c) => c.id).toSet().length, all.length);
      expect(kBarEncyclopedia.length, greaterThanOrEqualTo(19));
      expect(kBarMixology.length, greaterThanOrEqualTo(12));
    });

    for (var seed = 0; seed < 40; seed++) {
      test('экзамен $seed: 10 разных вопросов, верный ответ на месте', () {
        final qs = HookahExam.build(count: 10, random: Random(seed));
        expect(qs, hasLength(10));
        expect(qs.map((q) => q.text).toSet(), hasLength(10));
        for (final q in qs) {
          expect(q.options.length, inInclusiveRange(2, 4), reason: q.text);
          expect(q.options.toSet().length, q.options.length, reason: q.text);
          expect(q.answer, inInclusiveRange(0, q.options.length - 1));
          expect(q.why, isNotEmpty);
        }
      });
    }

    test('порог — 80 %', () => expect(HookahExam.passMark(10), 8));
  });

  group('ассистент отвечает по справочнику', () {
    String? a(String q, {bool hookah = true}) => StudyKnowledge.answer(q, hookah: hookah);

    test('угли и жар', () {
      expect(a('как разжечь угли'), contains('Угли и разжиг'));
      expect(a('почему горчит кальян'), contains('Жар'));
      expect(a('сколько воды наливать в колбу, на сколько шахта в воде?'), contains('2–3 см'));
      expect(a('почему кальян свистит'), contains('уплотнител'));
    });

    test('бар', () {
      expect(a('при какой температуре подают игристое', hookah: false), contains('6–8 °C'));
      expect(a('как пьют абсент', hookah: false), contains('Абсент'));
      expect(a('рецепт негрони', hookah: false), contains('Негрони'));
      expect(a('при какой температуре заваривать зелёный чай', hookah: false), contains('70–80 °C'));
    });

    test('кальянные главы — только у заведения с полкой миксов', () {
      expect(a('как разжечь угли', hookah: false), isNull);
    });

    test('обычный вопрос не перехватывается', () {
      expect(a('сколько свободных столов'), isNull);
      expect(a('привет'), isNull);
    });

    test('в подсказку ИИ уходят главы', () {
      expect(StudyKnowledge.context('как забивать тёмный лист', hookah: true), contains('СПРАВОЧНИК'));
    });
  });

  test('у каждой схемы есть всё, что покажет карточка', () {
    expect(kPacking.keys, PackStyle.values);
    for (final p in kPacking.values) {
      expect([p.note, p.effect, p.fits], everyElement(isNotEmpty), reason: p.title);
      expect(p.how, hasLength(3), reason: p.title);
      expect(p.bitter, inInclusiveRange(1, 3));
      if (p.rated) expect(p.scales.map((e) => e.$2), everyElement(inInclusiveRange(1, 5)), reason: p.title);
    }
  });

  group('экран', () {
    setUpAll(() async {
      final l = FontLoader('Onest');
      for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
        l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
      }
      await l.load();
    });

    Widget app(double scale) => MaterialApp(
          theme: ThemeData(fontFamily: 'Onest'),
          home: MediaQuery(
            data: MediaQueryData(size: const Size(360, 760), textScaler: TextScaler.linear(scale)),
            child: const Scaffold(body: MixTrainingTab()),
          ),
        );
    Finder list(String k) => find.descendant(of: find.byKey(Key(k)), matching: find.byType(Scrollable)).first;

    for (final scale in [1.0, 1.6]) {
      testWidgets('все разделы и экзамен, шрифт ×$scale', (t) async {
        await t.binding.setSurfaceSize(const Size(360, 760));
        addTearDown(() => t.binding.setSurfaceSize(null));
        await t.pumpWidget(app(scale));
        await t.pumpAndSettle();

        await t.scrollUntilVisible(find.byKey(const Key('mix-ch-coals')), 200, scrollable: list('mix-list-basics'));
        await t.tap(find.byKey(const Key('mix-ch-coals')));
        await t.pumpAndSettle();
        expect(find.textContaining('кокосовые'), findsWidgets);

        for (final part in ['heat', 'mixing', 'service']) {
          await t.scrollUntilVisible(find.byKey(Key('mix-study-$part')), 80, scrollable: list('mix-study-parts'));
          await t.tap(find.byKey(Key('mix-study-$part')));
          await t.pumpAndSettle();
        }
        await t.scrollUntilVisible(find.byKey(const Key('mix-study-heat')), -80, scrollable: list('mix-study-parts'));
        await t.tap(find.byKey(const Key('mix-study-heat')));
        await t.pumpAndSettle();
        // Каждая схема открывается крупно: как сделать и на что влияет.
        for (final k in PackStyle.values) {
          final card = find.byKey(Key('mix-pack-${k.name}'));
          await t.scrollUntilVisible(card, 200, scrollable: list('mix-list-heat'));
          await t.ensureVisible(card);
          await t.pumpAndSettle();
          await t.tap(card);
          await t.pumpAndSettle();
          expect(find.text('На что влияет'), findsOneWidget, reason: k.name);
          expect(t.takeException(), isNull, reason: k.name);
          Navigator.of(t.element(find.byKey(const Key('mix-pack-sheet')))).pop();
          await t.pumpAndSettle();
        }
        await t.scrollUntilVisible(find.byKey(const Key('mix-ch-session')), 300, scrollable: list('mix-list-heat'));

        await t.scrollUntilVisible(find.byKey(const Key('mix-study-exam')), 80, scrollable: list('mix-study-parts'));
        await t.tap(find.byKey(const Key('mix-study-exam')));
        await t.pumpAndSettle();
        expect(find.text('Экзамен мастера миксов'), findsOneWidget);
        await t.scrollUntilVisible(find.byKey(const Key('mix-exam-start')), 200, scrollable: list('mix-exam-intro'));
        await t.ensureVisible(find.byKey(const Key('mix-exam-start')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('mix-exam-start')));
        await t.pumpAndSettle();
        for (var i = 0; i < 10; i++) {
          await t.scrollUntilVisible(find.byKey(const Key('mix-exam-opt-0')), 150, scrollable: list('mix-exam'));
          await t.ensureVisible(find.byKey(const Key('mix-exam-opt-0')));
          await t.pumpAndSettle();
          await t.tap(find.byKey(const Key('mix-exam-opt-0')));
          await t.pumpAndSettle();
          await t.scrollUntilVisible(find.byKey(const Key('mix-exam-next')), 200, scrollable: list('mix-exam'));
          await t.ensureVisible(find.byKey(const Key('mix-exam-next')));
          await t.pumpAndSettle();
          await t.tap(find.byKey(const Key('mix-exam-next')));
          await t.pumpAndSettle();
        }
        expect(find.byKey(const Key('mix-exam-verdict')), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    }

    // Посмотреть глазами: SHOTS=<папка> … --update-goldens
    final shots = Platform.environment['SHOTS'] ?? '';
    for (final dark in [true, false]) {
      testWidgets('снимки ${dark ? 'тёмной' : 'светлой'} темы', (t) async {
        final c = FontLoader('CormorantGaramond')..addFont(Future.value(ByteData.sublistView(File('assets/fonts/CormorantGaramond-SemiBold.ttf').readAsBytesSync())));
        await c.load();
        await t.binding.setSurfaceSize(const Size(390, 2600));
        addTearDown(() => t.binding.setSurfaceSize(null));
        AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
        addTearDown(() => AppColors.palette = AppPalette.dark);
        await t.pumpWidget(MaterialApp(
          theme: AppTheme.current,
          home: const Scaffold(body: MixTrainingTab(initial: MixStudy.heat)),
        ));
        await t.pumpAndSettle();
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('$shots/pack_${dark ? 'dark' : 'light'}.png'));
        await t.binding.setSurfaceSize(const Size(390, 844));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('mix-pack-edges')));
        await t.pumpAndSettle();
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('$shots/pack_sheet_${dark ? 'dark' : 'light'}.png'));
      }, skip: shots.isEmpty);
    }
  });
}
