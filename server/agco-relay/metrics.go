package main

import (
	"fmt"
	"sync/atomic"
	"time"

	pbv2 "github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/pb"
	relayv2 "github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/relay"
)

// Metrics counts what the relay does, without recording anything about the
// machines or the content: how many slots are held, circuits opened, bytes
// relayed. The periodic stats line tells when the small free machine is no
// longer enough.
type Metrics struct {
	reservationsActive  atomic.Int64
	reservationsNew     atomic.Int64
	reservationsRefused atomic.Int64
	circuitsActive      atomic.Int64
	circuitsOpened      atomic.Int64
	circuitsRefused     atomic.Int64
	bytes               atomic.Int64
	enabled             atomic.Bool
}

var _ relayv2.MetricsTracer = (*Metrics)(nil)

func (m *Metrics) RelayStatus(enabled bool) { m.enabled.Store(enabled) }

func (m *Metrics) ConnectionOpened() {
	m.circuitsOpened.Add(1)
	m.circuitsActive.Add(1)
}

func (m *Metrics) ConnectionClosed(time.Duration) { m.circuitsActive.Add(-1) }

func (m *Metrics) ConnectionRequestHandled(st pbv2.Status) {
	if st != pbv2.Status_OK {
		m.circuitsRefused.Add(1)
	}
}

func (m *Metrics) ReservationAllowed(isRenewal bool) {
	if !isRenewal {
		m.reservationsNew.Add(1)
		m.reservationsActive.Add(1)
	}
}

func (m *Metrics) ReservationClosed(n int) { m.reservationsActive.Add(-int64(n)) }

func (m *Metrics) ReservationRequestHandled(st pbv2.Status) {
	if st != pbv2.Status_OK {
		m.reservationsRefused.Add(1)
	}
}

func (m *Metrics) BytesTransferred(n int) { m.bytes.Add(int64(n)) }

// Stats returns the log line and resets the counters of the period.
func (m *Metrics) Stats(peers int) string {
	return fmt.Sprintf("stats: reservations active %d (new %d, refused %d) | circuits active %d (opened %d, refused %d) | relayed %s | connected peers %d",
		m.reservationsActive.Load(), m.reservationsNew.Swap(0), m.reservationsRefused.Swap(0),
		m.circuitsActive.Load(), m.circuitsOpened.Swap(0), m.circuitsRefused.Swap(0),
		byteSize(m.bytes.Swap(0)), peers)
}

func byteSize(n int64) string {
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1f GiB", float64(n)/(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MiB", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.1f KiB", float64(n)/(1<<10))
	}
	return fmt.Sprintf("%d bytes", n)
}
