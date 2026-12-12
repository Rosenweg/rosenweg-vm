// SPDX-License-Identifier: GPL-3.0-or-later
import 'package:flutter/services.dart';

final _sonder = <LogicalKeyboardKey, int>{
  LogicalKeyboardKey.backspace: 0xFF08,
  LogicalKeyboardKey.tab: 0xFF09,
  LogicalKeyboardKey.enter: 0xFF0D,
  LogicalKeyboardKey.numpadEnter: 0xFF0D,
  LogicalKeyboardKey.escape: 0xFF1B, // am Telefon: Zurueck
  LogicalKeyboardKey.delete: 0xFFFF,
  LogicalKeyboardKey.home: 0xFF50,
  LogicalKeyboardKey.arrowLeft: 0xFF51,
  LogicalKeyboardKey.arrowUp: 0xFF52,
  LogicalKeyboardKey.arrowRight: 0xFF53,
  LogicalKeyboardKey.arrowDown: 0xFF54,
  LogicalKeyboardKey.pageUp: 0xFF55,
  LogicalKeyboardKey.pageDown: 0xFF56,
  LogicalKeyboardKey.end: 0xFF57,
  LogicalKeyboardKey.shiftLeft: 0xFFE1,
  LogicalKeyboardKey.shiftRight: 0xFFE2,
  LogicalKeyboardKey.controlLeft: 0xFFE3,
  LogicalKeyboardKey.controlRight: 0xFFE4,
};

/// X11-Keysym fuer VNC: Sondertasten fest, sonst das getippte Zeichen (so
/// stimmt es mit jeder Tastaturbelegung). null = nichts senden.
int? keysym(LogicalKeyboardKey taste, String? zeichen) {
  final s = _sonder[taste];
  if (s != null) return s;
  var c = zeichen != null && zeichen.runes.length == 1 ? zeichen.runes.first : 0;
  // Mit Strg kommt ein Steuerzeichen oder gar keines: dann die Taste selbst.
  if (c < 0x20 || c == 0x7F) c = taste.keyId;
  if ((c >= 0x20 && c < 0x7F) || (c >= 0xA0 && c <= 0xFF)) return c;
  if (c > 0xFF && c <= 0x10FFFF && !(c >= 0xE000 && c <= 0xF8FF)) return 0x01000000 | c;
  return null;
}
