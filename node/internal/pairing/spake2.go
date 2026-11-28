// Package pairing brings a machine in (a team member, a second Mac) with an
// eight-word code.
// The first two words form the "nameplate" (to find each other through a relay
// or on the local network), the other six the password of a SPAKE2 exchange: an
// attacker gets a single guess per attempt, and the code never crosses the network.
package pairing

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"errors"
	"io"

	"github.com/gtank/ristretto255"
	"golang.org/x/crypto/hkdf"
)

// SPAKE2 over ristretto255 (RFC 9382, with M and N hashed to the group).

var (
	pointM = hashToGroup("agco pairing SPAKE2 M")
	pointN = hashToGroup("agco pairing SPAKE2 N")
)

func hashToGroup(s string) *ristretto255.Element {
	h := sha512.Sum512([]byte(s))
	return ristretto255.NewElement().FromUniformBytes(h[:])
}

func passwordScalar(password string) *ristretto255.Scalar {
	h := sha512.Sum512([]byte("agco pairing password|" + password))
	return ristretto255.NewScalar().FromUniformBytes(h[:])
}

func randomScalar() (*ristretto255.Scalar, error) {
	var b [64]byte
	if _, err := rand.Read(b[:]); err != nil {
		return nil, err
	}
	return ristretto255.NewScalar().FromUniformBytes(b[:]), nil
}

// Party is one side of the exchange. Side A is the machine that is already a member.
type Party struct {
	isA bool
	w   *ristretto255.Scalar
	x   *ristretto255.Scalar
	Msg []byte // message to send
}

// NewParty prepares one side of the exchange.
func NewParty(isA bool, password string) (*Party, error) {
	x, err := randomScalar()
	if err != nil {
		return nil, err
	}
	w := passwordScalar(password)
	mask := pointN
	if isA {
		mask = pointM
	}
	X := ristretto255.NewElement().ScalarBaseMult(x)
	X.Add(X, ristretto255.NewElement().ScalarMult(w, mask))
	return &Party{isA: isA, w: w, x: x, Msg: X.Encode(nil)}, nil
}

// Keys is what the exchange gives both sides.
type Keys struct {
	Session  [32]byte // encrypts what follows the exchange
	ConfirmA []byte   // A's proof
	ConfirmB []byte   // B's proof
}

// Finish derives the keys from the other side's message. context binds the
// exchange to both peer IDs (A then B).
func (p *Party) Finish(other []byte, context []byte) (*Keys, error) {
	Y := ristretto255.NewElement()
	if err := Y.Decode(other); err != nil {
		return nil, errors.New("invalid pairing message")
	}
	mask := pointM
	if p.isA {
		mask = pointN
	}
	Y.Subtract(Y, ristretto255.NewElement().ScalarMult(p.w, mask))
	K := ristretto255.NewElement().ScalarMult(p.x, Y)
	msgA, msgB := p.Msg, other
	if !p.isA {
		msgA, msgB = other, p.Msg
	}
	tr := sha256.New()
	for _, b := range [][]byte{context, msgA, msgB, K.Encode(nil), p.w.Encode(nil)} {
		var l [8]byte
		n := len(b)
		for i := 0; i < 8; i++ {
			l[i] = byte(n >> (8 * i))
		}
		tr.Write(l[:])
		tr.Write(b)
	}
	sum := tr.Sum(nil)
	r := hkdf.New(sha256.New, sum, nil, []byte("agco pairing keys"))
	var k Keys
	var ka, kb [32]byte
	if _, err := io.ReadFull(r, k.Session[:]); err != nil {
		return nil, err
	}
	if _, err := io.ReadFull(r, ka[:]); err != nil {
		return nil, err
	}
	if _, err := io.ReadFull(r, kb[:]); err != nil {
		return nil, err
	}
	k.ConfirmA = mac(ka[:], sum, "A")
	k.ConfirmB = mac(kb[:], sum, "B")
	return &k, nil
}

func mac(k, sum []byte, who string) []byte {
	m := hmac.New(sha256.New, k)
	m.Write([]byte(who))
	m.Write(sum)
	return m.Sum(nil)
}

// Equal compares two proofs in constant time.
func Equal(a, b []byte) bool { return hmac.Equal(a, b) }
