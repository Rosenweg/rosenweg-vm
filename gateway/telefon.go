// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"time"
)

// Das geteilte Test-Telefon (Android-Emulator des Android-Dauertests, Website
// noc/android-dauertest/telefon). Es ist keine virtuelle Maschine in Proxmox,
// sondern laeuft in einem Container und zeigt seinen Schirm als VNC (RFB).
//
// Drei Unterschiede zu den Computern:
//   - Rechte: nicht aus Proxmox, sondern aus den Gruppen der Person
//     (GW_TELEFON_GRUPPEN, gleich wie testtelefon.rosenweg4303.ch).
//   - Ziel: eine feste Adresse aus der Konfiguration (GW_TELEFON), nie aus der
//     Anfrage.
//   - Weg: kein eigener Port im Tunnel. Die App stellt eine normale angemeldete
//     Anfrage mit "Upgrade: rfb"; nach 101 gehoert die Verbindung dem Bildschirm.
//     So gelten dieselben zwei Ausweise (Geraet und Person) wie ueberall.
//
// VNC ist zwischen Gateway und Container unverschluesselt (Servernetz); bis zur
// App schuetzt es der Tunnel.

const (
	telefonName     = "Test-Telefon (Android)"
	telefonProtokol = "rfb"
)

// Wie oft eine offene Verbindung prueft, ob ihr Geraet noch angemeldet ist.
var telefonPruefTakt = 10 * time.Second

func (g *Gateway) telefonErlaubt(k *Konto) bool {
	if g.k.Telefon == "" {
		return false
	}
	for _, hat := range k.Gruppen {
		for _, darf := range g.k.TelefonGruppen {
			if strings.EqualFold(strings.TrimSpace(hat), darf) {
				return true
			}
		}
	}
	return false
}

// telefonVerbinden liest auch die Begruessung ("RFB 003.008\n"): erst dann ist
// sicher, dass der Bildschirm lebt und nicht nur die Weiterleitung davor.
func (g *Gateway) telefonVerbinden(ctx context.Context) (net.Conn, []byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	var d net.Dialer
	c, err := d.DialContext(ctx, "tcp", g.k.Telefon)
	if err != nil {
		return nil, nil, err
	}
	gruss := make([]byte, 12)
	c.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err := io.ReadFull(c, gruss); err != nil {
		c.Close()
		return nil, nil, err
	}
	if !strings.HasPrefix(string(gruss), "RFB ") {
		c.Close()
		return nil, nil, errors.New("kein VNC")
	}
	c.SetReadDeadline(time.Time{})
	return c, gruss, nil
}

// GET /telefon: {"name","laeuft"}; 404, wenn es fuer die Person keines gibt
// (nicht eingerichtet und nicht erlaubt sehen gleich aus).
func (g *Gateway) telefonStand(w http.ResponseWriter, r *http.Request, a anfrage) {
	if !g.telefonErlaubt(a.konto) {
		json200(w, http.StatusNotFound, map[string]string{"error": "kein Telefon"})
		return
	}
	c, _, err := g.telefonVerbinden(r.Context())
	if err == nil {
		c.Close()
	}
	json200(w, 200, map[string]any{"name": telefonName, "laeuft": err == nil})
}

// GET /telefon/bildschirm mit "Upgrade: rfb": danach reines RFB.
func (g *Gateway) telefonBildschirm(w http.ResponseWriter, r *http.Request, a anfrage) {
	e := Eintrag{Aktion: "telefon", Email: a.konto.Email, Benutzer: a.konto.Benutzer, Peer: a.peer.IP.String()}
	ende := func(status int, ergebnis, grund, text string) {
		e.Ergebnis, e.Grund = ergebnis, grund
		g.log.Schreiben(e)
		json200(w, status, map[string]string{"error": text})
	}
	if !g.telefonErlaubt(a.konto) {
		ende(http.StatusForbidden, "abgewiesen", "keine erlaubte Gruppe", "Keine Berechtigung für das Test-Telefon")
		return
	}
	if !strings.EqualFold(r.Header.Get("Upgrade"), telefonProtokol) {
		w.Header().Set("Upgrade", telefonProtokol)
		ende(http.StatusUpgradeRequired, "abgewiesen", "ohne Upgrade", "Bitte die App aktualisieren")
		return
	}
	oben, gruss, err := g.telefonVerbinden(r.Context())
	if err != nil {
		ende(http.StatusBadGateway, "fehler", err.Error(), "Das Test-Telefon antwortet nicht. Bitte später nochmals versuchen.")
		return
	}
	defer oben.Close()
	unten, puffer, err := http.NewResponseController(w).Hijack()
	if err != nil {
		ende(http.StatusInternalServerError, "fehler", err.Error(), "Bildschirm nicht verfügbar")
		return
	}
	defer unten.Close()
	unten.SetDeadline(time.Time{})
	if _, err := io.WriteString(unten, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: "+telefonProtokol+"\r\n\r\n"+string(gruss)); err != nil {
		return
	}
	e.Ergebnis = "ok"
	g.log.Schreiben(e)
	g.telefonReichen(unten, puffer.Reader, oben, a.peer)
	e.Ergebnis = "ende"
	g.log.Schreiben(e)
}

// telefonReichen kopiert in beide Richtungen, bis eine Seite zumacht oder das
// Geraet abgemeldet ist (dann kaeme durch den Tunnel ohnehin nichts mehr an,
// auch kein Ende; ohne diese Pruefung bliebe die Verbindung zum Telefon offen).
func (g *Gateway) telefonReichen(unten net.Conn, untenBr *bufio.Reader, oben net.Conn, peer *Peer) {
	fertig := make(chan struct{}, 2)
	go func() { io.Copy(oben, untenBr); fertig <- struct{}{} }()
	go func() { io.Copy(unten, oben); fertig <- struct{}{} }()
	t := time.NewTicker(telefonPruefTakt)
	defer t.Stop()
	for {
		select {
		case <-fertig:
			return
		case <-t.C:
			if g.Peer(peer.IP) != peer {
				return
			}
		}
	}
}

// gruppenLesen: der Claim "groups" aus Authentik (Scope profile). Fehlt er,
// gibt es keine Gruppen und damit kein Telefon.
func gruppenLesen(v any) []string {
	var l []string
	if b, err := json.Marshal(v); err != nil || json.Unmarshal(b, &l) != nil {
		return nil
	}
	return l
}
