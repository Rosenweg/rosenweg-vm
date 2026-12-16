// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:rosenweg_basis/rosenweg_basis.dart' show FehlerDetails;

import '../app_zustand.dart';
import '../protokoll.dart';
import '../telefon/rfb.dart';
import '../telefon/tasten.dart';

/// Der Schirm des geteilten Test-Telefons (VNC durch den vm-gateway).
/// Finger und linke Maustaste tippen und wischen, das Mausrad scrollt, die
/// Tastatur des Rechners schreibt; Esc ist "Zurueck".
class TelefonSeite extends StatefulWidget {
  const TelefonSeite({super.key, required this.name, required this.oeffnen});
  final String name;

  /// Offene VNC-Verbindung (Gateway.telefonBildschirm).
  final Future<Socket> Function() oeffnen;

  @override
  State<TelefonSeite> createState() => _TelefonSeiteState();
}

class _TelefonSeiteState extends State<TelefonSeite> {
  RfbClient? _rfb;
  ui.Image? _bild;

  /// Zaehlt jede Verbindung; eine alte, die noch endet, aendert nichts mehr.
  int _nr = 0;
  bool _verbindet = true;
  String? _meldung, _details;

  int? _finger;
  Offset _letzte = Offset.zero;
  double _rad = 0;
  final _gedrueckt = <PhysicalKeyboardKey, int>{};

  @override
  void initState() {
    super.initState();
    unawaited(_verbinden());
  }

  Future<void> _verbinden() async {
    final nr = ++_nr;
    _rfb?.schliessen();
    _rfb = null;
    _finger = null;
    _gedrueckt.clear();
    setState(() {
      _verbindet = true;
      _meldung = _details = null;
    });
    String? text, details;
    try {
      final s = await widget.oeffnen();
      if (!mounted || nr != _nr) {
        s.destroy();
        return;
      }
      final c = _rfb = RfbClient(s, bild: (p, b, h) => _zeigen(nr, p, b, h));
      await c.laufen();
      text = 'Die Verbindung wurde beendet.';
    } on RfbFehler catch (e) {
      (text, details) = ('Die Verbindung zum Test-Telefon ist abgebrochen.', e.text);
    } catch (e) {
      final f = vmFehler(e);
      (text, details) = (f.text, f.details);
    }
    if (!mounted || nr != _nr) return;
    Protokoll.schreiben('Test-Telefon: getrennt — $text${details == null ? '' : ' ($details)'}');
    setState(() {
      _verbindet = false;
      _meldung = text;
      _details = details;
    });
  }

  Future<void> _zeigen(int nr, Uint32List pixel, int b, int h) async {
    final fertig = Completer<ui.Image>();
    ui.decodeImageFromPixels(pixel.buffer.asUint8List(), b, h, ui.PixelFormat.rgba8888, fertig.complete);
    final neu = await fertig.future;
    if (!mounted || nr != _nr) {
      neu.dispose();
      return;
    }
    if (_verbindet) Protokoll.schreiben('Test-Telefon: verbunden ($b x $h)');
    final alt = _bild;
    setState(() {
      _bild = neu;
      _verbindet = false;
    });
    alt?.dispose();
  }

  void _zeiger(Offset o, Size flaeche, int tasten) {
    final c = _rfb;
    if (c == null || c.breite == 0) return;
    _letzte = o;
    c.zeiger((o.dx / flaeche.width * c.breite).floor(), (o.dy / flaeche.height * c.hoehe).floor(), tasten);
  }

  /// Rad und Trackpad: je 40 Punkte ein Schritt (VNC kennt nur Schritte).
  void _rollen(Offset o, Size flaeche, double dy) {
    if (_finger != null) return;
    _rad += dy;
    while (_rad.abs() >= 40) {
      _zeiger(o, flaeche, _rad < 0 ? 8 : 16);
      _zeiger(o, flaeche, 0);
      _rad -= 40 * _rad.sign;
    }
  }

  KeyEventResult _taste(FocusNode _, KeyEvent e) {
    if (e is KeyUpEvent) {
      final k = _gedrueckt.remove(e.physicalKey);
      if (k == null) return KeyEventResult.ignored;
      _rfb?.taste(k, gedrueckt: false);
      return KeyEventResult.handled;
    }
    // Cmd/Windows-Kombinationen gehoeren dem eigenen Rechner.
    if (HardwareKeyboard.instance.isMetaPressed) return KeyEventResult.ignored;
    final k = _gedrueckt[e.physicalKey] ?? keysym(e.logicalKey, e.character);
    if (k == null) return KeyEventResult.ignored;
    _gedrueckt[e.physicalKey] = k;
    _rfb?.taste(k, gedrueckt: true);
    return KeyEventResult.handled;
  }

  /// Fokus weg: nichts bleibt am Telefon gedrueckt.
  void _tastenLoslassen() {
    for (final k in _gedrueckt.values) {
      _rfb?.taste(k, gedrueckt: false);
    }
    _gedrueckt.clear();
  }

  @override
  void dispose() {
    _nr++;
    _tastenLoslassen();
    _rfb?.schliessen();
    _bild?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bild = _bild;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 44,
        title: Tooltip(message: widget.name, child: Text(widget.name)),
        actions: [IconButton(tooltip: 'Neu verbinden', icon: const Icon(Icons.refresh), onPressed: _verbinden)],
      ),
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(children: [
          if (bild != null)
            Center(
              child: AspectRatio(
                aspectRatio: bild.width / bild.height,
                child: Focus(
                  autofocus: true,
                  onKeyEvent: _taste,
                  onFocusChange: (an) => an ? null : _tastenLoslassen(),
                  child: LayoutBuilder(builder: (context, c) => _flaeche(bild, c.biggest)),
                ),
              ),
            ),
          if (_verbindet || _meldung != null) Positioned.fill(child: _karte()),
        ]),
      ),
    );
  }

  Widget _flaeche(ui.Image bild, Size g) => Listener(
        key: const ValueKey('telefon-schirm'),
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          if (_finger != null || e.buttons & kPrimaryButton == 0) return;
          _finger = e.pointer;
          _zeiger(e.localPosition, g, 1);
        },
        onPointerMove: (e) {
          if (e.pointer == _finger) _zeiger(e.localPosition, g, 1);
        },
        onPointerUp: (e) => _hoch(e, e.localPosition, g),
        onPointerCancel: (e) => _hoch(e, _letzte, g),
        onPointerSignal: (e) {
          if (e is PointerScrollEvent) _rollen(e.localPosition, g, e.scrollDelta.dy);
        },
        onPointerPanZoomUpdate: (e) => _rollen(e.localPosition, g, -e.localPanDelta.dy),
        child: RawImage(image: bild, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
      );

  void _hoch(PointerEvent e, Offset o, Size g) {
    if (e.pointer != _finger) return;
    _finger = null;
    _zeiger(o, g, 0);
  }

  Widget _karte() => ColoredBox(
        color: Colors.black54,
        child: Center(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                if (_verbindet) ...[
                  const CircularProgressIndicator(),
                  const SizedBox(height: 16),
                  const Text('Test-Telefon wird geöffnet …'),
                ] else ...[
                  Text(_meldung!, textAlign: TextAlign.center),
                  if (_details != null)
                    ConstrainedBox(constraints: const BoxConstraints(maxWidth: 420), child: FehlerDetails(_details!)),
                  const SizedBox(height: 16),
                  FilledButton(onPressed: _verbinden, child: const Text('Neu verbinden')),
                ],
              ]),
            ),
          ),
        ),
      );
}
