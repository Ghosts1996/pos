import 'package:flutter/services.dart';

/// Символ, который «напечатал» HID-сканер (USB или Bluetooth «пистолет» —
/// для системы это клавиатура). Берём по физической клавише и Shift, как
/// в английской раскладке: сканер шлёт коды клавиш, и при русской раскладке
/// `event.character` дал бы кириллицу («01ФЫ…» вместо «01AS…»).
///
/// GS (код 29, разделитель в кодах «Честного знака») сканеры шлют как
/// символ \u001D, Ctrl+] или F8 (зависит от настройки) — всё это GS.
/// Управляющие клавиши — null.
String? hidCharOf(KeyEvent event, {bool shift = false, bool ctrl = false}) {
  final c = event.character;
  if (c == '\u001D') return '\u001D';
  final p = event.physicalKey;
  if (ctrl && p == PhysicalKeyboardKey.bracketRight) return '\u001D';
  if (p == PhysicalKeyboardKey.f8) return '\u001D';
  final base = _base[p];
  if (base != null) return shift ? (_shifted[base] ?? base.toUpperCase()) : base;
  // Клавиши, которых нет в таблице (цифровой блок, экзотика), — как есть.
  if (c != null && c.isNotEmpty && c.codeUnitAt(0) >= 0x20 && c.trim().isNotEmpty) return c;
  return null;
}

final Map<PhysicalKeyboardKey, String> _base = {
  PhysicalKeyboardKey.keyA: 'a', PhysicalKeyboardKey.keyB: 'b', PhysicalKeyboardKey.keyC: 'c',
  PhysicalKeyboardKey.keyD: 'd', PhysicalKeyboardKey.keyE: 'e', PhysicalKeyboardKey.keyF: 'f',
  PhysicalKeyboardKey.keyG: 'g', PhysicalKeyboardKey.keyH: 'h', PhysicalKeyboardKey.keyI: 'i',
  PhysicalKeyboardKey.keyJ: 'j', PhysicalKeyboardKey.keyK: 'k', PhysicalKeyboardKey.keyL: 'l',
  PhysicalKeyboardKey.keyM: 'm', PhysicalKeyboardKey.keyN: 'n', PhysicalKeyboardKey.keyO: 'o',
  PhysicalKeyboardKey.keyP: 'p', PhysicalKeyboardKey.keyQ: 'q', PhysicalKeyboardKey.keyR: 'r',
  PhysicalKeyboardKey.keyS: 's', PhysicalKeyboardKey.keyT: 't', PhysicalKeyboardKey.keyU: 'u',
  PhysicalKeyboardKey.keyV: 'v', PhysicalKeyboardKey.keyW: 'w', PhysicalKeyboardKey.keyX: 'x',
  PhysicalKeyboardKey.keyY: 'y', PhysicalKeyboardKey.keyZ: 'z',
  PhysicalKeyboardKey.digit1: '1', PhysicalKeyboardKey.digit2: '2', PhysicalKeyboardKey.digit3: '3',
  PhysicalKeyboardKey.digit4: '4', PhysicalKeyboardKey.digit5: '5', PhysicalKeyboardKey.digit6: '6',
  PhysicalKeyboardKey.digit7: '7', PhysicalKeyboardKey.digit8: '8', PhysicalKeyboardKey.digit9: '9',
  PhysicalKeyboardKey.digit0: '0',
  PhysicalKeyboardKey.numpad1: '1', PhysicalKeyboardKey.numpad2: '2', PhysicalKeyboardKey.numpad3: '3',
  PhysicalKeyboardKey.numpad4: '4', PhysicalKeyboardKey.numpad5: '5', PhysicalKeyboardKey.numpad6: '6',
  PhysicalKeyboardKey.numpad7: '7', PhysicalKeyboardKey.numpad8: '8', PhysicalKeyboardKey.numpad9: '9',
  PhysicalKeyboardKey.numpad0: '0',
  PhysicalKeyboardKey.minus: '-', PhysicalKeyboardKey.equal: '=', PhysicalKeyboardKey.bracketLeft: '[',
  PhysicalKeyboardKey.bracketRight: ']', PhysicalKeyboardKey.backslash: '\\', PhysicalKeyboardKey.semicolon: ';',
  PhysicalKeyboardKey.quote: "'", PhysicalKeyboardKey.backquote: '`', PhysicalKeyboardKey.comma: ',',
  PhysicalKeyboardKey.period: '.', PhysicalKeyboardKey.slash: '/',
  PhysicalKeyboardKey.numpadDivide: '/', PhysicalKeyboardKey.numpadMultiply: '*',
  PhysicalKeyboardKey.numpadSubtract: '-', PhysicalKeyboardKey.numpadAdd: '+',
  PhysicalKeyboardKey.numpadDecimal: '.',
};

const Map<String, String> _shifted = {
  '1': '!', '2': '@', '3': '#', '4': r'$', '5': '%', '6': '^', '7': '&', '8': '*', '9': '(', '0': ')',
  '-': '_', '=': '+', '[': '{', ']': '}', '\\': '|', ';': ':', "'": '"', '`': '~', ',': '<', '.': '>', '/': '?',
};

/// Код, набранный в поле при русской раскладке (сканер в поле ввода):
/// кириллица с клавиш ЙЦУКЕН → латиница с тех же клавиш. Цифры не трогает.
String latinFromRuLayout(String v) {
  const ru = 'йцукенгшщзхъфывапролджэячсмитьбюЙЦУКЕНГШЩЗХЪФЫВАПРОЛДЖЭЯЧСМИТЬБЮ';
  const en = "qwertyuiop[]asdfghjkl;'zxcvbnm,.QWERTYUIOP{}ASDFGHJKL:\"ZXCVBNM<>";
  final b = StringBuffer();
  for (final r in v.runes) {
    final ch = String.fromCharCode(r);
    final i = ru.indexOf(ch);
    b.write(i >= 0 ? en[i] : ch);
  }
  return b.toString();
}
