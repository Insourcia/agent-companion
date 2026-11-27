package main

// Ce que l'app écrit, refait en Go pour les essais : entrées de registre au protocole v2 (`RegistryWriter`),
// enveloppes de clé, chaîne d'une époque à la précédente, contenus d'équipe scellés (`TeamSealed.seal`).

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/hpke"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"maps"
	"strconv"
	"testing"
)

func b64(b []byte) string { return base64.StdEncoding.EncodeToString(b) }

func randomKey() []byte {
	k := make([]byte, 32)
	_, _ = rand.Read(k)
	return k
}

// gcmSeal : boîte AES-GCM au format combiné de CryptoKit, nonce ‖ chiffré ‖ étiquette.
func gcmSeal(key, plaintext, aad []byte) []byte {
	block, err := aes.NewCipher(key)
	if err != nil {
		panic(err)
	}
	g, err := cipher.NewGCM(block)
	if err != nil {
		panic(err)
	}
	nonce := make([]byte, g.NonceSize())
	_, _ = rand.Read(nonce)
	return g.Seal(nonce, nonce, plaintext, aad)
}

// signP256 : signature ECDSA P-256 sur SHA-256, r ‖ s sur 64 octets, comme le Secure Enclave la rend à l'app.
func signP256(k *ecdsa.PrivateKey, msg []byte) []byte {
	h := sha256.Sum256(msg)
	r, s, err := ecdsa.Sign(rand.Reader, k, h[:])
	if err != nil {
		panic(err)
	}
	out := make([]byte, 64)
	r.FillBytes(out[:32])
	s.FillBytes(out[32:])
	return out
}

// sealEnvelope : enveloppe HPKE d'une clé d'époque pour un appareil.
func sealEnvelope(t testing.TB, team string, epoch int, dev registryDevice, key []byte) string {
	t.Helper()
	raw, err := base64.StdEncoding.DecodeString(dev.AgreementKey)
	if err != nil {
		t.Fatal(err)
	}
	pub, err := ecdh.P256().NewPublicKey(raw)
	if err != nil {
		t.Fatal(err)
	}
	pk, err := hpke.NewDHKEMPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	ct, err := hpke.Seal(pk, hpke.HKDFSHA256(), hpke.AES256GCM(), domain("agco/v1/enveloppe", team, strconv.Itoa(epoch), dev.ID), key)
	if err != nil {
		t.Fatal(err)
	}
	return b64(ct)
}

// sealChain : la clé de l'époque précédente, scellée sous celle de l'époque qui s'ouvre.
func sealChain(team string, epoch int, key, previous []byte) string {
	return b64(gcmSeal(subkey(key, "chaine", team), previous, domain("agco/v1/chaine", team, strconv.Itoa(epoch-1))))
}

// scribe tient la tête d'un registre d'essai et en écrit les entrées suivantes.
type scribe struct {
	t     testing.TB
	team  string
	seq   int
	head  string
	epoch int
	key   []byte // clé de l'époque en cours
}

// draft : une entrée signée, prête à déposer, avec les enveloppes qu'elle justifie.
type draft struct {
	raw       []byte
	sig       []byte
	epoch     int
	key       []byte // clé de l'époque que l'entrée ouvre, sinon nil
	envelopes map[string]string
}

func (d *draft) request() map[string]any {
	r := map[string]any{"entree": b64(d.raw), "signature": b64(d.sig)}
	if len(d.envelopes) > 0 {
		r["epoque"] = d.epoch
		r["enveloppes"] = d.envelopes
	}
	return r
}

func (d *draft) record(device string, seq int) registryRecord {
	return registryRecord{Seq: seq, Entry: b64(d.raw), Signature: b64(d.sig), Device: device}
}

// rawBody écrit un corps d'entrée : JSON sans séquence d'échappement, comme l'app.
func rawBody(fields map[string]any) []byte {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(fields); err != nil {
		panic(err)
	}
	return bytes.TrimSpace(buf.Bytes())
}

func (s *scribe) fields(author *mac, kind string, extra map[string]any) map[string]any {
	b := map[string]any{"v": 2, "equipe": s.team, "seq": s.seq + 1, "precedent": s.head, "type": kind, "auteur": author.id, "date": now()}
	maps.Copy(b, extra)
	return b
}

func (s *scribe) signed(author *mac, raw []byte) *draft {
	return &draft{raw: raw, sig: signP256(author.sign, raw), epoch: s.epoch}
}

func (s *scribe) entry(author *mac, kind string, extra map[string]any) *draft {
	return s.signed(author, rawBody(s.fields(author, kind, extra)))
}

// creation : première entrée, qui ouvre l'époque 1 et l'enveloppe pour l'appareil créateur.
func (s *scribe) creation(author *mac, email string) *draft {
	key := randomKey()
	d := s.entry(author, "creation", map[string]any{
		"appareils": []registryDevice{author.device()}, "adresses": map[string]string{author.acc: email},
		"admins": []string{author.acc}, "epoque": 1, "engagement": commitment(key, s.team, 1)})
	d.epoch, d.key = 1, key
	d.envelopes = map[string]string{author.id: sealEnvelope(s.t, s.team, 1, author.device(), key)}
	return d
}

// add : inscrit un appareil ; email est l'adresse de son compte s'il entre dans l'équipe, "" s'il y est déjà.
func (s *scribe) add(author *mac, dev registryDevice, email string) *draft {
	extra := map[string]any{"appareils": []registryDevice{dev}}
	if email != "" {
		extra["adresses"] = map[string]string{dev.Account: email}
	}
	d := s.entry(author, "ajout", extra)
	d.envelopes = map[string]string{dev.ID: sealEnvelope(s.t, s.team, s.epoch, dev, s.key)}
	return d
}

// remove : retire des comptes et ouvre l'époque suivante pour les appareils qui restent.
func (s *scribe) remove(author *mac, accounts []string, remaining ...registryDevice) *draft {
	key, e := randomKey(), s.epoch+1
	d := s.entry(author, "retrait", map[string]any{"comptes_retires": accounts, "epoque": e,
		"engagement": commitment(key, s.team, e), "chaine": sealChain(s.team, e, key, s.key)})
	d.epoch, d.key = e, key
	d.envelopes = map[string]string{}
	for _, dev := range remaining {
		d.envelopes[dev.ID] = sealEnvelope(s.t, s.team, e, dev, key)
	}
	return d
}

func (s *scribe) role(author *mac, account string, admin bool) *draft {
	return s.entry(author, "role", map[string]any{"role": map[string]any{"compte": account, "admin": admin}})
}

// accepted : le serveur a pris l'entrée, la tête avance.
func (s *scribe) accepted(d *draft) {
	sum := sha256.Sum256(d.raw)
	s.seq, s.head = s.seq+1, hex.EncodeToString(sum[:])
	if d.key != nil {
		s.epoch, s.key = d.epoch, d.key
	}
}

func (m *mac) device() registryDevice {
	return registryDevice{ID: m.id, Account: m.acc, AgreementKey: x963(m.agree), SigningKey: x963(m.sign)}
}

// hpkeKey : la clé d'accord de l'appareil, pour ouvrir ses enveloppes.
func (m *mac) hpkeKey(t testing.TB) hpke.PrivateKey {
	t.Helper()
	k, err := m.agree.ECDH()
	if err != nil {
		t.Fatal(err)
	}
	priv, err := hpke.NewDHKEMPrivateKey(k)
	if err != nil {
		t.Fatal(err)
	}
	return priv
}
