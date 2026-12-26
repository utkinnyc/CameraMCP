package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"os"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

// Checks a deployed relay end to end (DNS, Cloudflare, the relay, a phone's sockets) with a
// throwaway self-signed certificate, so it never uses the Let's Encrypt quota.
//
//	RELAY_PROD=1 go test -run TestProductionRouting -v
func TestProductionRouting(t *testing.T) {
	if os.Getenv("RELAY_PROD") == "" {
		t.Skip("set RELAY_PROD=1")
	}
	const base = "wss://cameramcp.example.invalid"
	b := make([]byte, 32)
	rand.Read(b)
	secret := base64.RawURLEncoding.EncodeToString(b)
	ctl := dialWS(t, base+"/relay", relayHello{Secret: secret})
	ready := readMsg(t, ctl)
	host, _ := ready["host"].(string)
	port, _ := ready["port"].(float64)
	if port != 443 {
		t.Errorf("relay announces port %v; Claude connectors only reach 443", port)
	}
	t.Logf("relay says: %v", ready)

	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	der, _ := x509.CreateCertificate(rand.Reader, &x509.Certificate{SerialNumber: big.NewInt(1), DNSNames: []string{host},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)},
		&x509.Certificate{SerialNumber: big.NewInt(1)}, &key.PublicKey, key)
	p := &fakePhone{secret: secret, host: host, ctl: ctl, base: base,
		cert: tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}}
	go p.serve(t)

	client := &http.Client{Timeout: 15 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{
		InsecureSkipVerify: true, // the throwaway certificate; real phones use Let's Encrypt
		VerifyConnection: func(cs tls.ConnectionState) error {
			if !cs.PeerCertificates[0].PublicKey.(*ecdsa.PublicKey).Equal(&key.PublicKey) {
				t.Error("TLS didn't end at the phone")
			}
			return nil
		}}}}
	start := time.Now()
	res, err := client.Get(fmt.Sprintf("https://%s:%d/mcp?k=test", host, int(port)))
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(res.Body)
	res.Body.Close()
	t.Logf("agent → %s:%d → relay → phone: %q in %s", host, int(port), body, time.Since(start).Round(time.Millisecond))
	if string(body) != "phone saw /mcp?k=test" {
		t.Fatalf("got %q", body)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	_ = wsjson.Write(ctx, ctl, map[string]string{"type": "bye"})
	ctl.Close(websocket.StatusNormalClosure, "")
}
