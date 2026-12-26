import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Отправить текст в мессенджер (Android) или скопировать. true — открылось
/// окно «Поделиться», false — текст в буфере обмена.
Future<bool> shareText(String title, String text) async {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    try {
      await AndroidIntent(action: 'android.intent.action.SEND', type: 'text/plain', arguments: {'android.intent.extra.TEXT': text}).launchChooser(title);
      return true;
    } catch (_) {/* не открылось — скопируем */}
  }
  await Clipboard.setData(ClipboardData(text: text));
  return false;
}
