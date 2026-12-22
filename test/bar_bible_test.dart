import 'dart:io';
import 'dart:math';

import 'package:hookah_pos/services/bar/bar_atlas_more.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/screens/employee/bar_shelf_screen.dart';
import 'package:hookah_pos/services/bar/bar_bible.dart';
import 'package:hookah_pos/services/bar/bar_photos.dart';
import 'package:hookah_pos/services/bar/bar_shelf.dart';
import 'package:hookah_pos/services/bar/cocktails.dart';
import 'package:hookah_pos/widgets/bar_atlas.dart';

// «Библия бармена»: справочник, атлас, экзамен и вкладка «Обучение»
// на телефоне при обычном и крупном шрифте (настоящий Onest).
void main() {
  group('справочник', () {
    test('главы не пустые, без повторов', () {
      for (final list in [kBarEncyclopedia, kBarMixology]) {
        expect(list.map((c) => c.id).toSet().length, list.length);
        for (final c in list) {
          expect(c.title, isNotEmpty);
          expect(c.lead, isNotEmpty);
          expect(c.points, isNotEmpty, reason: c.id);
        }
      }
    });

    test('в атласе все бокалы и все инструменты', () {
      expect(kGlassAtlas.map((g) => g.glass).toSet(), BarGlass.values.toSet());
      expect(kToolAtlas.map((t) => t.tool).toSet(), BarTool.values.toSet());
    });

    test('у каждого бокала (кроме снифтера — его не мешают) есть коктейль из справочника', () {
      for (final g in kGlassAtlas.where((g) => g.glass != BarGlass.snifter)) {
        expect(kCocktails.any((c) => c.glass == g.glass), isTrue, reason: g.glass.label);
      }
    });

    test('фото атласа: у каждого бокала и инструмента — свой файл', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec.contains('- assets/bar/'), isTrue);
      expect(kGlassPhotos.length, BarGlass.values.length);
      expect(kToolPhotos.length, BarTool.values.length);
      for (final p in [...kGlassPhotos.values, ...kToolPhotos.values]) {
        expect(File(p.asset).existsSync(), isTrue, reason: p.asset);
        expect(File(p.asset).lengthSync(), lessThan(60 * 1024), reason: 'лёгкое фото: ${p.asset}');
      }
    });

    test('ни «кальян», ни «табак» в текстах', () {
      final all = [
        for (final c in [...kBarEncyclopedia, ...kBarMixology]) ...[c.title, c.lead, ...c.points],
        for (final g in kGlassAtlas) g.use,
        for (final t in kToolAtlas) t.use,
      ].join(' ').toLowerCase();
      expect(all.contains('кальян'), isFalse);
      expect(all.contains('табак'), isFalse);
    });
  });

  group('экзамен', () {
    test('порог — 80 %', () {
      expect(BarExam.passMark(10), 8);
      expect(BarExam.passMark(5), 4);
    });

    for (var seed = 0; seed < 40; seed++) {
      test('набор $seed: 10 разных вопросов, верный ответ на месте', () {
        final qs = BarExam.build(count: 10, random: Random(seed));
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

    test('верный ответ не всегда первый', () {
      final firsts = [for (var s = 0; s < 20; s++) ...BarExam.build(random: Random(s)).map((q) => q.answer)];
      expect(firsts.toSet().length, greaterThan(1));
    });

    test('вопрос о бокале: правильный — бокал коктейля', () {
      for (var s = 0; s < 30; s++) {
        for (final q in BarExam.build(random: Random(s))) {
          final m = RegExp(r'^В каком бокале подают «(.+)»\?$').firstMatch(q.text);
          if (m == null) continue;
          final c = kCocktails.firstWhere((c) => c.name == m.group(1));
          expect(q.options[q.answer], c.glass.label);
        }
      }
    });
  });

  group('экран', () {
    setUpAll(() async {
      final l = FontLoader('Onest');
      for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
        l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
      }
      await l.load();
    });

    final shelf = [
      BarItem(id: BarShelf.idOf('gin', 'Джин'), name: 'Джин', kind: 'gin', inStock: true),
      BarItem(id: BarShelf.idOf('tonic', 'Тоник'), name: 'Тоник', kind: 'tonic', inStock: true),
    ];

    Widget app(double scale) => MaterialApp(
          theme: ThemeData(fontFamily: 'Onest'),
          home: MediaQuery(
            data: MediaQueryData(size: const Size(360, 760), textScaler: TextScaler.linear(scale)),
            child: BarShelfScreen(debugShelf: shelf, initialTab: BarShelfScreen.trainingTab),
          ),
        );

    Finder list(String k) => find.descendant(of: find.byKey(Key(k)), matching: find.byType(Scrollable)).first;

    testWidgets('рисунки бокалов и инструментов рисуются', (t) async {
      await t.pumpWidget(MaterialApp(
        home: Wrap(children: [
          for (final g in BarGlass.values) GlassPicture(glass: g, color: Colors.brown),
          for (final x in BarTool.values) ToolPicture(tool: x, color: Colors.black),
        ]),
      ));
      expect(t.takeException(), isNull);
      expect(find.byType(GlassPicture), findsNWidgets(BarGlass.values.length));
    });

    for (final scale in [1.0, 1.6]) {
      testWidgets('обучение: все разделы, шрифт ×$scale', (t) async {
        await t.binding.setSurfaceSize(const Size(360, 760));
        addTearDown(() => t.binding.setSurfaceSize(null));
        await t.pumpWidget(app(scale));
        await t.pumpAndSettle();

        // Напитки: открыть главу.
        await t.tap(find.byKey(const Key('bar-ch-gin')));
        await t.pumpAndSettle();
        expect(find.textContaining('Лондонский сухой'), findsOneWidget);

        // Смешивание: методы.
        await t.scrollUntilVisible(find.byKey(const Key('bar-study-mixing')), 80, scrollable: list('bar-study-parts'));
        await t.tap(find.byKey(const Key('bar-study-mixing')));
        await t.pumpAndSettle();
        expect(find.text('Методы приготовления'), findsOneWidget);

        // Бокалы: последний бокал и рецепт по нажатию.
        await t.scrollUntilVisible(find.byKey(const Key('bar-study-glasses')), 80, scrollable: list('bar-study-parts'));
        await t.tap(find.byKey(const Key('bar-study-glasses')));
        await t.pumpAndSettle();
        await t.scrollUntilVisible(find.byKey(const Key('bar-glass-tiki')), 300, scrollable: list('bar-list-glasses'));
        await t.pumpAndSettle();

        // Инструменты.
        await t.scrollUntilVisible(find.byKey(const Key('bar-study-tools')), 80, scrollable: list('bar-study-parts'));
        await t.tap(find.byKey(const Key('bar-study-tools')));
        await t.pumpAndSettle();
        await t.scrollUntilVisible(find.byKey(const Key('bar-tool-pourer')), 300, scrollable: list('bar-list-tools'));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      });

      testWidgets('экзамен от начала до итога, шрифт ×$scale', (t) async {
        await t.binding.setSurfaceSize(const Size(360, 760));
        addTearDown(() => t.binding.setSurfaceSize(null));
        await t.pumpWidget(app(scale));
        await t.pumpAndSettle();
        await t.scrollUntilVisible(find.byKey(const Key('bar-study-exam')), 80, scrollable: list('bar-study-parts'));
        await t.tap(find.byKey(const Key('bar-study-exam')));
        await t.pumpAndSettle();
        await t.scrollUntilVisible(find.byKey(const Key('bar-exam-start')), 200, scrollable: list('bar-exam-intro'));
        await t.ensureVisible(find.byKey(const Key('bar-exam-start')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('bar-exam-start')));
        await t.pumpAndSettle();
        for (var i = 0; i < 10; i++) {
          expect(find.byKey(const Key('bar-exam-q')), findsOneWidget);
          await t.scrollUntilVisible(find.byKey(const Key('bar-exam-opt-0')), 150, scrollable: list('bar-exam'));
          await t.ensureVisible(find.byKey(const Key('bar-exam-opt-0')));
          await t.pumpAndSettle();
          await t.tap(find.byKey(const Key('bar-exam-opt-0')));
          await t.pumpAndSettle();
          await t.scrollUntilVisible(find.byKey(const Key('bar-exam-why')), 200, scrollable: list('bar-exam'));
          await t.ensureVisible(find.byKey(const Key('bar-exam-why')));
          await t.pumpAndSettle();
          await t.scrollUntilVisible(find.byKey(const Key('bar-exam-next')), 200, scrollable: list('bar-exam'));
          await t.ensureVisible(find.byKey(const Key('bar-exam-next')));
          await t.pumpAndSettle();
          await t.tap(find.byKey(const Key('bar-exam-next')));
          await t.pumpAndSettle();
        }
        expect(find.byKey(const Key('bar-exam-verdict')), findsOneWidget);
        await t.tap(find.byKey(const Key('bar-exam-again')));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('bar-exam-q')), findsOneWidget);
        expect(t.takeException(), isNull);
      });
    }
  });

  test('атлас по разделам: все бокалы и инструменты справочника, фото у каждого', () {
    final glasses = {
      for (final s in kGlassSections)
        for (final i in s.items)
          if (i.glass != null) i.glass!
    };
    expect(glasses, BarGlass.values.toSet());
    final tools = {
      for (final s in kToolSections)
        for (final i in s.items)
          if (i.tool != null) i.tool!
    };
    expect(tools, BarTool.values.toSet());
    final all = [
      for (final s in [...kGlassSections, ...kToolSections]) ...s.items
    ];
    expect(all.length, greaterThan(60));
    for (final i in all) {
      expect(File(i.path).existsSync(), isTrue, reason: i.path);
    }
    expect(all.map((i) => i.asset).toSet().length, all.length, reason: 'фото не повторяются');
  });
}
