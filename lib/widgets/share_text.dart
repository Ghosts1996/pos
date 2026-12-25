import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Отправить текст: на Android — окно «Поделиться», иначе — в буфер обмена.
Future<void> shareText(BuildContext context, String text, {String title = 'Отправить'}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    try {
      await AndroidIntent(
        action: 'android.intent.action.SEND',
        type: 'text/plain',
        arguments: {'android.intent.extra.TEXT': text},
      ).launchChooser(title);
      return;
    } catch (_) {}
  }
  await Clipboard.setData(ClipboardData(text: text));
  messenger?.showSnackBar(const SnackBar(content: Text('Скопировано — вставьте в сообщение')));
}
