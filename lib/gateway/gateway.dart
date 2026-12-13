// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:convert';
import 'dart:io';

import 'package:rosenweg_basis/rosenweg_basis.dart' show Zugangsquelle;

import '../netz/json_anfrage.dart';
import '../protokoll.dart';

/// Ein Computer (virtuelle Maschine) so, wie die Oberflaeche ihn braucht.
/// Keine Proxmox-Begriffe nach aussen.
class Computer {
  Computer({required this.vmid, required this.name, required this.laeuft, this.darfOeffnen = true, this.darfEinschalten = false});
  final int vmid;
  final String name;
  final bool laeuft;
  final bool darfOeffnen;
  final bool darfEinschalten;
}

/// Das geteilte Test-Telefon (Android) des Hauses. Kein Computer in Proxmox:
/// eigener Weg im Gateway (telefon.go), Anzeige ueber VNC statt SPICE.
class Telefon {
  Telefon({required this.name, required this.laeuft});
  final String name;
  final bool laeuft;
}

/// Die Schnittstelle des vm-gateway, erreichbar nur durch den Tunnel
/// (lokale Weiterleitung auf 127.0.0.1). Jede Anfrage traegt das
/// Token der Anmeldung (Authentik oder rw_app_ von Karte/QR/Handy); der
/// Gateway prueft es und fragt Proxmox, was diese Person darf. Darum gibt es
/// in der App keine zweite Anmeldung.
class Gateway {
  Gateway(this.basis, this._zugang);

  /// z. B. http://127.0.0.1:53122 (Weiterleitung zu 10.243.43.1:80)
  final String basis;
  final Zugangsquelle _zugang;

  Future<dynamic> _ruf(String methode, String pfad) async {
    var token = await _zugang.zugangsToken();
    if (token == null) throw GatewayFehler(401, 'Bitte neu anmelden');
    Future<({int status, Object? json})> einmal(String t) => jsonAnfrage('Gateway $methode $pfad', (c) async {
          final r = await c.openUrl(methode, Uri.parse('$basis$pfad'));
          r.headers.set(HttpHeaders.authorizationHeader, 'Bearer $t');
          return r.close();
        });
    var a = await einmal(token);
    if (a.status == 401) {
      // Karten-Zugang lebt 15 Minuten: einmal erneuern, dann ehrlich melden.
      _zugang.zugangUngueltig();
      final neu = await _zugang.zugangsToken();
      if (neu != null && neu != token) {
        token = neu;
        a = await einmal(token);
      }
    }
    final j = a.json;
    if (a.status != 200) {
      final m = j is Map ? j['error'] as String? : null;
      throw GatewayFehler(a.status, m ?? 'Der Dienst für die virtuellen Computer antwortet nicht richtig (Fehler ${a.status}). Bitte später nochmals versuchen.');
    }
    return j;
  }

  /// Antwortet der Gateway? Fuer "im Haus" (interner Endpunkt) vs. unterwegs.
  Future<bool> erreichbar({Duration zeit = const Duration(seconds: 3)}) async {
    final c = HttpClient()..connectionTimeout = zeit;
    try {
      final r = await c.getUrl(Uri.parse('$basis/gesundheit'));
      final a = await r.close().timeout(zeit);
      await a.drain<void>();
      return a.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      c.close(force: true);
    }
  }

  Future<List<Computer>> computer() async {
    final l = (await _ruf('GET', '/computer') as List<dynamic>).cast<Map<String, dynamic>>();
    return [
      for (final v in l)
        Computer(
          vmid: v['vmid'] as int,
          name: v['name'] as String,
          laeuft: v['laeuft'] as bool,
          darfOeffnen: v['darf_oeffnen'] as bool,
          darfEinschalten: v['darf_einschalten'] as bool,
        ),
    ];
  }

  Future<void> einschalten(Computer c) => _ruf('POST', '/computer/${c.vmid}/einschalten');

  /// Das Test-Telefon, oder null: nicht erlaubt, nicht eingerichtet, Gateway
  /// noch ohne Telefon (404) oder gerade gestoert. Nie ein Fehler — die Liste
  /// der Computer soll daran nicht scheitern.
  Future<Telefon?> telefon() async {
    try {
      final token = await _zugang.zugangsToken();
      if (token == null) return null;
      final a = await jsonAnfrage('Gateway GET /telefon', (c) async {
        final r = await c.getUrl(Uri.parse('$basis/telefon'));
        r.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
        return r.close();
      }, versuche: 1);
      final j = a.json;
      if (a.status != 200 || j is! Map) return null;
      return Telefon(name: j['name'] as String, laeuft: j['laeuft'] as bool);
    } catch (e) {
      Protokoll.schreiben('Test-Telefon: Stand nicht lesbar', e);
      return null;
    }
  }

  /// Bildschirm des Test-Telefons: eine angemeldete Anfrage, die der Gateway
  /// mit 101 in eine VNC-Verbindung umwandelt.
  Future<Socket> telefonBildschirm() async {
    for (var erneuert = false; ; erneuert = true) {
      final token = await _zugang.zugangsToken();
      if (token == null) throw GatewayFehler(401, 'Bitte neu anmelden');
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
      try {
        final r = await c.getUrl(Uri.parse('$basis/telefon/bildschirm'));
        r.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
          ..set(HttpHeaders.connectionHeader, 'Upgrade')
          ..set(HttpHeaders.upgradeHeader, 'rfb');
        final a = await r.close().timeout(const Duration(seconds: 20));
        if (a.statusCode == HttpStatus.switchingProtocols) return await a.detachSocket();
        final text = await a.transform(utf8.decoder).join().timeout(const Duration(seconds: 10));
        if (a.statusCode == 401 && !erneuert) {
          _zugang.zugangUngueltig();
          continue;
        }
        String? m;
        try {
          m = (jsonDecode(text) as Map<String, dynamic>)['error'] as String?;
        } catch (_) {}
        throw GatewayFehler(a.statusCode, m ?? 'Das Test-Telefon antwortet nicht richtig (Fehler ${a.statusCode}).');
      } finally {
        c.close();
      }
    }
  }

  /// SPICE-Ticket (kurzlebig). Der Gateway merkt sich das Ziel fuer genau
  /// dieses Geraet; nur damit laesst er die SPICE-Verbindung durch.
  Future<SpiceZugang> spice(Computer c) async =>
      SpiceZugang.aus(await _ruf('POST', '/computer/${c.vmid}/bildschirm') as Map<String, dynamic>);

  /// Beim Schliessen der App: Peer sofort entfernen (Schluessel ungueltig).
  Future<void> abmelden() async {
    try {
      await _ruf('POST', '/abmelden').timeout(const Duration(seconds: 2));
    } catch (_) {
      // Sonst raeumt der Gateway nach wenigen Minuten ohne Lebenszeichen auf.
    }
  }
}

class SpiceZugang {
  SpiceZugang({required this.host, required this.tlsPort, required this.passwort, this.ca, this.hostSubject, this.titel});

  factory SpiceZugang.aus(Map<String, dynamic> d) {
    int zahl(Object? v) => v == null ? 0 : int.tryParse('$v') ?? 0;
    return SpiceZugang(
      host: d['host'] as String,
      tlsPort: zahl(d['tls-port']),
      passwort: d['password'] as String,
      // In der .vv-Form stehen Zeilenumbrueche als "\n"; spice-glib will echte.
      ca: (d['ca'] as String?)?.replaceAll(r'\n', '\n'),
      hostSubject: d['host-subject'] as String?,
      titel: d['title'] as String?,
    );
  }

  final String host;
  final int tlsPort;
  final String passwort;
  final String? ca;
  final String? hostSubject;
  final String? titel;
}

class GatewayFehler implements Exception {
  GatewayFehler(this.status, this.text);
  final int status;
  final String text;
  @override
  String toString() => text;
}
