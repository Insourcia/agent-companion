package main

import (
	"bufio"
	"context"
	"fmt"
	"log"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/libp2p/go-libp2p/core/peer"
	ma "github.com/multiformats/go-multiaddr"
)

// Allowlist is the list of machines allowed on a private relay, read from a file
// (one peer ID per line, "#" starts a comment).
//
//   - Only listed machines hold a slot on the relay: only they can be reached
//     through it.
//   - Anyone can open a circuit to a listed machine. This is what lets a new,
//     still unknown Mac join with a code or a link. The node that receives the
//     circuit does the filtering (it admits only its fleet, or a pairing in
//     progress): a stranger gets no further than the handshake.
//   - Only listed machines put a rendezvous nameplate.
//
// Without a list, the relay is open (public version) and the per-circuit and
// per-address limits protect it.
type Allowlist struct {
	path    string
	mu      sync.RWMutex
	ids     map[peer.ID]struct{}
	modTime time.Time
}

// LoadAllowlist reads the list. An unreadable list at startup is an error: a
// private relay never starts open by accident.
func LoadAllowlist(path string) (*Allowlist, error) {
	a := &Allowlist{path: path}
	if _, err := a.Reload(); err != nil {
		return nil, err
	}
	return a, nil
}

func readPeerIDs(path string) (map[peer.ID]struct{}, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	ids := map[peer.ID]struct{}{}
	sc := bufio.NewScanner(f)
	n := 0
	for sc.Scan() {
		n++
		l := sc.Text()
		if i := strings.IndexByte(l, '#'); i >= 0 {
			l = l[:i]
		}
		fields := strings.Fields(l)
		if len(fields) == 0 {
			continue
		}
		id, err := peer.Decode(fields[0])
		if err != nil {
			return nil, fmt.Errorf("%s, line %d: unreadable peer ID", path, n)
		}
		ids[id] = struct{}{}
	}
	return ids, sc.Err()
}

// Reload rereads the file if it changed. On error, the previous list stays.
func (a *Allowlist) Reload() (bool, error) {
	st, err := os.Stat(a.path)
	if err != nil {
		return false, err
	}
	a.mu.RLock()
	unchanged := a.ids != nil && st.ModTime().Equal(a.modTime)
	a.mu.RUnlock()
	if unchanged {
		return false, nil
	}
	ids, err := readPeerIDs(a.path)
	if err != nil {
		return false, err
	}
	a.mu.Lock()
	a.ids, a.modTime = ids, st.ModTime()
	a.mu.Unlock()
	return true, nil
}

// Watch rereads the list at a regular interval. A receive on reload forces a
// reread (SIGHUP).
func (a *Allowlist) Watch(ctx context.Context, every time.Duration, reload <-chan struct{}) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-reload:
			a.mu.Lock()
			a.modTime = time.Time{}
			a.mu.Unlock()
		}
		changed, err := a.Reload()
		switch {
		case err != nil:
			log.Printf("allowlist %s: %v (the previous list stays in force)", a.path, err)
		case changed:
			log.Printf("allowlist reloaded, machines allowed: %d", a.Len())
		}
	}
}

func (a *Allowlist) Contains(p peer.ID) bool {
	a.mu.RLock()
	defer a.mu.RUnlock()
	_, ok := a.ids[p]
	return ok
}

func (a *Allowlist) Len() int {
	a.mu.RLock()
	defer a.mu.RUnlock()
	return len(a.ids)
}

// AllowReserve and AllowConnect make Allowlist the circuit v2 relay's ACL filter.
func (a *Allowlist) AllowReserve(p peer.ID, _ ma.Multiaddr) bool { return a.Contains(p) }

func (a *Allowlist) AllowConnect(_ peer.ID, _ ma.Multiaddr, dest peer.ID) bool {
	return a.Contains(dest)
}
