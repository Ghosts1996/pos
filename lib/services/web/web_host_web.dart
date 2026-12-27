import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Функции страницы — web/boot.js.
@JS('zalHost')
external _Host? get _zalHost;

@JS()
@staticInterop
class _Host {}

extension on _Host {
  external String get device;
  external String? get venue;
  external JSPromise<JSBoolean> takeOver();
  external void onUpdate(JSFunction done);
  external JSPromise<JSAny?> checkUpdate();
  external void applyUpdate();
  external void beep(bool urgent);
  external JSPromise<JSAny?> saveFile(String name, String text, String type);
}

String device() => _zalHost?.device ?? '';

String venue() => _zalHost?.venue ?? '';

Future<bool> takeOver() async => (await _zalHost?.takeOver().toDart)?.toDart ?? true;

void onUpdate(void Function() done) => _zalHost?.onUpdate(done.toJS);

Future<void> checkUpdate() async => _zalHost?.checkUpdate().toDart;

void beep(bool urgent) => _zalHost?.beep(urgent);

Future<void> saveFile(String name, String text, String type) async => _zalHost?.saveFile(name, text, type).toDart;

void applyUpdate() => _zalHost != null ? _zalHost!.applyUpdate() : web.window.location.reload();
