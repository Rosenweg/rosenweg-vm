// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rosenweg_basis/rosenweg_basis.dart' show Zugangsquelle;
import 'package:rosenweg_vm/gateway/gateway.dart';
import 'package:rosenweg_vm/oberflaeche/telefon_seite.dart';
import 'package:rosenweg_vm/telefon/rfb.dart';
import 'package:rosenweg_vm/telefon/tasten.dart';

class _Zugang implements Zugangsquelle {
  _Zugang(this.tokens);
  final List<String> tokens;
  @override
  Future<String?> zugangsToken() async => tokens.first;
  @override
  void zugangUngueltig() {
    if (tokens.length > 1) tokens.removeAt(0);
  }
}

List<int> u16(int v) => [v >> 8 & 255, v & 255];
List<int> u32(int v) => [...u16(v >> 16 & 0xFFFF), ...u16(v & 0xFFFF)];

/// Begruessung bis ServerInit in einem Stueck (der Client liest der Reihe nach).
List<int> begruessung(int b, int h) =>
    [...ascii.encode('RFB 003.008\n'), 1, 1, ...u32(0), ...u16(b), ...u16(h), ...List.filled(16, 0), ...u32(1), 65];

List<int> rechteck(int x, int y, int b, int h, int art, List<int> d) =>
    [...u16(x), ...u16(y), ...u16(b), ...u16(h), ...u32(art & 0xFFFFFFFF), ...d];
List<int> update(List<List<int>> r) => [0, 0, ...u16(r.length), for (final e in r) ...e];

/// Was der Client schickt, bis das Bild steht: Version 12, Sicherheit 1,
/// geteilt 1, Pixelformat 20, Bildarten 4 + 4*4, erste Anforderung 10.
const vorspann = 12 + 1 + 1 + 20 + 20 + 10;

class Server {
  Server(this._s);
  final ServerSocket _s;
  final gesehen = <int>[];
  static Future<Server> starten(List<int> daten) async {
    final s = Server(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
    s._s.listen((c) {
      c.add(daten);
      c.listen(s.gesehen.addAll, onError: (_) {});
    });
    return s;
  }

  Future<Socket> verbinden() => Socket.connect(InternetAddress.loopbackIPv4, _s.port);
  Future<void> zu() => _s.close();
}

/// Laesst den Client laufen, bis [bilder] Bilder da sind.
Future<(Uint32List, int, int)> bildVon(List<int> daten, {int bilder = 1}) async {
  final s = await Server.starten(daten);
  addTearDown(s.zu);
  final fertig = Completer<(Uint32List, int, int)>();
  var n = 0;
  final c = RfbClient(await s.verbinden(), bild: (p, b, h) async {
    if (++n == bilder) fertig.complete((Uint32List.fromList(p), b, h));
  });
  addTearDown(c.schliessen);
  unawaited(c.laufen().catchError((Object e) {
    if (!fertig.isCompleted) fertig.completeError(e);
  }));
  return fertig.future.timeout(const Duration(seconds: 5));
}

int rgb(int r, int g, int b) => 0xFF000000 | b << 16 | g << 8 | r;

void main() {
  group('VNC', () {
    test('Raw, CopyRect (ueberlappend) und neue Groesse', () async {
      final zeilen = [for (var i = 0; i < 4; i++) ...[i, 0, 0, 0, i, 1, 0, 0]]; // 2 x 4
      final (p, b, h) = await bildVon([
        ...begruessung(2, 4),
        ...update([rechteck(0, 0, 2, 4, 0, zeilen)]),
        ...update([rechteck(0, 1, 2, 3, 1, [...u16(0), ...u16(0)])]),
      ], bilder: 2);
      expect((b, h), (2, 4));
      expect(p, [for (final i in [0, 0, 1, 2]) ...[rgb(i, 0, 0), rgb(i, 1, 0)]]);
      final (_, b2, h2) = await bildVon([...begruessung(2, 4), ...update([rechteck(0, 0, 5, 6, -223, [])])]);
      expect((b2, h2), (5, 6));
    });

    test('ZRLE: alle Kachelarten, ein zlib-Strom ueber zwei Rechtecke', () async {
      final z = RawZLibFilter.deflateFilter();
      List<int> packen(List<int> d) {
        z.process(d, 0, d.length);
        final aus = <int>[];
        for (var t = z.processed(flush: true); t != null; t = z.processed(flush: true)) {
          aus.addAll(t);
        }
        return [...u32(aus.length), ...aus];
      }

      const rot = [255, 0, 0], blau = [0, 0, 255], gruen = [0, 255, 0];
      final kacheln = <List<int>>[
        [0, ...rot, ...blau, ...gruen, ...rot], // roh
        [1, ...blau], // einfarbig
        [2, ...rot, ...blau, 0x40, 0x80], // Palette, 1 Bit je Pixel, Zeile auf Byte
        [128, ...rot, 2, ...gruen, 0], // Laeufe: 3 + 1
        [130, ...rot, ...blau, 0, 0x81, 2], // Palette mit Laeufen: 1 + 3
      ];
      final (p, _, _) = await bildVon([
        ...begruessung(10, 2),
        ...update([for (final (i, k) in kacheln.indexed) rechteck(i * 2, 0, 2, 2, 16, packen(k))]),
      ]);
      final r = rgb(255, 0, 0), bl = rgb(0, 0, 255), g = rgb(0, 255, 0);
      expect(p, [
        r, bl, bl, bl, r, bl, r, r, r, bl, //
        g, r, bl, bl, bl, r, r, g, bl, bl,
      ]);
    });

    test('kaputte Daten: Fehler statt Schreiben ausserhalb', () async {
      await expectLater(bildVon([...begruessung(4, 4), ...update([rechteck(3, 0, 2, 1, 0, List.filled(8, 0))])]),
          throwsA(isA<RfbFehler>()));
      await expectLater(bildVon(ascii.encode('HTTP/1.1 200')), throwsA(isA<RfbFehler>()));
      await expectLater(bildVon(begruessung(65535, 65535)), throwsA(isA<RfbFehler>()));
    });

    test('Keysyms: Zeichen der Belegung, Sondertasten, Strg', () {
      expect(keysym(LogicalKeyboardKey.keyZ, 'Z'), 0x5A);
      expect(keysym(LogicalKeyboardKey.semicolon, 'ö'), 0xF6);
      expect(keysym(LogicalKeyboardKey.keyE, '€'), 0x010020AC);
      expect(keysym(LogicalKeyboardKey.arrowUp, ''), 0xFF52);
      expect(keysym(LogicalKeyboardKey.keyA, '\x01'), 0x61);
      expect(keysym(LogicalKeyboardKey.altLeft, null), isNull);
    });
  });

  group('Gateway', () {
    late HttpServer server;
    late void Function(HttpRequest r) antwort;
    setUp(() async {
      // testWidgets (unten) sperrt sonst in der ganzen Datei echte HTTP-Anfragen.
      HttpOverrides.global = null;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) => antwort(r));
    });
    tearDown(() => server.close(force: true));
    Gateway gateway(List<String> t) => Gateway('http://127.0.0.1:${server.port}', _Zugang(t));
    void senden(HttpRequest r, int status, String text) {
      r.response
        ..statusCode = status
        ..write(text)
        ..close();
    }

    test('Stand; alter Gateway (404 als Text) und Stoerung sind kein Fehler', () async {
      antwort = (r) => senden(r, 200, '{"name":"Test-Telefon","laeuft":true}');
      final t = await gateway(['a']).telefon();
      expect((t!.name, t.laeuft), ('Test-Telefon', true));
      antwort = (r) => senden(r, 404, '404 page not found');
      expect(await gateway(['a']).telefon(), isNull);
      antwort = (r) => senden(r, 502, 'kaputt');
      expect(await gateway(['a']).telefon(), isNull);
    });

    test('Bildschirm: abgelaufenes Token einmal erneuern, dann 101', () async {
      antwort = (r) async {
        if (r.headers.value('authorization') != 'Bearer neu') return senden(r, 401, '{"error":"Anmeldung abgelaufen"}');
        expect(r.headers.value('upgrade'), 'rfb');
        r.response
          ..statusCode = 101
          ..headers.set('Connection', 'Upgrade')
          ..headers.set('Upgrade', 'rfb');
        final s = await r.response.detachSocket();
        s.add(ascii.encode('RFB 003.008\n'));
      };
      final s = await gateway(['alt', 'neu']).telefonBildschirm();
      expect(ascii.decode(await s.first), 'RFB 003.008\n');
      s.destroy();
      await expectLater(gateway(['alt']).telefonBildschirm(),
          throwsA(isA<GatewayFehler>().having((e) => e.status, 'status', 401)));
    });

    test('Bildschirm: Satz des Gateways kommt durch', () async {
      antwort = (r) => senden(r, 502, '{"error":"Das Test-Telefon antwortet nicht."}');
      await expectLater(gateway(['a']).telefonBildschirm(),
          throwsA(isA<GatewayFehler>().having((e) => e.text, 'text', 'Das Test-Telefon antwortet nicht.')));
    });
  });

  testWidgets('Seite: Tippen trifft die richtige Stelle, Taste geht ab und auf', (t) async {
    t.view.physicalSize = const Size(400, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final s = (await t.runAsync(() => Server.starten([
          ...begruessung(72, 160),
          ...update([rechteck(0, 0, 72, 160, 0, List.filled(72 * 160 * 4, 200))]),
        ])))!;
    final schirm = find.byKey(const ValueKey('telefon-schirm'));
    Future<void> warten(bool Function() da) => t.runAsync(() async {
          for (var i = 0; i < 200 && !da(); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await t.pump();
          }
        });
    await t.pumpWidget(MaterialApp(home: TelefonSeite(name: 'Test-Telefon', oeffnen: s.verbinden)));
    await warten(() => schirm.evaluate().isNotEmpty && s.gesehen.length >= vorspann + 10);
    final g = t.getRect(schirm);
    expect(g.width / g.height, closeTo(72 / 160, 0.01));

    final anfang = s.gesehen.length;
    await t.tapAt(g.topLeft + Offset(g.width * 0.5, g.height * 0.25), kind: PointerDeviceKind.touch);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await warten(() => s.gesehen.length >= anfang + 6 + 6 + 8 + 8);
    expect(s.gesehen.sublist(anfang), [
      5, 1, ...u16(36), ...u16(40), 5, 0, ...u16(36), ...u16(40), //
      4, 1, 0, 0, ...u32(0xFF1B), 4, 0, 0, 0, ...u32(0xFF1B),
    ]);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(s.zu);
  });

  testWidgets('Seite: Fehler als Satz mit "Neu verbinden"', (t) async {
    await t.pumpWidget(MaterialApp(
        home: TelefonSeite(name: 'Test-Telefon', oeffnen: () async => throw GatewayFehler(502, 'Antwortet nicht.'))));
    await t.pump();
    expect(find.text('Antwortet nicht.'), findsOneWidget);
    expect(find.text('Neu verbinden'), findsOneWidget);
  });
}
