package main

// The relay lets an agent anywhere reach the MCP server on a phone without this server being
// able to read the traffic.
//
//	agent ──TLS to <id>.<domain>:443──▶ relay ──WebSocket opened by the phone──▶ phone
//	                                       │
//	                         reads only the name in the TLS hello
//
// Each phone has its own name, <id>.<domain>, and its own certificate whose private key never
// leaves the phone. The relay reads the server name the agent asks for (sent in clear at the
// start of every TLS connection), finds that phone's control socket, asks the phone to open a
// data socket, and copies bytes both ways. The TLS session runs between the agent and the
// phone, so the relay only ever sees ciphertext.
//
// The relay also obtains each phone's certificate: the phone sends a certificate request (CSR)
// for its own name, signed with its key, and the relay completes the ACME DNS challenge.
//
// Nothing is stored. A phone is identified by a secret it generates: id = H(secret). Knowing the
// secret is what lets a phone register its name and request certificates for it.

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base32"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

const (
	relayIDLength      = 16
	maxPhones          = 1024
	maxRelayConns      = 1024
	maxStreamsPerPhone = 16
	streamIdle         = 10 * time.Minute
	streamSetup        = 15 * time.Second
	issueTimeout       = 4 * time.Minute
)

var relayIDPattern = regexp.MustCompile(`^[a-z2-7]{16}$`)

// relayID is the phone's public name, derived from its secret so the relay keeps no records.
func relayID(secret string) string {
	sum := sha256.Sum256([]byte("cameramcp-relay-id:" + secret))
	return strings.ToLower(base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(sum[:]))[:relayIDLength]
}

// validSecret accepts 32 random bytes in unpadded base64url, as the phone generates them.
func validSecret(s string) bool {
	b, err := base64.RawURLEncoding.DecodeString(s)
	return err == nil && len(b) == 32
}

type issuer interface {
	// Issue returns the PEM chain (leaf first) for a CSR already checked by the relay.
	Issue(ctx context.Context, csr *x509.CertificateRequest) (chain []byte, notAfter time.Time, err error)
}

type relay struct {
	domain string // phones are <id>.<domain>
	port   int    // public port agents connect to
	issuer issuer
	budget *budget

	mu      sync.Mutex
	phones  map[string]*relayPhone
	pending map[string]*pendingStream
	conns   chan struct{}
	slots   chan struct{}
}

func newRelay(domain string, port int, is issuer, b *budget) *relay {
	return &relay{domain: domain, port: port, issuer: is, budget: b,
		phones: map[string]*relayPhone{}, pending: map[string]*pendingStream{},
		conns: make(chan struct{}, maxRelayConns), slots: make(chan struct{}, maxPhones)}
}

type relayPhone struct {
	id      string
	c       *websocket.Conn
	writeMu sync.Mutex
	streams atomic.Int32
	issuing atomic.Bool
}

func (p *relayPhone) send(ctx context.Context, v any) error {
	p.writeMu.Lock()
	defer p.writeMu.Unlock()
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	return wsjson.Write(ctx, p.c, v)
}

type pendingStream struct {
	id    string
	ready chan net.Conn
}

type relayHello struct {
	Secret string `json:"secret"`
	Stream string `json:"stream,omitempty"`
}

type relayMessage struct {
	Type string `json:"type"`
	CSR  string `json:"csr,omitempty"`
}

func (r *relay) host(id string) string { return id + "." + r.domain }

// MARK: phone control socket (/relay)

func (r *relay) serveControl(w http.ResponseWriter, req *http.Request) {
	select {
	case r.slots <- struct{}{}:
		defer func() { <-r.slots }()
	default:
		http.Error(w, "Relay is full", http.StatusServiceUnavailable)
		return
	}
	c, err := websocket.Accept(w, req, nil)
	if err != nil {
		return
	}
	defer c.CloseNow()
	c.SetReadLimit(64 << 10)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	var hello relayHello
	hctx, done := context.WithTimeout(ctx, 10*time.Second)
	err = wsjson.Read(hctx, c, &hello)
	done()
	if err != nil || !validSecret(hello.Secret) {
		c.Close(websocket.StatusPolicyViolation, "Invalid hello")
		return
	}
	p := &relayPhone{id: relayID(hello.Secret), c: c}
	r.mu.Lock()
	old := r.phones[p.id]
	r.phones[p.id] = p
	r.mu.Unlock()
	if old != nil {
		go old.c.Close(websocket.StatusPolicyViolation, "Replaced by a newer connection") // don't wait for the close handshake
	}
	defer func() {
		r.mu.Lock()
		if r.phones[p.id] == p {
			delete(r.phones, p.id)
		}
		r.mu.Unlock()
	}()
	if p.send(ctx, map[string]any{"type": "ready", "host": r.host(p.id), "port": r.port}) != nil {
		return
	}
	// Proxies (Cloudflare) drop sockets idle for 100 s; a ping also finds dead phones.
	go func() {
		t := time.NewTicker(25 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				pctx, done := context.WithTimeout(ctx, 15*time.Second)
				err := c.Ping(pctx)
				done()
				if err != nil {
					c.CloseNow()
					return
				}
			}
		}
	}()
	for {
		var m relayMessage
		if err := wsjson.Read(ctx, c, &m); err != nil {
			return
		}
		if m.Type == "cert" {
			go r.issue(ctx, p, m.CSR)
		}
	}
}

// MARK: certificates

func (r *relay) checkCSR(id, b64 string) (*x509.CertificateRequest, error) {
	der, err := base64.StdEncoding.DecodeString(b64)
	if err != nil || len(der) > 8<<10 {
		return nil, errors.New("The certificate request isn't valid base64 DER.")
	}
	csr, err := x509.ParseCertificateRequest(der)
	if err != nil || csr.CheckSignature() != nil {
		return nil, errors.New("The certificate request isn't validly signed.")
	}
	name := r.host(id)
	if len(csr.DNSNames) != 1 || csr.DNSNames[0] != name || (csr.Subject.CommonName != "" && csr.Subject.CommonName != name) ||
		len(csr.IPAddresses)+len(csr.EmailAddresses)+len(csr.URIs) > 0 {
		return nil, fmt.Errorf("The certificate request must name only %s.", name)
	}
	if pub, ok := csr.PublicKey.(*ecdsa.PublicKey); !ok || pub.Curve != elliptic.P256() {
		return nil, errors.New("The certificate key must be ECDSA P-256.")
	}
	return csr, nil
}

func (r *relay) issue(ctx context.Context, p *relayPhone, b64 string) {
	reply := func(v map[string]any) { v["type"] = "cert"; p.send(ctx, v) }
	if !p.issuing.CompareAndSwap(false, true) {
		return
	}
	defer p.issuing.Store(false)
	csr, err := r.checkCSR(p.id, b64)
	if err != nil {
		reply(map[string]any{"error": err.Error()})
		return
	}
	if err := r.budget.take(p.id); err != nil {
		reply(map[string]any{"error": err.Error()})
		return
	}
	ictx, cancel := context.WithTimeout(ctx, issueTimeout)
	defer cancel()
	chain, notAfter, err := r.issuer.Issue(ictx, csr)
	if err != nil {
		r.budget.refund(p.id)
		log.Printf("relay: certificate for %s failed: %v", p.id, err)
		reply(map[string]any{"error": "The certificate couldn't be issued. Try again later."})
		return
	}
	log.Printf("relay: issued certificate for %s until %s", p.id, notAfter.Format(time.DateOnly))
	reply(map[string]any{"chain": string(chain), "not_after": notAfter.Unix()})
}

// budget keeps clear of Let's Encrypt's limit of new certificates per domain and week, which
// the relay shares with every other site on the domain, and stops one phone from using it up.
type budget struct {
	mu       sync.Mutex
	perWeek  int
	perPhone int
	issued   []time.Time
	byPhone  map[string][]time.Time
	now      func() time.Time
}

func newBudget(perWeek, perPhone int) *budget {
	return &budget{perWeek: perWeek, perPhone: perPhone, byPhone: map[string][]time.Time{}, now: time.Now}
}

func recent(ts []time.Time, since time.Time) []time.Time {
	out := ts[:0]
	for _, t := range ts {
		if t.After(since) {
			out = append(out, t)
		}
	}
	return out
}

func (b *budget) take(id string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	now := b.now()
	since := now.Add(-7 * 24 * time.Hour)
	b.issued = recent(b.issued, since)
	mine := recent(b.byPhone[id], since)
	if len(mine) >= b.perPhone {
		b.byPhone[id] = mine
		return errors.New("This phone has requested too many certificates this week. Try again in a few days.")
	}
	if len(b.issued) >= b.perWeek {
		return errors.New("The relay has issued all of this week's certificates. Try again in a few days, or use Wi-Fi or Tailscale meanwhile.")
	}
	b.issued = append(b.issued, now)
	b.byPhone[id] = append(mine, now)
	return nil
}

func (b *budget) refund(id string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if n := len(b.issued); n > 0 {
		b.issued = b.issued[:n-1]
	}
	if n := len(b.byPhone[id]); n > 0 {
		b.byPhone[id] = b.byPhone[id][:n-1]
	}
}

// MARK: agent connections (public TLS port)

func (r *relay) serveTLS(ln net.Listener) error {
	for {
		conn, err := ln.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return err
			}
			time.Sleep(50 * time.Millisecond)
			continue
		}
		go r.route(conn)
	}
}

func (r *relay) route(conn net.Conn) {
	defer conn.Close()
	select {
	case r.conns <- struct{}{}:
		defer func() { <-r.conns }()
	default:
		return
	}
	conn.SetDeadline(time.Now().Add(10 * time.Second))
	name, hello, err := peekServerName(conn)
	if err != nil {
		return
	}
	id, ok := strings.CutSuffix(strings.ToLower(name), "."+r.domain)
	if !ok || !relayIDPattern.MatchString(id) {
		return
	}
	r.mu.Lock()
	p := r.phones[id]
	r.mu.Unlock()
	if p == nil { // the app isn't open; there's no certificate here to say so politely
		return
	}
	if p.streams.Add(1) > maxStreamsPerPhone {
		p.streams.Add(-1)
		return
	}
	defer p.streams.Add(-1)

	token := randomHex(16)
	ps := &pendingStream{id: id, ready: make(chan net.Conn, 1)}
	r.mu.Lock()
	r.pending[token] = ps
	r.mu.Unlock()
	defer func() {
		r.mu.Lock()
		delete(r.pending, token)
		r.mu.Unlock()
	}()
	if p.send(context.Background(), map[string]any{"type": "open", "stream": token}) != nil {
		return
	}
	var phone net.Conn
	select {
	case phone = <-ps.ready:
	case <-time.After(streamSetup):
		return
	}
	defer phone.Close()
	conn.SetDeadline(time.Time{})
	if _, err := phone.Write(hello); err != nil {
		return
	}
	splice(idleConn{conn}, idleConn{phone})
}

// MARK: phone data sockets (/relay/stream)

func (r *relay) serveStream(w http.ResponseWriter, req *http.Request) {
	c, err := websocket.Accept(w, req, nil)
	if err != nil {
		return
	}
	defer c.CloseNow()
	c.SetReadLimit(1 << 20)
	var hello relayHello
	hctx, done := context.WithTimeout(context.Background(), 10*time.Second)
	err = wsjson.Read(hctx, c, &hello)
	done()
	if err != nil || !validSecret(hello.Secret) {
		c.Close(websocket.StatusPolicyViolation, "Invalid hello")
		return
	}
	id := relayID(hello.Secret)
	r.mu.Lock()
	ps := r.pending[hello.Stream]
	if ps != nil && ps.id == id {
		delete(r.pending, hello.Stream)
	} else {
		ps = nil
	}
	r.mu.Unlock()
	if ps == nil {
		c.Close(websocket.StatusPolicyViolation, "Unknown stream")
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	nc := &notifyConn{Conn: websocket.NetConn(ctx, c, websocket.MessageBinary), closed: make(chan struct{})}
	ps.ready <- nc
	<-nc.closed
}

// MARK: plumbing

// peekServerName reads the TLS ClientHello and returns the requested server name and the
// bytes read, which must be replayed to the phone. Nothing is ever written to the client.
func peekServerName(conn net.Conn) (string, []byte, error) {
	var buf bytes.Buffer
	var name string
	errDone := errors.New("done")
	err := tls.Server(readOnlyConn{conn, io.TeeReader(conn, &buf)}, &tls.Config{
		GetConfigForClient: func(h *tls.ClientHelloInfo) (*tls.Config, error) {
			name = h.ServerName
			return nil, errDone
		},
	}).Handshake()
	if name == "" {
		if err == nil {
			err = errors.New("no server name")
		}
		return "", nil, err
	}
	return name, buf.Bytes(), nil
}

type readOnlyConn struct {
	net.Conn
	r io.Reader
}

func (c readOnlyConn) Read(p []byte) (int, error)  { return c.r.Read(p) }
func (c readOnlyConn) Write(p []byte) (int, error) { return 0, io.ErrClosedPipe }

// idleConn closes a stream nobody has used for a while.
type idleConn struct{ net.Conn }

func (c idleConn) Read(p []byte) (int, error) {
	c.Conn.SetReadDeadline(time.Now().Add(streamIdle))
	return c.Conn.Read(p)
}

type notifyConn struct {
	net.Conn
	once   sync.Once
	closed chan struct{}
}

func (c *notifyConn) Close() error {
	err := c.Conn.Close()
	c.once.Do(func() { close(c.closed) })
	return err
}

func splice(a, b net.Conn) {
	done := make(chan struct{}, 2)
	go func() { io.Copy(a, b); done <- struct{}{} }()
	go func() { io.Copy(b, a); done <- struct{}{} }()
	<-done
	a.Close()
	b.Close()
	<-done
}

func randomHex(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return hex.EncodeToString(b)
}
