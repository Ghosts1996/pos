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
  external JSPromise<JSBoolean> takeOver();
  external void onUpdate(JSFunction done);
  external JSPromise<JSAny?> checkUpdate();
  external void applyUpdate();
}

String device() => _zalHost?.device ?? '';

Future<bool> takeOver() async => (await _zalHost?.takeOver().toDart)?.toDart ?? true;

void onUpdate(void Function() done) => _zalHost?.onUpdate(done.toJS);

Future<void> checkUpdate() async => _zalHost?.checkUpdate().toDart;

void applyUpdate() => _zalHost != null ? _zalHost!.applyUpdate() : web.window.location.reload();
