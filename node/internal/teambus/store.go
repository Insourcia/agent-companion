package teambus

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// store keeps what must survive a restart, under <data>/bus:
//
//	outbox/<id>.json   items waiting for at least one recipient
//	events/<seq>.json  events not yet acknowledged by the daemon
//	seen.json          items already received, by sender, to drop retransmissions
//
// Each file is written to a temporary name then renamed: a crash leaves either
// the old content or the new one. Everything is 600 in a 700 directory.
type store struct {
	dir string
}

func openStore(dir string) (*store, error) {
	for _, d := range []string{dir, filepath.Join(dir, "outbox"), filepath.Join(dir, "events")} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			return nil, err
		}
	}
	return &store{dir: dir}, nil
}

func writeJSON(path string, v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// safeName: item IDs become file names, so only [a-zA-Z0-9_-] gets through.
func safeName(id string) bool {
	if id == "" || len(id) > 128 {
		return false
	}
	for _, r := range id {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '-' || r == '_') {
			return false
		}
	}
	return true
}

func (s *store) saveOutgoing(o *Outgoing) error {
	if !safeName(o.Item.ID) {
		return fmt.Errorf("invalid item id %q", o.Item.ID)
	}
	return writeJSON(filepath.Join(s.dir, "outbox", o.Item.ID+".json"), o)
}

func (s *store) deleteOutgoing(id string) {
	if safeName(id) {
		_ = os.Remove(filepath.Join(s.dir, "outbox", id+".json"))
	}
}

func (s *store) loadOutbox() (map[string]*Outgoing, error) {
	out := map[string]*Outgoing{}
	entries, err := os.ReadDir(filepath.Join(s.dir, "outbox"))
	if err != nil {
		return nil, err
	}
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		b, err := os.ReadFile(filepath.Join(s.dir, "outbox", e.Name()))
		if err != nil {
			return nil, err
		}
		var o Outgoing
		if err := json.Unmarshal(b, &o); err != nil || !safeName(o.Item.ID) {
			// A damaged file must not block the rest of the queue.
			continue
		}
		if o.Delivered == nil {
			o.Delivered = map[string]int64{}
		}
		out[o.Item.ID] = &o
	}
	return out, nil
}

func (s *store) saveEvent(e Event) error {
	return writeJSON(filepath.Join(s.dir, "events", strconv.FormatInt(e.Seq, 10)+".json"), e)
}

func (s *store) deleteEvent(seq int64) {
	_ = os.Remove(filepath.Join(s.dir, "events", strconv.FormatInt(seq, 10)+".json"))
}

func (s *store) loadEvents() ([]Event, error) {
	entries, err := os.ReadDir(filepath.Join(s.dir, "events"))
	if err != nil {
		return nil, err
	}
	var out []Event
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		b, err := os.ReadFile(filepath.Join(s.dir, "events", e.Name()))
		if err != nil {
			return nil, err
		}
		var ev Event
		if err := json.Unmarshal(b, &ev); err != nil {
			continue
		}
		out = append(out, ev)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Seq < out[j].Seq })
	return out, nil
}

func (s *store) loadSeen() (map[string]int64, error) {
	b, err := os.ReadFile(filepath.Join(s.dir, "seen.json"))
	if errors.Is(err, os.ErrNotExist) {
		return map[string]int64{}, nil
	}
	if err != nil {
		return nil, err
	}
	m := map[string]int64{}
	if err := json.Unmarshal(b, &m); err != nil {
		return map[string]int64{}, nil
	}
	return m, nil
}

func (s *store) saveSeen(m map[string]int64) error {
	return writeJSON(filepath.Join(s.dir, "seen.json"), m)
}
