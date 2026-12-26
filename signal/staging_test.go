package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"os"
	"testing"
	"time"
)

// A real certificate from Let's Encrypt's staging service through Cloudflare DNS, exactly as
// the relay gets one for a phone. Needs a token; staging certificates aren't trusted, and
// staging limits don't touch production's.
//
//	CLOUDFLARE_API_TOKEN=… go test -run TestACMEStaging -v
func TestACMEStaging(t *testing.T) {
	token := os.Getenv("CLOUDFLARE_API_TOKEN")
	if token == "" {
		t.Skip("set CLOUDFLARE_API_TOKEN")
	}
	is, err := newACMEIssuer("https://acme-staging-v02.api.letsencrypt.org/directory", t.TempDir(), newCloudflareDNS(token, "example.invalid"))
	if err != nil {
		t.Fatal(err)
	}
	r := newRelay("cameramcp.example.invalid", 8443, is, newBudget(1, 1))
	b := make([]byte, 32)
	rand.Read(b)
	id := relayID(base64.RawURLEncoding.EncodeToString(b))
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	csr, err := r.checkCSR(id, makeCSR(t, key, r.host(id)))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), issueTimeout)
	defer cancel()
	start := time.Now()
	chain, notAfter, err := is.Issue(ctx, csr)
	if err != nil {
		t.Fatal(err)
	}
	leaf, _ := x509.ParseCertificate(pemBlocks(chain)[0])
	t.Logf("issued %v for %s in %s, until %s, by %s; chain of %d", leaf.DNSNames, id, time.Since(start).Round(time.Second),
		notAfter.Format(time.DateOnly), leaf.Issuer.CommonName, len(pemBlocks(chain)))
	if pub, ok := leaf.PublicKey.(*ecdsa.PublicKey); !ok || !pub.Equal(&key.PublicKey) {
		t.Fatal("certificate isn't for the phone's key")
	}
}
