package main

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

var id = strings.Repeat("a", 64)

func testBroker(t *testing.T, ttl time.Duration) (*broker, func(message) *websocket.Conn) {
	b := &broker{rooms: map[string]*room{}, slots: make(chan struct{}, 8), ttl: ttl}
	s := httptest.NewServer(b)
	t.Cleanup(s.Close)
	return b, func(m message) *websocket.Conn {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		defer cancel()
		c, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(s.URL, "http"), nil)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.CloseNow() })
		if err := wsjson.Write(ctx, c, m); err != nil {
			t.Fatal(err)
		}
		return c
	}
}

func expect(t *testing.T, c *websocket.Conn, key, want string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	var reply map[string]string
	err := wsjson.Read(ctx, c, &reply)
	if err != nil || len(reply) != 1 || reply[key] != want {
		t.Fatalf("got %v (%v), want %s=%s", reply, err, key, want)
	}
}

func rejected(t *testing.T, c *websocket.Conn) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
	defer cancel()
	if _, _, err := c.Read(ctx); websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("expected rejection, got %v", err)
	}
}

func TestPairOnce(t *testing.T) {
	_, join := testBroker(t, time.Minute)
	invite := message{Role: "browser", Room: id, Box: "encrypted offer"}
	scan := message{Role: "phone", Room: id}
	rejected(t, join(message{Role: "browser", Room: "invalid", Box: "x"}))
	browser := join(invite)
	expect(t, browser, "status", "ready")
	rejected(t, join(invite))
	phone := join(scan)
	expect(t, phone, "box", invite.Box)
	rejected(t, join(scan))
	if err := wsjson.Write(t.Context(), phone, message{Box: "encrypted answer"}); err != nil {
		t.Fatal(err)
	}
	expect(t, browser, "box", "encrypted answer")
	rejected(t, join(scan))
}

func TestCleanup(t *testing.T) {
	for _, action := range []string{"cancel", "expire"} {
		t.Run(action, func(t *testing.T) {
			ttl := time.Minute
			if action == "expire" {
				ttl = 250 * time.Millisecond
			}
			b, join := testBroker(t, ttl)
			c := join(message{Role: "browser", Room: id, Box: "offer"})
			expect(t, c, "status", "ready")
			if action == "cancel" {
				c.CloseNow()
			}
			deadline := time.Now().Add(2 * time.Second)
			for len(b.slots) > 0 && time.Now().Before(deadline) {
				time.Sleep(5 * time.Millisecond)
			}
			b.mu.Lock()
			remaining := len(b.rooms)
			b.mu.Unlock()
			if remaining != 0 || len(b.slots) > 0 {
				t.Fatal("pairing not released")
			}
			rejected(t, join(message{Role: "phone", Room: id}))
		})
	}
}

func TestPublicRoutes(t *testing.T) {
	h, err := site("../web", "cameramcp.example.invalid", nil)
	if err != nil {
		t.Fatal(err)
	}
	for path, status := range map[string]int{"/": 200, "/assets/peer.js": 200, "/assets/qrcode.js": 200, "/healthz": 204, "/web/": 404, "/main.go": 404, "/mcp": 404, "/ws": 404, "/camera.jpg": 404, "/api/status": 404} {
		res := httptest.NewRecorder()
		h.ServeHTTP(res, httptest.NewRequest(http.MethodGet, path, nil))
		if res.Code != status {
			t.Errorf("%s returned %d", path, res.Code)
		}
		if path == "/" {
			body, _ := io.ReadAll(res.Body)
			for _, want := range []string{`data-pairing="cameramcp.example.invalid"`, "/assets/peer.js", "/assets/qrcode.js"} {
				if !strings.Contains(string(body), want) {
					t.Errorf("missing %s", want)
				}
			}
		}
	}
}
