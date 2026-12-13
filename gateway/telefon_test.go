// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"
)

// vncAttrappe: begruesst wie x11vnc, danach Echo. zu meldet jedes Ende.
func vncAttrappe(t *testing.T, gruss string) (string, chan struct{}) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	zu := make(chan struct{}, 20)
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer func() { c.Close(); zu <- struct{}{} }()
				io.WriteString(c, gruss)
				io.Copy(c, c)
			}()
		}
	}()
	return ln.Addr().String(), zu
}

func (u *umgebungTest) telefonAn(adresse string, gruppen ...string) {
	u.gw.k.Telefon, u.gw.k.TelefonGruppen = adresse, gruppen
}

// hochstufen: wie die App; liefert die Antwort und die offene Verbindung.
func hochstufen(t *testing.T, api, tok, upgrade string) (*http.Response, net.Conn, *bufio.Reader) {
	c, err := net.Dial("tcp", strings.TrimPrefix(api, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	c.SetReadDeadline(time.Now().Add(10 * time.Second))
	fmt.Fprintf(c, "GET /telefon/bildschirm HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer %s\r\n", tok)
	if upgrade != "" {
		fmt.Fprintf(c, "Connection: Upgrade\r\nUpgrade: %s\r\n", upgrade)
	}
	io.WriteString(c, "\r\n")
	br := bufio.NewReader(c)
	r, err := http.ReadResponse(br, nil)
	if err != nil {
		t.Fatal(err)
	}
	return r, c, br
}

func TestTelefonRechte(t *testing.T) {
	u := neueUmgebung(t)
	_, api := u.anmelden("karte-anna", "geraet-anna-t") // Gruppe rosenweg9
	tok := u.tokens["karte-anna"]
	vnc, _ := vncAttrappe(t, "RFB 003.008\n")

	// Nicht eingerichtet und falsche Gruppe sehen gleich aus.
	st1, b1 := ruf(t, "GET", api+"/telefon", tok)
	u.telefonAn(vnc, "technik")
	st2, b2 := ruf(t, "GET", api+"/telefon", tok)
	if st1 != 404 || st2 != 404 || string(b1) != string(b2) {
		t.Fatalf("ohne Telefon %d %s, ohne Gruppe %d %s", st1, b1, st2, b2)
	}
	if r, _, _ := hochstufen(t, api, tok, "rfb"); r.StatusCode != 403 {
		t.Fatalf("Bildschirm ohne Gruppe: %d", r.StatusCode)
	}

	u.telefonAn(vnc, "technik", "Rosenweg9") // Gross-/Kleinschreibung egal
	st, b := ruf(t, "GET", api+"/telefon", tok)
	var a struct {
		Name   string
		Laeuft bool
	}
	json.Unmarshal(b, &a)
	if st != 200 || !a.Laeuft || a.Name == "" {
		t.Fatalf("Telefon: %d %s", st, b)
	}
	if r, _, _ := hochstufen(t, api, tok, ""); r.StatusCode != 426 {
		t.Fatalf("ohne Upgrade: %d", r.StatusCode)
	}
	if r, _, _ := hochstufen(t, api, "falsch", "rfb"); r.StatusCode != 401 {
		t.Fatalf("falsches Token: %d", r.StatusCode)
	}
	if r, _, _ := hochstufen(t, api, u.tokens["bert"], "rfb"); r.StatusCode != 403 {
		t.Fatalf("fremdes Token auf diesem Geraet: %d", r.StatusCode)
	}

	// Weiterleitung lebt, der Schirm dahinter nicht: "laeuft" ist falsch.
	kaputt, _ := vncAttrappe(t, "HTTP/1.1 400\n")
	u.telefonAn(kaputt, "rosenweg9")
	if _, b := ruf(t, "GET", api+"/telefon", tok); !strings.Contains(string(b), `"laeuft":false`) {
		t.Fatalf("toter Schirm: %s", b)
	}
	if r, _, _ := hochstufen(t, api, tok, "rfb"); r.StatusCode != 502 {
		t.Fatalf("Bildschirm ohne VNC: %d", r.StatusCode)
	}
}

func TestTelefonBildschirm(t *testing.T) {
	alt := telefonPruefTakt
	telefonPruefTakt = 100 * time.Millisecond
	t.Cleanup(func() { telefonPruefTakt = alt })
	u := neueUmgebung(t)
	_, api := u.anmelden("karte-anna", "geraet-anna-t")
	vnc, zu := vncAttrappe(t, "RFB 003.008\n")
	u.telefonAn(vnc, "rosenweg9")

	lesen := func(br *bufio.Reader, n int) string {
		b := make([]byte, n)
		if _, err := io.ReadFull(br, b); err != nil {
			t.Fatal(err)
		}
		return string(b)
	}
	r, c, br := hochstufen(t, api, u.tokens["karte-anna"], "rfb")
	if r.StatusCode != 101 || r.Header.Get("Upgrade") != "rfb" {
		t.Fatalf("Upgrade: %d %v", r.StatusCode, r.Header)
	}
	if g := lesen(br, 12); g != "RFB 003.008\n" {
		t.Fatalf("Begruessung %q", g)
	}
	gross := strings.Repeat("rosenweg", 40000)
	go io.WriteString(c, gross)
	if lesen(br, len(gross)) != gross {
		t.Fatal("Daten veraendert")
	}

	// App macht zu: auch die Verbindung zum Telefon endet.
	ende := func(was string) {
		select {
		case <-zu:
		case <-time.After(5 * time.Second):
			t.Fatalf("%s: Verbindung zum Telefon bleibt offen", was)
		}
	}
	c.Close()
	ende("App zu")

	// Geraet abgemeldet (Tunnel weg, kein FIN): ebenso.
	_, _, br = hochstufen(t, api, u.tokens["karte-anna"], "rfb")
	lesen(br, 12)
	ip, _ := u.gw.PeerVonGeraet("anna@rosenweg.test", "geraet-anna-t")
	u.gw.PeerEntfernen(ip, "Test")
	ende("Geraet abgemeldet")
}

func TestGruppenLesen(t *testing.T) {
	if l := gruppenLesen([]any{"bewohner", "technik"}); len(l) != 2 {
		t.Fatalf("Liste: %v", l)
	}
	for _, v := range []any{nil, "technik", map[string]any{"a": 1}, []any{1, 2}} {
		if l := gruppenLesen(v); len(l) != 0 {
			t.Fatalf("%v: %v", v, l)
		}
	}
}

// Ohne eigene Angabe bedienen nur Technik und Praesident das Telefon.
func TestTelefonGruppenStandard(t *testing.T) {
	for n, v := range map[string]string{
		"GW_ENDPOINT_EXTERN": "x:1", "GW_STEUER_BIND": "127.0.0.1:0", "GW_STEUER_TOKEN": strings.Repeat("s", 40),
		"PVE_TOKEN": "a@pve!b=c", "ROSENWEG_API_ME": "http://x", "GW_TELEFON": "192.0.2.69:5901", "GW_TELEFON_GRUPPEN": "",
	} {
		t.Setenv(n, v)
	}
	k, err := KonfigLesen()
	if err != nil {
		t.Fatal(err)
	}
	g := &Gateway{k: k}
	for gruppe, darf := range map[string]bool{"technik": true, "Technik": true, "Präsident": true, "bewohner": false, "apptest": false} {
		if g.telefonErlaubt(&Konto{Gruppen: []string{gruppe}}) != darf {
			t.Errorf("%s: erwartet %v", gruppe, darf)
		}
	}
}
