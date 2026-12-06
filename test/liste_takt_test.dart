// SPDX-License-Identifier: GPL-3.0-or-later
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rosenweg_basis/rosenweg_basis.dart'
    show ApiAntwort, RosenwegSitzung, Schluesselbund, Transport, Zugangsquelle;
import 'package:rosenweg_vm/app_zustand.dart';
import 'package:rosenweg_vm/gateway/gateway.dart';
import 'package:rosenweg_vm/netz/netzlage.dart';
import 'package:rosenweg_vm/vm_app.dart';

class _OhneApi implements Transport {
  const _OhneApi();
  @override
  Future<ApiAntwort> senden(String methode, String pfad, {Object? koerper}) async => (status: 503, json: null);
}

class _OhneZugang implements Zugangsquelle {
  @override
  Future<String?> zugangsToken() async => null;
  @override
  void zugangUngueltig() {}
}

/// Gateway, dessen Antworten der Test der Reihe nach vorgibt.
class _Gateway extends Gateway {
  _Gateway() : super('http://127.0.0.1:1', _OhneZugang());
  final antworten = <Object>[]; // List<Computer> oder ein Fehler
  int abrufe = 0;

  @override
  Future<List<Computer>> computer() async {
    abrufe++;
    final a = antworten.length > 1 ? antworten.removeAt(0) : antworten.first;
    if (a is List<Computer>) return a;
    throw a;
  }
}

class _Netz extends Netzlage {
  _Netz(Gateway g) : super(_OhneZugang()) {
    gateway = g;
  }
  @override
  Future<void> aufbauen() async {}
  @override
  Future<void> abbauen() async => gateway = null;
}

List<Computer> _pc(bool laeuft) => [Computer(vmid: 9001, name: 'r9-pc1', laeuft: laeuft)];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  late _Gateway gw;
  late AppZustand z;
  Future<void> starten() async {
    gw = _Gateway();
    final sitzung = RosenwegSitzung(vmApp, speicher: Schluesselbund('rosenweg_vm_test'), transport: const _OhneApi());
    z = AppZustand(sitzung, netz: _Netz(gw), listenTakt: const Duration(milliseconds: 30));
  }

  tearDown(() => z.dispose());

  test('die offene Liste holt den neuen Stand selbst (06.12.2026: r9-pc1 aus, Liste zeigte "laeuft")', () async {
    await starten();
    gw.antworten.add(_pc(true));
    await z.starten();
    expect(z.computer.single.laeuft, isTrue);

    gw.antworten
      ..clear()
      ..add(_pc(false));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(z.computer.single.laeuft, isFalse);
    expect(z.phase, Phase.liste);
  });

  test('ein kurzer Aussetzer laesst die alte Liste stehen, kein Fehlerschirm', () async {
    await starten();
    gw.antworten.add(_pc(true));
    await z.starten();
    gw.antworten
      ..clear()
      ..add(GatewayFehler(502, 'Gateway weg'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(z.phase, Phase.liste);
    expect(z.computer.single.laeuft, isTrue);
    expect(gw.abrufe, greaterThan(1), reason: 'der Takt versucht es weiter');
  });

  test('der Knopf "Liste neu laden" zeigt einen Fehler weiterhin an', () async {
    await starten();
    gw.antworten.add(GatewayFehler(502, 'Gateway weg'));
    await z.aktualisieren();
    expect(z.phase, Phase.fehler);
  });

  test('nach dem Schliessen fragt der Takt nicht mehr', () async {
    await starten();
    gw.antworten.add(_pc(true));
    await z.starten();
    await z.schliessen();
    final vorher = gw.abrufe;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(gw.abrufe, vorher);
  });
}
