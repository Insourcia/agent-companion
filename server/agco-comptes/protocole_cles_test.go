package main

// Clés d'époque côté Go, pour les tests du serveur : ils écrivent des entrées engagées et chaînées comme l'app, et
// vérifient qu'une enveloppe relayée par le serveur s'ouvre encore chez son destinataire. Le serveur lui-même ne
// voit jamais une clé d'époque.

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/hpke"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"slices"
	"sort"
	"strconv"
)

// --- Clés d'époque -------------------------------------------------------------

func subkey(epochKey []byte, usage, team string) []byte {
	k, err := hkdf.Key(sha256.New, epochKey, []byte(team), string(domain("agco/v1/usage", usage)), 32)
	if err != nil {
		panic(err) // longueur fixe : ne peut pas échouer
	}
	return k
}

// commitment : engagement d'une clé d'époque, écrit dans l'entrée signée qui ouvre l'époque (`EpochKey.commitment`).
func commitment(epochKey []byte, team string, epoch int) string {
	m := hmac.New(sha256.New, subkey(epochKey, "engagement", team))
	m.Write(domain("agco/v2/engagement", team, strconv.Itoa(epoch)))
	return hex.EncodeToString(m.Sum(nil))
}

// committed : la clé est-elle celle que le registre a engagée pour cette époque ?
func (s *teamState) committed(epoch int, key []byte) bool {
	c, ok := s.commitments[epoch]
	return ok && subtle.ConstantTimeCompare([]byte(c), []byte(commitment(key, s.team, epoch))) == 1
}

// gcmOpen ouvre une boîte AES-GCM au format combiné de CryptoKit : nonce (12) ‖ chiffré ‖ étiquette (16).
func gcmOpen(key, combined, aad []byte) ([]byte, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	g, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	if len(combined) < g.NonceSize()+g.Overhead() {
		return nil, errors.New("boîte trop courte")
	}
	return g.Open(nil, combined[:g.NonceSize()], combined[g.NonceSize():], aad)
}

// openEnvelope ouvre une enveloppe HPKE (P-256, HKDF-SHA256, AES-256-GCM) : base64(enc 65 octets ‖ chiffré).
func openEnvelope(blob string, priv hpke.PrivateKey, info []byte) ([]byte, error) {
	d, err := base64.StdEncoding.DecodeString(blob)
	if err != nil || len(d) <= 65 {
		return nil, errors.New("enveloppe illisible")
	}
	pt, err := hpke.Open(priv, hpke.HKDFSHA256(), hpke.AES256GCM(), info, d)
	if err != nil {
		return nil, errors.New("enveloppe impossible à ouvrir")
	}
	return pt, nil
}

// keyring ouvre les enveloppes de l'appareil, puis remonte les époques antérieures par les chaînes du registre.
// Aucune clé n'y entre sans reproduire l'engagement du registre pour son époque ; refused liste les époques dont
// l'enveloppe ou la chaîne mène à une autre clé.
func (s *teamState) keyring(envelopes map[int]string, device string, priv hpke.PrivateKey) (keys map[int][]byte, refused []int) {
	keys = map[int][]byte{}
	for e, blob := range envelopes {
		if e > s.epoch {
			continue
		}
		k, err := openEnvelope(blob, priv, domain("agco/v1/enveloppe", s.team, strconv.Itoa(e), device))
		if err != nil || len(k) != 32 {
			continue
		}
		if s.committed(e, k) {
			keys[e] = k
		} else {
			refused = append(refused, e)
		}
	}
	top := 0
	for e := range keys {
		top = max(top, e)
	}
	for e := top; e > 1; e-- {
		k, ok := keys[e]
		c, hasChain := s.chains[e]
		if _, known := keys[e-1]; known || !ok || !hasChain {
			continue
		}
		var prev []byte
		if box, err := base64.StdEncoding.DecodeString(c); err == nil {
			prev, _ = gcmOpen(subkey(k, "chaine", s.team), box, domain("agco/v1/chaine", s.team, strconv.Itoa(e-1)))
		}
		if len(prev) == 32 && s.committed(e-1, prev) {
			keys[e-1] = prev
		} else if !slices.Contains(refused, e-1) {
			refused = append(refused, e-1)
		}
	}
	sort.Ints(refused)
	return keys, refused
}
