// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Kleiner VNC-Client (RFB 3.8, RFC 6143) fuer das Test-Telefon.
///
/// Bewusst nur, was dort gebraucht wird: ohne VNC-Passwort (die Anmeldung
/// macht der vm-gateway, der Weg dorthin ist der Tunnel), Bild als ZRLE
/// (komprimiert, auch unterwegs brauchbar), CopyRect und Raw, dazu Zeiger und
/// Tasten. Kein Ton, keine Zwischenablage.
class RfbClient {
  RfbClient(this._socket, {required this.bild});

  final Socket _socket;

  /// Nach jeder Aenderung; Pixel als RGBA (Bytefolge). Erst wenn der Aufruf
  /// fertig ist, holt der Client das naechste Bild: so staut sich nichts.
  final Future<void> Function(Uint32List pixel, int breite, int hoehe) bild;

  late final _Leser _leser = _Leser(_socket);
  final _zlib = RawZLibFilter.inflateFilter();

  int breite = 0, hoehe = 0;
  Uint32List _pixel = Uint32List(0);
  bool _zu = false, _bereit = false;

  static const _raw = 0, _copyRect = 1, _zrle = 16, _neueGroesse = -223;

  /// Laeuft, bis die Verbindung endet. Eigenes [schliessen] endet still,
  /// alles andere mit einem Fehler.
  Future<void> laufen() async {
    try {
      await _begruessen();
      _bereit = true;
      _anfordern(ganz: true);
      while (!_zu) {
        await _nachricht();
      }
    } catch (_) {
      if (!_zu) rethrow;
    } finally {
      schliessen();
    }
  }

  void schliessen() {
    if (_zu) return;
    _zu = true;
    _bereit = false;
    _socket.destroy();
    unawaited(_leser.schliessen());
  }

  void _senden(List<int> b) {
    if (!_zu) _socket.add(b);
  }

  Future<void> _begruessen() async {
    final gruss = ascii.decode(await _leser.lesen(12), allowInvalid: true);
    final v = RegExp(r'^RFB (\d{3})\.(\d{3})\n$').firstMatch(gruss);
    if (v == null) throw RfbFehler('keine VNC-Begruessung');
    if (int.parse(v[1]!) * 1000 + int.parse(v[2]!) < 3008) throw RfbFehler('VNC-Version zu alt: ${gruss.trim()}');
    _senden(ascii.encode('RFB 003.008\n'));
    final anzahl = await _leser.u8();
    if (anzahl == 0) throw RfbFehler(await _text());
    if (!(await _leser.lesen(anzahl)).contains(1)) throw RfbFehler('VNC verlangt ein Passwort');
    _senden(const [1]);
    if (await _leser.u32() != 0) throw RfbFehler(await _text());
    _senden(const [1]); // geteilt: andere Zuschauer bleiben verbunden
    final b = await _leser.u16(), h = await _leser.u16();
    await _leser.lesen(16); // Pixelformat des Servers; wir geben unseres vor
    await _text(); // Name
    _groesse(b, h);
    // 32 Bit, Tiefe 24, little endian, je 255, Rot 0 / Gruen 8 / Blau 16:
    // im Speicher R, G, B, X - genau die Bytefolge fuer rgba8888.
    _senden(const [0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 0, 8, 16, 0, 0, 0]);
    final arten = [_zrle, _copyRect, _raw, _neueGroesse];
    final d = ByteData(4 + arten.length * 4)
      ..setUint8(0, 2)
      ..setUint16(2, arten.length);
    for (final (i, a) in arten.indexed) {
      d.setInt32(4 + i * 4, a);
    }
    _senden(d.buffer.asUint8List());
  }

  Future<String> _text() async {
    final n = await _leser.u32();
    if (n > 65536) throw RfbFehler('Text zu lang');
    return utf8.decode(await _leser.lesen(n), allowMalformed: true);
  }

  void _groesse(int b, int h) {
    if (b == 0 || h == 0 || b * h > 16 * 1024 * 1024) throw RfbFehler('ungueltige Bildgroesse $b x $h');
    breite = b;
    hoehe = h;
    _pixel = Uint32List(b * h)..fillRange(0, b * h, 0xFF000000);
  }

  void _anfordern({required bool ganz}) {
    final d = ByteData(10)
      ..setUint8(0, 3)
      ..setUint8(1, ganz ? 0 : 1)
      ..setUint16(6, breite)
      ..setUint16(8, hoehe);
    _senden(d.buffer.asUint8List());
  }

  Future<void> _nachricht() async {
    switch (await _leser.u8()) {
      case 0:
        await _leser.lesen(1);
        final n = await _leser.u16();
        var ganz = false;
        for (var i = 0; i < n; i++) {
          if (await _rechteck()) ganz = true;
        }
        await bild(_pixel, breite, hoehe);
        _anfordern(ganz: ganz);
      case 1: // Farbtabelle: bei 32 Bit ohne Bedeutung
        await _leser.lesen(3);
        await _leser.lesen(await _leser.u16() * 6);
      case 2: // Klingel
        break;
      case 3: // Zwischenablage des Servers: nicht uebernommen
        await _leser.lesen(3);
        final n = await _leser.u32();
        if (n > 16 * 1024 * 1024) throw RfbFehler('Zwischenablage zu gross');
        await _leser.lesen(n);
      case final t:
        throw RfbFehler('unbekannte VNC-Nachricht $t');
    }
  }

  /// true = neue Groesse, das ganze Bild neu holen.
  Future<bool> _rechteck() async {
    final k = ByteData.sublistView(await _leser.lesen(12));
    final x = k.getUint16(0), y = k.getUint16(2), b = k.getUint16(4), h = k.getUint16(6), art = k.getInt32(8);
    if (art == _neueGroesse) {
      _groesse(b, h);
      return true;
    }
    if (x + b > breite || y + h > hoehe) throw RfbFehler('Rechteck ausserhalb des Bildes');
    switch (art) {
      case _raw:
        final d = await _leser.lesen(b * h * 4);
        for (var i = 0; i < b * h; i++) {
          _pixel[(y + i ~/ b) * breite + x + i % b] = _farbe(d, i * 4);
        }
      case _copyRect:
        final vx = await _leser.u16(), vy = await _leser.u16();
        if (vx + b > breite || vy + h > hoehe) throw RfbFehler('Kopie ausserhalb des Bildes');
        // Ueberlappung: nach unten kopieren heisst unten anfangen. Innerhalb
        // einer Zeile erledigt setRange die Ueberlappung selbst.
        for (var i = 0; i < h; i++) {
          final z = vy < y ? h - 1 - i : i;
          final nach = (y + z) * breite + x;
          _pixel.setRange(nach, nach + b, _pixel, (vy + z) * breite + vx);
        }
      case _zrle:
        final n = await _leser.u32();
        if (n > 64 * 1024 * 1024) throw RfbFehler('Bilddaten zu gross');
        _zrleLesen(_auspacken(await _leser.lesen(n), b * h * 5 + 4096), x, y, b, h);
      default:
        throw RfbFehler('unbekannte Bildart $art');
    }
    return false;
  }

  /// Ein zlib-Strom ueber die ganze Verbindung; je Rechteck ein Stueck davon.
  Uint8List _auspacken(Uint8List d, int hoechstens) {
    _zlib.process(d, 0, d.length);
    final aus = BytesBuilder(copy: false);
    for (var t = _zlib.processed(flush: false); t != null; t = _zlib.processed(flush: false)) {
      aus.add(t);
      if (aus.length > hoechstens) throw RfbFehler('Bilddaten zu gross');
    }
    return aus.takeBytes();
  }

  static int _farbe(Uint8List d, int i) => 0xFF000000 | d[i + 2] << 16 | d[i + 1] << 8 | d[i];

  void _zrleLesen(Uint8List d, int x0, int y0, int b, int h) {
    var p = 0;
    int farbe() {
      final f = _farbe(d, p);
      p += 3;
      return f;
    }

    int laenge() {
      var l = 1, s = 255;
      while (s == 255) {
        s = d[p++];
        l += s;
      }
      return l;
    }

    for (var ky = y0; ky < y0 + h; ky += 64) {
      final kh = (y0 + h - ky).clamp(0, 64);
      for (var kx = x0; kx < x0 + b; kx += 64) {
        final kb = (x0 + b - kx).clamp(0, 64);
        final menge = kb * kh;
        // Schreibt n Pixel ab Stelle i der Kachel; mehr als die Kachel ist ein Fehler.
        void fuellen(int i, int n, int f) {
          if (i + n > menge) throw RfbFehler('Bilddaten fehlerhaft');
          while (n > 0) {
            final spalte = i % kb;
            final stueck = n < kb - spalte ? n : kb - spalte;
            final a = (ky + i ~/ kb) * breite + kx + spalte;
            _pixel.fillRange(a, a + stueck, f);
            i += stueck;
            n -= stueck;
          }
        }

        final art = d[p++];
        if (art == 0) {
          for (var i = 0; i < menge; i++) {
            _pixel[(ky + i ~/ kb) * breite + kx + i % kb] = farbe();
          }
        } else if (art == 1) {
          fuellen(0, menge, farbe());
        } else if (art <= 16) {
          final palette = [for (var i = 0; i < art; i++) farbe()];
          final bits = art == 2 ? 1 : (art <= 4 ? 2 : 4);
          for (var z = 0; z < kh; z++) {
            for (var s = 0; s < kb; s++) {
              final bit = s * bits;
              final n = d[p + (bit >> 3)] >> (8 - bits - (bit & 7)) & ((1 << bits) - 1);
              _pixel[(ky + z) * breite + kx + s] = palette[n];
            }
            p += (kb * bits + 7) >> 3;
          }
        } else if (art == 128) {
          for (var i = 0; i < menge;) {
            final f = farbe(), n = laenge();
            fuellen(i, n, f);
            i += n;
          }
        } else if (art >= 130) {
          final palette = [for (var i = 0; i < art - 128; i++) farbe()];
          for (var i = 0; i < menge;) {
            final k = d[p++];
            final n = k >= 128 ? laenge() : 1;
            fuellen(i, n, palette[k & 127]);
            i += n;
          }
        } else {
          throw RfbFehler('unbekannte Kachelart $art');
        }
      }
    }
  }

  /// [tasten]: Bit 0 = Finger/linke Maustaste, Bit 3/4 = Rad hoch/runter.
  void zeiger(int x, int y, int tasten) {
    if (!_bereit) return;
    final d = ByteData(6)
      ..setUint8(0, 5)
      ..setUint8(1, tasten)
      ..setUint16(2, x.clamp(0, breite - 1))
      ..setUint16(4, y.clamp(0, hoehe - 1));
    _senden(d.buffer.asUint8List());
  }

  void taste(int keysym, {required bool gedrueckt}) {
    if (!_bereit) return;
    final d = ByteData(8)
      ..setUint8(0, 4)
      ..setUint8(1, gedrueckt ? 1 : 0)
      ..setUint32(4, keysym);
    _senden(d.buffer.asUint8List());
  }
}

class RfbFehler implements Exception {
  RfbFehler(this.text);
  final String text;
  @override
  String toString() => text;
}

/// Liest genaue Mengen aus dem Strom.
class _Leser {
  _Leser(Stream<Uint8List> s) : _it = StreamIterator(s);
  final StreamIterator<Uint8List> _it;
  Uint8List _rest = Uint8List(0);
  int _pos = 0;

  Future<Uint8List> lesen(int n) async {
    if (_rest.length - _pos >= n) {
      final a = Uint8List.sublistView(_rest, _pos, _pos + n);
      _pos += n;
      return a;
    }
    final aus = Uint8List(n);
    var da = 0;
    while (da < n) {
      if (_pos == _rest.length) {
        if (!await _it.moveNext()) throw RfbFehler('Verbindung beendet');
        _rest = _it.current;
        _pos = 0;
      }
      final m = (n - da) < (_rest.length - _pos) ? n - da : _rest.length - _pos;
      aus.setRange(da, da + m, _rest, _pos);
      da += m;
      _pos += m;
    }
    return aus;
  }

  Future<int> u8() async => (await lesen(1))[0];
  Future<int> u16() async => ByteData.sublistView(await lesen(2)).getUint16(0);
  Future<int> u32() async => ByteData.sublistView(await lesen(4)).getUint32(0);
  Future<void> schliessen() async => _it.cancel();
}
