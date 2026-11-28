package main

import (
	"fmt"
	"sync/atomic"
	"time"

	pbv2 "github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/pb"
	relayv2 "github.com/libp2p/go-libp2p/p2p/protocol/circuitv2/relay"
)

// Mesure compte ce que fait le relais, sans rien noter des machines ni du contenu :
// combien de places tenues, de circuits ouverts, d'octets relayés. Le bilan
// périodique dit quand la petite machine gratuite ne suffit plus.
type Mesure struct {
	reservationsActives   atomic.Int64
	reservationsNouvelles atomic.Int64
	reservationsRefusees  atomic.Int64
	circuitsActifs        atomic.Int64
	circuitsOuverts       atomic.Int64
	circuitsRefuses       atomic.Int64
	octets                atomic.Int64
	actif                 atomic.Bool
}

var _ relayv2.MetricsTracer = (*Mesure)(nil)

func (m *Mesure) RelayStatus(enabled bool) { m.actif.Store(enabled) }

func (m *Mesure) ConnectionOpened() {
	m.circuitsOuverts.Add(1)
	m.circuitsActifs.Add(1)
}

func (m *Mesure) ConnectionClosed(time.Duration) { m.circuitsActifs.Add(-1) }

func (m *Mesure) ConnectionRequestHandled(st pbv2.Status) {
	if st != pbv2.Status_OK {
		m.circuitsRefuses.Add(1)
	}
}

func (m *Mesure) ReservationAllowed(renouvellement bool) {
	if !renouvellement {
		m.reservationsNouvelles.Add(1)
		m.reservationsActives.Add(1)
	}
}

func (m *Mesure) ReservationClosed(n int) { m.reservationsActives.Add(-int64(n)) }

func (m *Mesure) ReservationRequestHandled(st pbv2.Status) {
	if st != pbv2.Status_OK {
		m.reservationsRefusees.Add(1)
	}
}

func (m *Mesure) BytesTransferred(n int) { m.octets.Add(int64(n)) }

// Bilan rend la ligne du journal et remet à zéro les compteurs de la période.
func (m *Mesure) Bilan(pairs int) string {
	return fmt.Sprintf("bilan : places tenues %d (nouvelles %d, refusées %d) | circuits en cours %d (ouverts %d, refusés %d) | relayé %s | pairs connectés %d",
		m.reservationsActives.Load(), m.reservationsNouvelles.Swap(0), m.reservationsRefusees.Swap(0),
		m.circuitsActifs.Load(), m.circuitsOuverts.Swap(0), m.circuitsRefuses.Swap(0),
		taille(m.octets.Swap(0)), pairs)
}

func taille(n int64) string {
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1f Go", float64(n)/(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1f Mo", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.1f Ko", float64(n)/(1<<10))
	}
	return fmt.Sprintf("%d octets", n)
}
