// CameraMCP serves the browser and pairs it with an iPhone. Each room transfers
// exactly one encrypted WebRTC offer and answer. No media or control transport.
// With -relay-addr it also relays agents' end-to-end encrypted MCP connections to
// phones (see relay.go).
package main

import (
	"bytes"
	"context"
	"embed"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"golang.org/x/crypto/acme"
)

//go:embed assets
var assets embed.FS

const lifetime = 2 * time.Minute
const maxConnections = 256

var roomID = regexp.MustCompile("^[a-f0-9]{64}$")

type room struct {
	offer  string
	answer chan string
}

type broker struct {
	mu    sync.Mutex
	rooms map[string]*room
	slots chan struct{}
	ttl   time.Duration
}

type message struct {
	Role string `json:"role"`
	Room string `json:"room"`
	Box  string `json:"box"`
}

func read(ctx context.Context, c *websocket.Conn) (message, error) {
	var m message
	typ, data, err := c.Read(ctx)
	if err != nil || typ != websocket.MessageText || json.Unmarshal(data, &m) != nil {
		return m, fmt.Errorf("expected JSON")
	}
	return m, nil
}

func write(ctx context.Context, c *websocket.Conn, value map[string]string) error {
	data, _ := json.Marshal(value)
	return c.Write(ctx, websocket.MessageText, data)
}

func (b *broker) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	select {
	case b.slots <- struct{}{}:
		defer func() { <-b.slots }()
	default:
		http.Error(w, "All pairing slots are busy", http.StatusServiceUnavailable)
		return
	}
	// Default same-host origin check for browsers. Native clients omit Origin.
	c, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer c.CloseNow()
	c.SetReadLimit(64 << 10)
	ctx, cancel := context.WithTimeout(r.Context(), b.ttl)
	defer cancel()
	handshake, done := context.WithTimeout(ctx, 8*time.Second)
	m, err := read(handshake, c)
	done()
	if err != nil || !roomID.MatchString(m.Room) {
		c.Close(websocket.StatusPolicyViolation, "Invalid pairing request")
		return
	}
	switch m.Role {
	case "browser":
		if m.Box == "" {
			return
		}
		reg := &room{offer: m.Box, answer: make(chan string, 1)}
		b.mu.Lock()
		_, taken := b.rooms[m.Room]
		if !taken {
			b.rooms[m.Room] = reg
		}
		b.mu.Unlock()
		if taken {
			c.Close(websocket.StatusPolicyViolation, "Room in use")
			return
		}
		defer func() {
			b.mu.Lock()
			if b.rooms[m.Room] == reg {
				delete(b.rooms, m.Room)
			}
			b.mu.Unlock()
		}()
		if write(ctx, c, map[string]string{"status": "ready"}) != nil {
			return
		}
		closed := c.CloseRead(ctx)
		select {
		case answer := <-reg.answer:
			if write(ctx, c, map[string]string{"box": answer}) == nil {
				c.Close(websocket.StatusNormalClosure, "Paired")
			}
		case <-closed.Done(): // browser cancelled or timed out
		}
	case "phone":
		b.mu.Lock()
		reg := b.rooms[m.Room]
		delete(b.rooms, m.Room) // a scan consumes the invitation
		b.mu.Unlock()
		if reg == nil {
			c.Close(websocket.StatusPolicyViolation, "Code expired or used")
			return
		}
		if write(ctx, c, map[string]string{"box": reg.offer}) != nil {
			return
		}
		answer, err := read(ctx, c)
		if err != nil || answer.Box == "" {
			return
		}
		reg.answer <- answer.Box
		c.Close(websocket.StatusNormalClosure, "Paired")
	default:
		c.Close(websocket.StatusPolicyViolation, "Unknown role")
	}
}

func site(root, host string, rl *relay) (http.Handler, error) {
	mux := http.NewServeMux()
	if rl != nil {
		mux.HandleFunc("GET /relay", rl.serveControl)
		mux.HandleFunc("GET /relay/stream", rl.serveStream)
	}
	mux.Handle("/signal", &broker{rooms: make(map[string]*room), slots: make(chan struct{}, maxConnections), ttl: lifetime})
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) })
	mux.Handle("GET /assets/", http.FileServerFS(assets))
	// Serve only browser assets. The repository, pairing keys, logs and captures
	// are never a document root. The existing local hubs still use the original HTML.
	for _, name := range strings.Fields("index.html app.js devices.js icons.js net.js studio.js studio.css style.css lake.jpg mark.svg") {
		data, err := os.ReadFile(filepath.Join(root, name))
		if err != nil {
			return nil, err
		}
		if name == "index.html" {
			html := strings.Replace(string(data), "<html ", `<html data-pairing="`+host+`" `, 1)
			html = strings.Replace(html, `<script src="studio.js">`, `<script src="/assets/qrcode.js"></script><script src="/assets/peer.js"></script><script src="studio.js">`, 1)
			data = []byte(html)
		}
		serve := func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "no-cache")
			http.ServeContent(w, r, name, time.Time{}, bytes.NewReader(data))
		}
		mux.HandleFunc("GET /"+name, serve)
		if name == "index.html" {
			mux.HandleFunc("GET /{$}", serve)
		}
	}
	return mux, nil
}

func main() {
	root := flag.String("web", "../web", "directory containing CameraMCP browser files")
	port := flag.Int("port", 8787, "loopback port for the hosted studio behind a reverse proxy")
	lan := flag.String("lan-ip", "", "private IPv4 of this Mac for local testing (exposes port 8787 to your LAN)")
	relayAddr := flag.String("relay-addr", "", "public address for agents' relayed MCP connections, e.g. 203.0.113.10:443 (empty: relay off)")
	relayDomain := flag.String("relay-domain", "cameramcp.example.invalid", "phones are named <id>.<relay-domain>")
	relayPort := flag.Int("relay-port", 0, "public port agents use, if it differs from -relay-addr's")
	acmeDir := flag.String("acme-directory", acme.LetsEncryptURL, "ACME directory for phone certificates")
	zone := flag.String("dns-zone", "example.invalid", "Cloudflare zone holding the relay domain")
	weekly := flag.Int("cert-budget", 40, "new phone certificates allowed per week (Let's Encrypt allows 50 per domain)")
	devCA := flag.String("relay-dev-ca", "", "testing only: issue phone certificates from a private CA and write its PEM here")
	flag.Parse()
	if *port < 1 || *port > 65535 || (*lan != "" && *port != 8787) {
		log.Fatal("Use a port from 1 to 65535. LAN pairing requires port 8787.")
	}
	addr, host := fmt.Sprintf("127.0.0.1:%d", *port), "cameramcp.example.invalid"
	if *lan != "" {
		ip, err := netip.ParseAddr(*lan)
		if err != nil || !ip.Is4() || (!ip.IsPrivate() && !ip.IsLoopback()) {
			log.Fatal("Use the Mac's private IPv4 address")
		}
		host = ip.String()
		if !ip.IsLoopback() {
			addr = "0.0.0.0:8787"
		}
	}
	var rl *relay
	if *relayAddr != "" {
		rl = startRelay(*relayAddr, *relayDomain, *relayPort, *acmeDir, *zone, *weekly, *devCA)
	}
	handler, err := site(*root, host, rl)
	if err != nil {
		log.Fatal(err)
	}
	server := &http.Server{Addr: addr, Handler: handler, ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 16384}
	listener, err := net.Listen("tcp", addr)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("CameraMCP on %s, QR signaling host %s", addr, host)
	log.Fatal(server.Serve(listener))
}

func startRelay(addr, domain string, port int, directory, zone string, weekly int, devCA string) *relay {
	var is issuer
	if devCA != "" {
		d, err := newDevIssuer()
		if err != nil {
			log.Fatal(err)
		}
		if err := os.WriteFile(devCA, d.caPEM, 0o644); err != nil {
			log.Fatal(err)
		}
		is = d
	} else {
		token := os.Getenv("CLOUDFLARE_API_TOKEN")
		if token == "" {
			log.Fatal("The relay needs CLOUDFLARE_API_TOKEN (Zone · DNS · Edit) to obtain phone certificates.")
		}
		state := os.Getenv("STATE_DIRECTORY") // set by systemd's StateDirectory=
		if state == "" {
			state = "."
		}
		a, err := newACMEIssuer(directory, state, newCloudflareDNS(token, zone))
		if err != nil {
			log.Fatal(err)
		}
		is = a
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		log.Fatal(err)
	}
	if port == 0 {
		port = ln.Addr().(*net.TCPAddr).Port
	}
	rl := newRelay(domain, port, is, newBudget(weekly, 3))
	go func() { log.Fatal(rl.serveTLS(ln)) }()
	log.Printf("Relay for *.%s on %s", domain, ln.Addr())
	return rl
}
