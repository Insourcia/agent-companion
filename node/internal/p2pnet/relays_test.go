package p2pnet

import (
	"strings"
	"testing"
)

// The swarm skips a WebSocket address when a raw TCP address shares its port,
// so the default relays must not list both on 443.
func TestDefaultRelaysDialWebSocketOn443(t *testing.T) {
	var wss, rawTCP443 bool
	for _, a := range DefaultRelays {
		if strings.Contains(a, "/tcp/443/tls/ws/") {
			wss = true
		}
		if strings.Contains(a, "/tcp/443/p2p/") {
			rawTCP443 = true
		}
	}
	if !wss || rawTCP443 {
		t.Fatalf("secure WebSocket listed: %v, raw TCP on 443 listed: %v", wss, rawTCP443)
	}
}
