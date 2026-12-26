package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/acme"
)

// MARK: ACME (Let's Encrypt) with the DNS challenge on Cloudflare

type acmeIssuer struct {
	client *acme.Client
	dns    *cloudflareDNS
	mu     sync.Mutex // one order at a time keeps DNS records and rate limits simple
	joined bool
}

func newACMEIssuer(directory, stateDir string, dns *cloudflareDNS) (*acmeIssuer, error) {
	key, err := loadOrCreateKey(filepath.Join(stateDir, "acme-account-key.pem"))
	if err != nil {
		return nil, err
	}
	return &acmeIssuer{client: &acme.Client{Key: key, DirectoryURL: directory, UserAgent: "cameramcp-relay"}, dns: dns}, nil
}

func loadOrCreateKey(path string) (*ecdsa.PrivateKey, error) {
	if data, err := os.ReadFile(path); err == nil {
		block, _ := pem.Decode(data)
		if block == nil {
			return nil, fmt.Errorf("%s is not PEM", path)
		}
		return x509.ParseECPrivateKey(block.Bytes)
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	der, _ := x509.MarshalECPrivateKey(key)
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		return nil, err
	}
	return key, nil
}

func (a *acmeIssuer) Issue(ctx context.Context, csr *x509.CertificateRequest) ([]byte, time.Time, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.joined {
		if _, err := a.client.Register(ctx, &acme.Account{}, acme.AcceptTOS); err != nil && !errors.Is(err, acme.ErrAccountAlreadyExists) {
			return nil, time.Time{}, fmt.Errorf("register: %w", err)
		}
		a.joined = true
	}
	name := csr.DNSNames[0]
	order, err := a.client.AuthorizeOrder(ctx, acme.DomainIDs(name))
	if err != nil {
		return nil, time.Time{}, fmt.Errorf("order: %w", err)
	}
	for _, u := range order.AuthzURLs {
		z, err := a.client.GetAuthorization(ctx, u)
		if err != nil {
			return nil, time.Time{}, err
		}
		if z.Status == acme.StatusValid {
			continue
		}
		i := slices.IndexFunc(z.Challenges, func(c *acme.Challenge) bool { return c.Type == "dns-01" })
		if i < 0 {
			return nil, time.Time{}, errors.New("no dns-01 challenge offered")
		}
		chal := z.Challenges[i]
		value, err := a.client.DNS01ChallengeRecord(chal.Token)
		if err != nil {
			return nil, time.Time{}, err
		}
		record := "_acme-challenge." + name
		remove, err := a.dns.setTXT(ctx, record, value)
		if err != nil {
			return nil, time.Time{}, fmt.Errorf("dns: %w", err)
		}
		err = a.validate(ctx, record, value, chal, z.URI)
		remove()
		if err != nil {
			return nil, time.Time{}, err
		}
	}
	if order, err = a.client.WaitOrder(ctx, order.URI); err != nil {
		return nil, time.Time{}, fmt.Errorf("order: %w", err)
	}
	ders, _, err := a.client.CreateOrderCert(ctx, order.FinalizeURL, csr.Raw, true)
	if err != nil {
		return nil, time.Time{}, fmt.Errorf("finalize: %w", err)
	}
	return pemChain(ders)
}

func (a *acmeIssuer) validate(ctx context.Context, record, value string, chal *acme.Challenge, authz string) error {
	if err := a.dns.waitTXT(ctx, record, value); err != nil {
		return err
	}
	if _, err := a.client.Accept(ctx, chal); err != nil {
		return fmt.Errorf("accept: %w", err)
	}
	if _, err := a.client.WaitAuthorization(ctx, authz); err != nil {
		return fmt.Errorf("authorization: %w", err)
	}
	return nil
}

func pemChain(ders [][]byte) ([]byte, time.Time, error) {
	if len(ders) == 0 {
		return nil, time.Time{}, errors.New("empty chain")
	}
	leaf, err := x509.ParseCertificate(ders[0])
	if err != nil {
		return nil, time.Time{}, err
	}
	var out bytes.Buffer
	for _, der := range ders {
		pem.Encode(&out, &pem.Block{Type: "CERTIFICATE", Bytes: der})
	}
	return out.Bytes(), leaf.NotAfter, nil
}

// MARK: Cloudflare DNS (needs a token with Zone · DNS · Edit for the one zone)

type cloudflareDNS struct {
	token, zone, zoneID string
	api                 string
	http                *http.Client
	nameservers         []string // for tests; otherwise the zone's own
}

func newCloudflareDNS(token, zone string) *cloudflareDNS {
	return &cloudflareDNS{token: token, zone: zone, api: "https://api.cloudflare.com/client/v4", http: &http.Client{Timeout: 20 * time.Second}}
}

func (cf *cloudflareDNS) call(ctx context.Context, method, path string, body, out any) error {
	var r io.Reader
	if body != nil {
		data, _ := json.Marshal(body)
		r = bytes.NewReader(data)
	}
	req, err := http.NewRequestWithContext(ctx, method, cf.api+path, r)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+cf.token)
	req.Header.Set("Content-Type", "application/json")
	res, err := cf.http.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	var env struct {
		Success bool                       `json:"success"`
		Errors  []struct{ Message string } `json:"errors"`
		Result  json.RawMessage            `json:"result"`
	}
	if err := json.NewDecoder(io.LimitReader(res.Body, 1<<20)).Decode(&env); err != nil {
		return fmt.Errorf("cloudflare %s %s: HTTP %d", method, path, res.StatusCode)
	}
	if !env.Success {
		msgs := make([]string, 0, len(env.Errors))
		for _, e := range env.Errors {
			msgs = append(msgs, e.Message)
		}
		return fmt.Errorf("cloudflare %s: %s", method, strings.Join(msgs, "; "))
	}
	if out != nil {
		return json.Unmarshal(env.Result, out)
	}
	return nil
}

func (cf *cloudflareDNS) setTXT(ctx context.Context, name, value string) (func(), error) {
	if cf.zoneID == "" {
		var zones []struct{ ID string }
		if err := cf.call(ctx, http.MethodGet, "/zones?name="+cf.zone, nil, &zones); err != nil {
			return nil, err
		}
		if len(zones) != 1 {
			return nil, fmt.Errorf("zone %s not found for this token", cf.zone)
		}
		cf.zoneID = zones[0].ID
	}
	var rec struct{ ID string }
	err := cf.call(ctx, http.MethodPost, "/zones/"+cf.zoneID+"/dns_records",
		map[string]any{"type": "TXT", "name": name, "content": value, "ttl": 60}, &rec)
	if err != nil {
		return nil, err
	}
	return func() {
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		cf.call(ctx, http.MethodDelete, "/zones/"+cf.zoneID+"/dns_records/"+rec.ID, nil, nil)
	}, nil
}

// waitTXT asks the zone's own name servers until the record is visible, so Let's Encrypt
// doesn't check too early and fail the order.
func (cf *cloudflareDNS) waitTXT(ctx context.Context, name, value string) error {
	servers := cf.nameservers
	if len(servers) == 0 {
		ns, err := net.DefaultResolver.LookupNS(ctx, cf.zone)
		if err != nil || len(ns) == 0 {
			return fmt.Errorf("name servers of %s: %v", cf.zone, err)
		}
		for _, n := range ns {
			servers = append(servers, net.JoinHostPort(strings.TrimSuffix(n.Host, "."), "53"))
		}
	}
	deadline := time.Now().Add(2 * time.Minute)
	for {
		seen := 0
		for _, s := range servers {
			r := &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
				var d net.Dialer
				return d.DialContext(ctx, network, s)
			}}
			lctx, cancel := context.WithTimeout(ctx, 5*time.Second)
			txt, _ := r.LookupTXT(lctx, name)
			cancel()
			if slices.Contains(txt, value) {
				seen++
			}
		}
		if seen == len(servers) {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("%s not visible on all name servers", name)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(3 * time.Second):
		}
	}
}

// MARK: a private CA for local testing only

// devIssuer signs through an intermediate, like Let's Encrypt, so tests catch a phone that
// forgets to send the chain. caPEM is the root a test client trusts.
type devIssuer struct {
	inter    *x509.Certificate
	interKey *ecdsa.PrivateKey
	caPEM    []byte
}

func newDevIssuer() (*devIssuer, error) {
	mk := func(cn string, parent *x509.Certificate, parentKey *ecdsa.PrivateKey) (*x509.Certificate, *ecdsa.PrivateKey, error) {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return nil, nil, err
		}
		serial, _ := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 64))
		tmpl := &x509.Certificate{SerialNumber: serial, Subject: pkix.Name{CommonName: cn},
			NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour),
			IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
		if parent == nil {
			parent, parentKey = tmpl, key
		}
		der, err := x509.CreateCertificate(rand.Reader, tmpl, parent, &key.PublicKey, parentKey)
		if err != nil {
			return nil, nil, err
		}
		cert, err := x509.ParseCertificate(der)
		return cert, key, err
	}
	root, rootKey, err := mk("CameraMCP relay test root", nil, nil)
	if err != nil {
		return nil, err
	}
	inter, interKey, err := mk("CameraMCP relay test intermediate", root, rootKey)
	if err != nil {
		return nil, err
	}
	return &devIssuer{inter: inter, interKey: interKey, caPEM: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: root.Raw})}, nil
}

func (d *devIssuer) Issue(_ context.Context, csr *x509.CertificateRequest) ([]byte, time.Time, error) {
	serial, _ := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 64))
	tmpl := &x509.Certificate{SerialNumber: serial, DNSNames: csr.DNSNames,
		NotBefore: time.Now().Add(-time.Minute), NotAfter: time.Now().Add(90 * 24 * time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, d.inter, csr.PublicKey, d.interKey)
	if err != nil {
		return nil, time.Time{}, err
	}
	return pemChain([][]byte{der, d.inter.Raw})
}
