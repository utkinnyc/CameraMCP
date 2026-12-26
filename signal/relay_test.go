package main

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

// The phone app derives the same id; keep this vector in sync with RelayIdentityTests.
func TestRelayIDVector(t *testing.T) {
	secret := base64.RawURLEncoding.EncodeToString(make([]byte, 32))
	if got := relayID(secret); got != "amxp6khanvgeui5g" {
		t.Fatalf("relayID = %s", got)
	}
	if !validSecret(secret) || validSecret("short") || validSecret(secret+"A") {
		t.Fatal("validSecret")
	}
}

func makeCSR(t *testing.T, key any, names ...string) string {
	t.Helper()
	der, err := x509.CreateCertificateRequest(rand.Reader, &x509.CertificateRequest{DNSNames: names}, key)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(der)
}

func TestCheckCSR(t *testing.T) {
	r := newRelay("cameramcp.test", 8443, nil, newBudget(1, 1))
	ec, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	ec384, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	rsaKey, _ := rsa.GenerateKey(rand.Reader, 2048)
	id := "abcdefghijklmnop"
	cases := map[string]struct {
		csr string
		ok  bool
	}{
		"own name":        {makeCSR(t, ec, id+".cameramcp.test"), true},
		"another phone":   {makeCSR(t, ec, "bbbbbbbbbbbbbbbb.cameramcp.test"), false},
		"extra name":      {makeCSR(t, ec, id+".cameramcp.test", "cameramcp.test"), false},
		"the site itself": {makeCSR(t, ec, "cameramcp.test"), false},
		"wildcard":        {makeCSR(t, ec, "*.cameramcp.test"), false},
		"RSA key":         {makeCSR(t, rsaKey, id+".cameramcp.test"), false},
		"P-384 key":       {makeCSR(t, ec384, id+".cameramcp.test"), false},
		"garbage":         {"bm90IGEgY3Ny", false},
	}
	for name, c := range cases {
		if _, err := r.checkCSR(id, c.csr); (err == nil) != c.ok {
			t.Errorf("%s: err = %v", name, err)
		}
	}
}

func TestBudget(t *testing.T) {
	now := time.Now()
	b := newBudget(3, 2)
	b.now = func() time.Time { return now }
	if b.take("a") != nil || b.take("a") != nil || b.take("a") == nil {
		t.Fatal("per-phone limit")
	}
	if b.take("b") != nil || b.take("c") == nil {
		t.Fatal("weekly limit")
	}
	b.refund("b")
	if b.take("c") != nil {
		t.Fatal("refund")
	}
	now = now.Add(8 * 24 * time.Hour)
	if b.take("a") != nil {
		t.Fatal("budget should renew after a week")
	}
}

type fakePhone struct {
	secret, host string
	ctl          *websocket.Conn
	cert         tls.Certificate
	base         string
}

func dialWS(t *testing.T, url string, hello any) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(ctx, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.CloseNow() })
	if err := wsjson.Write(ctx, c, hello); err != nil {
		t.Fatal(err)
	}
	return c
}

func readMsg(t *testing.T, c *websocket.Conn) map[string]any {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var m map[string]any
	if err := wsjson.Read(ctx, c, &m); err != nil {
		t.Fatal(err)
	}
	return m
}

// newFakePhone registers, obtains a certificate the way the app does, and serves HTTPS
// on every stream the relay opens.
func newFakePhone(t *testing.T, base string) *fakePhone {
	b := make([]byte, 32)
	rand.Read(b)
	p := &fakePhone{secret: base64.RawURLEncoding.EncodeToString(b), base: base}
	p.ctl = dialWS(t, base+"/relay", relayHello{Secret: p.secret})
	ready := readMsg(t, p.ctl)
	p.host = ready["host"].(string)
	if ready["type"] != "ready" || p.host != relayID(p.secret)+".cameramcp.test" {
		t.Fatalf("ready = %v", ready)
	}
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	ctx := context.Background()
	if err := wsjson.Write(ctx, p.ctl, map[string]string{"type": "cert", "csr": makeCSR(t, key, p.host)}); err != nil {
		t.Fatal(err)
	}
	reply := readMsg(t, p.ctl)
	chain, _ := reply["chain"].(string)
	if reply["type"] != "cert" || chain == "" {
		t.Fatalf("cert reply = %v", reply)
	}
	var cert tls.Certificate
	for rest := []byte(chain); ; {
		var block *pem.Block
		if block, rest = pem.Decode(rest); block == nil {
			break
		}
		cert.Certificate = append(cert.Certificate, block.Bytes)
	}
	cert.PrivateKey = key
	p.cert = cert
	go p.serve(t)
	return p
}

func (p *fakePhone) serve(t *testing.T) {
	for {
		var m map[string]string
		if wsjson.Read(context.Background(), p.ctl, &m) != nil {
			return
		}
		if m["type"] != "open" {
			continue
		}
		go func(stream string) {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			c, _, err := websocket.Dial(ctx, p.base+"/relay/stream", nil)
			cancel()
			if err != nil {
				return
			}
			wsjson.Write(context.Background(), c, relayHello{Secret: p.secret, Stream: stream})
			nc := websocket.NetConn(context.Background(), c, websocket.MessageBinary)
			conn := tls.Server(nc, &tls.Config{Certificates: []tls.Certificate{p.cert}})
			defer conn.Close()
			br := bufio.NewReader(conn)
			for {
				req, err := http.ReadRequest(br)
				if err != nil {
					return
				}
				body := "phone saw " + req.URL.RequestURI()
				fmt.Fprintf(conn, "HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
			}
		}(m["stream"])
	}
}

func startTestRelay(t *testing.T) (r *relay, base string, tlsAddr string, roots *x509.CertPool) {
	dev, err := newDevIssuer()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	r = newRelay("cameramcp.test", ln.Addr().(*net.TCPAddr).Port, dev, newBudget(10, 3))
	go r.serveTLS(ln)
	h, err := site("../web", "cameramcp.test", r)
	if err != nil {
		t.Fatal(err)
	}
	s := httptest.NewServer(h)
	t.Cleanup(s.Close)
	roots = x509.NewCertPool()
	roots.AppendCertsFromPEM(dev.caPEM)
	return r, "ws" + strings.TrimPrefix(s.URL, "http"), ln.Addr().String(), roots
}

func agent(addr string, roots *x509.CertPool) *http.Client {
	return &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{
		TLSClientConfig: &tls.Config{RootCAs: roots},
		DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, network, addr) // stands in for DNS: *.cameramcp.test → relay
		},
	}}
}

func TestRelayEndToEnd(t *testing.T) {
	_, base, addr, roots := startTestRelay(t)
	phone := newFakePhone(t, base)
	client := agent(addr, roots)

	get := func(path string) string {
		t.Helper()
		res, err := client.Get("https://" + phone.host + ":8443" + path)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		b, _ := io.ReadAll(res.Body)
		return string(b)
	}
	if got := get("/mcp?k=secret"); got != "phone saw /mcp?k=secret" {
		t.Fatalf("got %q", got)
	}
	var wg sync.WaitGroup
	for i := range 6 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			c := agent(addr, roots) // separate connections, each its own stream
			res, err := c.Get(fmt.Sprintf("https://%s/n%d", phone.host, i))
			if err != nil {
				t.Error(err)
				return
			}
			b, _ := io.ReadAll(res.Body)
			res.Body.Close()
			if string(b) != fmt.Sprintf("phone saw /n%d", i) {
				t.Errorf("got %q", b)
			}
		}()
	}
	wg.Wait()

	// A name with no phone behind it, and a phone's name presented by someone else's key,
	// both fail: the relay can't complete TLS for a phone.
	if _, err := agent(addr, roots).Get("https://aaaaaaaaaaaaaaaa.cameramcp.test/"); err == nil {
		t.Fatal("unknown phone should fail")
	}
	if _, err := agent(addr, x509.NewCertPool()).Get("https://" + phone.host + "/"); err == nil {
		t.Fatal("an untrusted certificate must be rejected")
	}
}

func TestStreamNeedsTheRightPhone(t *testing.T) {
	r, base, _, _ := startTestRelay(t)
	phone := newFakePhone(t, base)
	r.mu.Lock()
	r.pending["tok"] = &pendingStream{id: relayID(phone.secret), ready: make(chan net.Conn, 1)}
	r.mu.Unlock()
	b := make([]byte, 32)
	rand.Read(b)
	intruder := dialWS(t, base+"/relay/stream", relayHello{Secret: base64.RawURLEncoding.EncodeToString(b), Stream: "tok"})
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if _, _, err := intruder.Read(ctx); websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("intruder joined a stream: %v", err)
	}
}

func TestNewerPhoneReplacesOlder(t *testing.T) {
	r, base, _, _ := startTestRelay(t)
	b := make([]byte, 32)
	rand.Read(b)
	secret := base64.RawURLEncoding.EncodeToString(b)
	first := dialWS(t, base+"/relay", relayHello{Secret: secret})
	readMsg(t, first)
	second := dialWS(t, base+"/relay", relayHello{Secret: secret})
	readMsg(t, second)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if _, _, err := first.Read(ctx); err == nil {
		t.Fatal("old control socket should close")
	}
	r.mu.Lock()
	n := len(r.phones)
	r.mu.Unlock()
	if n != 1 {
		t.Fatalf("%d phones registered", n)
	}
}

func pemBlocks(chain []byte) [][]byte {
	var out [][]byte
	for rest := chain; ; {
		var block *pem.Block
		if block, rest = pem.Decode(rest); block == nil {
			return out
		}
		out = append(out, block.Bytes)
	}
}
