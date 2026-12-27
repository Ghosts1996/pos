import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/app_db.dart';
import '../services/web/web_host.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';

/// Обёртка всех экранов веб-кассы (айфон, айпад):
///  • тёмная полоса под часами — они там всегда белые, на светлой теме их не
///    было бы видно;
///  • строка «Вышла новая версия»;
///  • «Касса открыта на другом устройстве»: один вход — один телефон.
/// На Android и Windows не добавляет ничего.
class WebKassaFrame extends StatelessWidget {
  const WebKassaFrame({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!kIsWeb) return child;
    final engine = AppDb.engine;
    final mq = MediaQuery.of(context);
    return ColoredBox(
      color: const Color(0xFF0B0705),
      child: Column(children: [
        SizedBox(height: mq.padding.top, width: double.infinity),
        ValueListenableBuilder<bool>(
          valueListenable: WebHost.updateReady,
          builder: (context, on, _) => on ? const WebUpdateStrip() : const SizedBox(width: double.infinity),
        ),
        Expanded(
          child: MediaQuery(
            data: mq.removePadding(removeTop: true).removeViewPadding(removeTop: true),
            // Своя ветка для чтения с экрана: открытое окно прячет от него всё,
            // что нарисовано раньше, — и строку «Обновить» тоже.
            child: Semantics(container: true, child: engine == null
                ? child
                : ValueListenableBuilder<bool>(
                    valueListenable: engine.replaced,
                    child: child,
                    builder: (context, replaced, child) => Stack(children: [
                      child!,
                      if (replaced) Positioned.fill(child: WebReplacedScreen(onHere: engine.resumeHere)),
                    ]),
                  )),
          ),
        ),
      ]),
    );
  }
}

class WebUpdateStrip extends StatelessWidget {
  const WebUpdateStrip({super.key});

  /// Сначала всё — в память телефона, потом новая версия.
  static Future<void> update() async {
    await AppDb.engine?.flushToDisk().timeout(const Duration(seconds: 5), onTimeout: () {}).catchError((Object _) {});
    WebHost.applyUpdate();
  }

  @override
  Widget build(BuildContext context) => Material(
        color: Color.alphaBlend(AppColors.wash(AppColors.brass, 0.16), AppColors.background),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 6, 4),
          child: Row(children: [
            Expanded(
              child: Text('Вышла новая версия кассы. Данные сохранятся',
                  style: TextStyle(fontFamily: AppFonts.sans, color: AppColors.textPrimary, fontSize: 13, height: 1.25)),
            ),
            TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(88, 44), foregroundColor: AppColors.accent),
              onPressed: () => unawaited(update()),
              child: const Text('Обновить'),
            ),
          ]),
        ),
      );
}

/// Тем же входом кассу открыли на другом телефоне.
class WebReplacedScreen extends StatelessWidget {
  const WebReplacedScreen({super.key, required this.onHere});
  final VoidCallback onHere;

  @override
  Widget build(BuildContext context) => _WebNotice(
        icon: Icons.phonelink_lock_rounded,
        title: 'Касса открыта на другом устройстве',
        text: 'Эта же касса работает на втором телефоне. Одно место в тарифе — один телефон. '
            'Второму телефону нужно своё подключение: код приглашения — в кабинете, раздел «Устройства».',
        button: 'Работать здесь',
        onPressed: onHere,
      );
}

/// Касса уже открыта в другом окне этого же телефона или компьютера.
class WebSecondTabApp extends StatelessWidget {
  const WebSecondTabApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        home: const _WebNotice(
          icon: Icons.tab_unselected_rounded,
          title: 'Касса уже открыта',
          text: 'Она работает в другом окне. Закройте его и нажмите «Открыть здесь».',
          button: 'Открыть здесь',
          onPressed: WebHost.applyUpdate,
        ),
      );
}

class _WebNotice extends StatelessWidget {
  const _WebNotice({required this.icon, required this.title, required this.text, required this.button, required this.onPressed});
  final IconData icon;
  final String title, text, button;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: AppColors.background,
          body: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(icon, size: 52, color: AppColors.brass),
                  const SizedBox(height: 16),
                  Text(title, textAlign: TextAlign.center, style: AppFonts.display(26)),
                  const SizedBox(height: 12),
                  Text(text, textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted, fontSize: 15, height: 1.4)),
                  const SizedBox(height: 24),
                  SizedBox(width: double.infinity, height: 52, child: FilledButton(onPressed: onPressed, child: Text(button))),
                ]),
              ),
            ),
          ),
        ),
      );
}
