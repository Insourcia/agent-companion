package pairing

import (
	"bufio"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"time"

	"github.com/libp2p/go-libp2p/core/network"
	"golang.org/x/crypto/nacl/secretbox"
)

// Proto is the libp2p pairing protocol, spoken only between nodes.
const Proto = "/agco/pairing/1"

// ErrWrongCode: the other side does not have the same code.
var ErrWrongCode = errors.New("wrong pairing code")

// ErrOtherNameplate: the machine we reached is waiting for another nameplate.
var ErrOtherNameplate = errors.New("this machine is not waiting for this nameplate")

// Newcomer describes the machine that joins.
type Newcomer struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	System string `json:"system"`
}

type msgB1 struct {
	Nameplate string `json:"nameplate"`
	Msg       []byte `json:"msg"`
}
type msgA1 struct {
	Msg     []byte `json:"msg,omitempty"`
	Confirm []byte `json:"confirm,omitempty"`
	Error   string `json:"error,omitempty"`
}
type msgB2 struct {
	Confirm []byte   `json:"confirm"`
	Info    Newcomer `json:"info"`
	// Sealed: the newcomer's payload (its public keys, its name), encrypted with
	// the session key. Empty for a plain second Mac.
	Sealed []byte `json:"sealed,omitempty"`
}
type msgA2 struct {
	Sealed []byte `json:"sealed,omitempty"`
	Error  string `json:"error,omitempty"`
}

// Error codes carried in msgA1 and msgA2.
const (
	errCodeNameplate = "nameplate"
	errCodeCode      = "code"
)

func exchangeContext(a, b string) []byte { return []byte("agco/1|" + a + "|" + b) }

// Welcome runs side A (the machine that is already a member) on an incoming
// stream. choose returns the code of the invitation that the received nameplate
// designates (several links can be open at once). accept receives the
// authenticated newcomer and the payload it hands over (its keys, for example),
// and returns the payload to hand back (the team registry), then encrypted with
// the session key.
func Welcome(s network.Stream, choose func(nameplate string) (Code, bool), accept func(n Newcomer, payload []byte) ([]byte, error)) (*Newcomer, error) {
	defer s.Close()
	_ = s.SetDeadline(time.Now().Add(exchangeTimeout))
	r := bufio.NewReader(s)
	enc := json.NewEncoder(s)
	var b1 msgB1
	if err := readMessage(r, &b1); err != nil {
		return nil, err
	}
	code, ok := choose(b1.Nameplate)
	if !ok {
		_ = enc.Encode(msgA1{Error: errCodeNameplate})
		return nil, ErrOtherNameplate
	}
	a, err := NewParty(true, code.Password)
	if err != nil {
		return nil, err
	}
	idA, idB := s.Conn().LocalPeer().String(), s.Conn().RemotePeer().String()
	keys, err := a.Finish(b1.Msg, exchangeContext(idA, idB))
	if err != nil {
		return nil, err
	}
	if err := enc.Encode(msgA1{Msg: a.Msg, Confirm: keys.ConfirmA}); err != nil {
		return nil, err
	}
	var b2 msgB2
	if err := readMessage(r, &b2); err != nil {
		return nil, err
	}
	if !Equal(b2.Confirm, keys.ConfirmB) {
		_ = enc.Encode(msgA2{Error: errCodeCode})
		return nil, ErrWrongCode
	}
	b2.Info.ID = idB // the ID comes from the authenticated channel, not from the message
	var received []byte
	if len(b2.Sealed) > 0 {
		if received, err = unseal(b2.Sealed, &keys.Session); err != nil {
			_ = enc.Encode(msgA2{Error: "unreadable payload"})
			return nil, err
		}
	}
	payload, err := accept(b2.Info, received)
	if err != nil {
		_ = enc.Encode(msgA2{Error: err.Error()})
		return nil, err
	}
	sealed, err := seal(payload, &keys.Session)
	if err != nil {
		return nil, err
	}
	if err := enc.Encode(msgA2{Sealed: sealed}); err != nil {
		return nil, err
	}
	return &b2.Info, nil
}

// exchangeTimeout bounds a pairing end to end. The inviting machine may wait up
// to HandoverTimeout for its daemon to prepare the payload.
const exchangeTimeout = 90 * time.Second

// HandoverTimeout: time given to the inviting machine's daemon to prepare the
// newcomer's payload (add its keys to the registry and sign it).
const HandoverTimeout = 30 * time.Second

func seal(m []byte, k *[32]byte) ([]byte, error) {
	var n [24]byte
	if _, err := rand.Read(n[:]); err != nil {
		return nil, err
	}
	return secretbox.Seal(n[:], m, &n, k), nil
}

func unseal(b []byte, k *[32]byte) ([]byte, error) {
	if len(b) < 24 {
		return nil, errors.New("sealed payload too short")
	}
	var n [24]byte
	copy(n[:], b[:24])
	out, ok := secretbox.Open(nil, b[24:], &n, k)
	if !ok {
		return nil, ErrWrongCode
	}
	return out, nil
}

// Join runs side B (the machine that joins) on an outgoing stream to A. payload
// goes to A encrypted once both sides have checked the code. Returns the
// decrypted payload handed over by A.
func Join(s network.Stream, code Code, info Newcomer, payload []byte) ([]byte, error) {
	defer s.Close()
	_ = s.SetDeadline(time.Now().Add(exchangeTimeout))
	r := bufio.NewReader(s)
	enc := json.NewEncoder(s)
	b, err := NewParty(false, code.Password)
	if err != nil {
		return nil, err
	}
	if err := enc.Encode(msgB1{Nameplate: code.Nameplate, Msg: b.Msg}); err != nil {
		return nil, err
	}
	var a1 msgA1
	if err := readMessage(r, &a1); err != nil {
		return nil, err
	}
	if a1.Error == errCodeNameplate {
		return nil, ErrOtherNameplate
	}
	if a1.Error != "" {
		return nil, errors.New(a1.Error)
	}
	idA, idB := s.Conn().RemotePeer().String(), s.Conn().LocalPeer().String()
	keys, err := b.Finish(a1.Msg, exchangeContext(idA, idB))
	if err != nil {
		return nil, err
	}
	if !Equal(a1.Confirm, keys.ConfirmA) {
		return nil, ErrWrongCode
	}
	b2 := msgB2{Confirm: keys.ConfirmB, Info: info}
	if len(payload) > 0 {
		if b2.Sealed, err = seal(payload, &keys.Session); err != nil {
			return nil, err
		}
	}
	if err := enc.Encode(b2); err != nil {
		return nil, err
	}
	var a2 msgA2
	if err := readMessage(r, &a2); err != nil {
		return nil, err
	}
	if a2.Error == errCodeCode {
		return nil, ErrWrongCode
	}
	if a2.Error != "" {
		return nil, errors.New(a2.Error)
	}
	return unseal(a2.Sealed, &keys.Session)
}

// maxMessageSize bounds one protocol line: a team registry fits in a few tens of
// KB, and an unknown machine must not be able to grow memory without bound while
// a link is open.
const maxMessageSize = 4 << 20

func readMessage(r *bufio.Reader, v any) error {
	var b []byte
	for {
		chunk, err := r.ReadSlice('\n')
		b = append(b, chunk...)
		if len(b) > maxMessageSize {
			return errors.New("pairing message too long")
		}
		if err == nil {
			break
		}
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		if errors.Is(err, io.EOF) && len(b) > 0 {
			break
		}
		return err
	}
	return json.Unmarshal(b, v)
}
