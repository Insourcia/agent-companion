package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

// Store garde ce que le serveur a le droit de connaître : comptes (e-mail),
// appareils (clés publiques, empreinte du jeton), équipes (clé du compte NATS),
// membres, invitations, registre signé et enveloppes de clés. Jamais un
// contenu en clair : les données des équipes vivent chiffrées dans NATS.
type Store struct{ db *sql.DB }

var ErrNotFound = errors.New("introuvable")

const schema = `
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS comptes (
  id TEXT PRIMARY KEY, email TEXT NOT NULL UNIQUE, cree INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS codes (
  email TEXT PRIMARY KEY, empreinte TEXT NOT NULL, expire INTEGER NOT NULL,
  essais INTEGER NOT NULL DEFAULT 0, envoye INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS appareils (
  id TEXT PRIMARY KEY, compte TEXT NOT NULL REFERENCES comptes(id),
  nom TEXT NOT NULL, cle_accord TEXT NOT NULL, cle_signature TEXT NOT NULL,
  jeton TEXT NOT NULL UNIQUE, cree INTEGER NOT NULL, revoque INTEGER);
CREATE TABLE IF NOT EXISTS equipes (
  id TEXT PRIMARY KEY, nom TEXT NOT NULL, graine TEXT NOT NULL,
  createur TEXT NOT NULL REFERENCES comptes(id), cree INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS membres (
  equipe TEXT NOT NULL REFERENCES equipes(id), compte TEXT NOT NULL REFERENCES comptes(id),
  role TEXT NOT NULL CHECK (role IN ('admin','membre')), depuis INTEGER NOT NULL,
  PRIMARY KEY (equipe, compte));
CREATE TABLE IF NOT EXISTS invitations (
  id TEXT PRIMARY KEY, equipe TEXT NOT NULL REFERENCES equipes(id), email TEXT NOT NULL,
  empreinte_secret TEXT NOT NULL, par TEXT NOT NULL, cree INTEGER NOT NULL, expire INTEGER NOT NULL,
  appareil TEXT, preuve TEXT, close INTEGER);
CREATE TABLE IF NOT EXISTS registre (
  equipe TEXT NOT NULL REFERENCES equipes(id), seq INTEGER NOT NULL,
  precedent TEXT NOT NULL, empreinte TEXT NOT NULL, entree TEXT NOT NULL,
  signature TEXT NOT NULL, appareil TEXT NOT NULL, cree INTEGER NOT NULL,
  PRIMARY KEY (equipe, seq));
CREATE TABLE IF NOT EXISTS enveloppes (
  equipe TEXT NOT NULL REFERENCES equipes(id), epoque INTEGER NOT NULL,
  appareil TEXT NOT NULL, contenu TEXT NOT NULL, cree INTEGER NOT NULL,
  PRIMARY KEY (equipe, epoque, appareil));
CREATE TABLE IF NOT EXISTS emis (
  cle TEXT PRIMARY KEY, equipe TEXT NOT NULL, appareil TEXT NOT NULL, expire INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS revoques (
  equipe TEXT NOT NULL, cle TEXT NOT NULL, depuis INTEGER NOT NULL, expire INTEGER NOT NULL,
  PRIMARY KEY (equipe, cle));
`

func openStore(path string) (*Store, error) {
	db, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	if _, err := db.Exec(schema); err != nil {
		return nil, fmt.Errorf("schéma : %w", err)
	}
	return &Store{db: db}, nil
}

func (s *Store) Close() error { return s.db.Close() }

func now() int64 { return time.Now().UnixMilli() }

func randomID(prefix string) string {
	b := make([]byte, 12)
	_, _ = rand.Read(b)
	return prefix + strings.ToLower(base64.RawURLEncoding.EncodeToString(b))
}

func randomToken() string {
	b := make([]byte, 32)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func digest(s string) string {
	h := sha256.Sum256([]byte(s))
	return hex.EncodeToString(h[:])
}

// --- Comptes et codes -------------------------------------------------------

type Account struct {
	ID    string `json:"id"`
	Email string `json:"email"`
}

func normalizeEmail(e string) string { return strings.ToLower(strings.TrimSpace(e)) }

func (s *Store) accountByEmail(email string) (*Account, error) {
	var a Account
	err := s.db.QueryRow(`SELECT id, email FROM comptes WHERE email = ?`, email).Scan(&a.ID, &a.Email)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	return &a, err
}

func (s *Store) accountByID(id string) (*Account, error) {
	var a Account
	err := s.db.QueryRow(`SELECT id, email FROM comptes WHERE id = ?`, id).Scan(&a.ID, &a.Email)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	return &a, err
}

func (s *Store) ensureAccount(email string) (*Account, error) {
	if a, err := s.accountByEmail(email); err == nil {
		return a, nil
	} else if !errors.Is(err, ErrNotFound) {
		return nil, err
	}
	a := &Account{ID: randomID("c_"), Email: email}
	_, err := s.db.Exec(`INSERT INTO comptes (id, email, cree) VALUES (?, ?, ?)`, a.ID, a.Email, now())
	return a, err
}

func (s *Store) hasPendingInvitation(email string) (bool, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM invitations WHERE email = ? AND close IS NULL AND expire > ?`, email, now()).Scan(&n)
	return n > 0, err
}

// codeEvery : délai entre deux codes pour une même adresse. Un tiers qui redemande sans cesse un code pour
// l'adresse de quelqu'un ne lui remplace le sien qu'à ce rythme : il garde une minute pour le saisir.
const codeEvery = time.Minute

// putCode remplace le code en cours. Refuse un nouvel envoi moins d'une minute
// après le précédent, et tant qu'un code dont les essais sont épuisés n'a pas
// expiré : sans cela, redemander un code rendrait cinq essais à chaque fois,
// sans jamais de blocage.
func (s *Store) putCode(email, code string, ttl time.Duration) error {
	var sent, exp int64
	var tries int
	err := s.db.QueryRow(`SELECT envoye, expire, essais FROM codes WHERE email = ?`, email).Scan(&sent, &exp, &tries)
	if err == nil && now()-sent < codeEvery.Milliseconds() {
		return errTooSoon
	}
	if err == nil && tries >= maxAttempts && exp > now() {
		return errLocked
	}
	_, err = s.db.Exec(`INSERT INTO codes (email, empreinte, expire, essais, envoye) VALUES (?, ?, ?, 0, ?)
		ON CONFLICT(email) DO UPDATE SET empreinte = excluded.empreinte, expire = excluded.expire, essais = 0, envoye = excluded.envoye`,
		email, digest(email+":"+code), now()+ttl.Milliseconds(), now())
	return err
}

var (
	errTooSoon  = errors.New("code déjà envoyé il y a moins d'une minute")
	errBadCode  = errors.New("code invalide ou expiré")
	errTooMany  = errors.New("trop d'essais : demander un nouveau code quand celui-ci aura expiré")
	errLocked   = errors.New("trop d'essais sur le code précédent : attendre son expiration")
	maxAttempts = 5
)

// checkCode consomme le code s'il est bon ; cinq essais au plus.
func (s *Store) checkCode(email, code string) error {
	// L'essai est compté avant la comparaison, en une seule requête : des appels
	// simultanés ne lisent pas tous le même compteur.
	var h string
	var exp int64
	err := s.db.QueryRow(`UPDATE codes SET essais = essais + 1 WHERE email = ? AND essais < ? RETURNING empreinte, expire`,
		email, maxAttempts).Scan(&h, &exp)
	if errors.Is(err, sql.ErrNoRows) {
		var n int
		if err := s.db.QueryRow(`SELECT COUNT(*) FROM codes WHERE email = ?`, email).Scan(&n); err != nil {
			return err
		}
		if n > 0 {
			return errTooMany
		}
		return errBadCode
	}
	if err != nil {
		return err
	}
	if exp < now() || subtle.ConstantTimeCompare([]byte(h), []byte(digest(email+":"+code))) != 1 {
		return errBadCode
	}
	// Un code ne sert qu'une fois, même présenté deux fois en même temps.
	res, err := s.db.Exec(`DELETE FROM codes WHERE email = ? AND empreinte = ?`, email, h)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return errBadCode
	}
	return nil
}

// --- Appareils --------------------------------------------------------------

type Device struct {
	ID           string `json:"id"`
	Account      string `json:"compte"`
	Name         string `json:"nom"`
	AgreementKey string `json:"cle_accord"`
	SigningKey   string `json:"cle_signature"`
	Created      int64  `json:"cree"`
	Revoked      *int64 `json:"revoque,omitempty"`
}

func (s *Store) addDevice(account, name, agreement, signing string) (*Device, string, error) {
	d := &Device{ID: randomID("a_"), Account: account, Name: name, AgreementKey: agreement, SigningKey: signing, Created: now()}
	token := randomToken()
	_, err := s.db.Exec(`INSERT INTO appareils (id, compte, nom, cle_accord, cle_signature, jeton, cree) VALUES (?, ?, ?, ?, ?, ?, ?)`,
		d.ID, d.Account, d.Name, d.AgreementKey, d.SigningKey, digest(token), d.Created)
	return d, token, err
}

func scanDevice(row interface{ Scan(...any) error }) (*Device, error) {
	var d Device
	var rev sql.NullInt64
	err := row.Scan(&d.ID, &d.Account, &d.Name, &d.AgreementKey, &d.SigningKey, &d.Created, &rev)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if rev.Valid {
		d.Revoked = &rev.Int64
	}
	return &d, err
}

const deviceCols = `id, compte, nom, cle_accord, cle_signature, cree, revoque`

func (s *Store) deviceByToken(token string) (*Device, error) {
	d, err := scanDevice(s.db.QueryRow(`SELECT `+deviceCols+` FROM appareils WHERE jeton = ?`, digest(token)))
	if err != nil {
		return nil, err
	}
	if d.Revoked != nil {
		return nil, ErrNotFound
	}
	return d, nil
}

func (s *Store) deviceByID(id string) (*Device, error) {
	return scanDevice(s.db.QueryRow(`SELECT `+deviceCols+` FROM appareils WHERE id = ?`, id))
}

func (s *Store) devicesOf(account string) ([]Device, error) {
	rows, err := s.db.Query(`SELECT `+deviceCols+` FROM appareils WHERE compte = ? AND revoque IS NULL ORDER BY cree`, account)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Device
	for rows.Next() {
		d, err := scanDevice(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *d)
	}
	return out, rows.Err()
}

func (s *Store) revokeDevice(id string) error {
	_, err := s.db.Exec(`UPDATE appareils SET revoque = ? WHERE id = ? AND revoque IS NULL`, now(), id)
	return err
}

// --- Équipes et membres -----------------------------------------------------

type Team struct {
	ID      string `json:"id"`
	Name    string `json:"nom"`
	Seed    string `json:"-"`
	Creator string `json:"createur"`
	Created int64  `json:"cree"`
}

func (s *Store) addTeam(t *Team) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`INSERT INTO equipes (id, nom, graine, createur, cree) VALUES (?, ?, ?, ?, ?)`, t.ID, t.Name, t.Seed, t.Creator, t.Created); err != nil {
		return err
	}
	if _, err := tx.Exec(`INSERT INTO membres (equipe, compte, role, depuis) VALUES (?, ?, 'admin', ?)`, t.ID, t.Creator, t.Created); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) team(id string) (*Team, error) {
	var t Team
	err := s.db.QueryRow(`SELECT id, nom, graine, createur, cree FROM equipes WHERE id = ?`, id).Scan(&t.ID, &t.Name, &t.Seed, &t.Creator, &t.Created)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	return &t, err
}

func (s *Store) teams() ([]Team, error) {
	rows, err := s.db.Query(`SELECT id, nom, graine, createur, cree FROM equipes`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Team
	for rows.Next() {
		var t Team
		if err := rows.Scan(&t.ID, &t.Name, &t.Seed, &t.Creator, &t.Created); err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	return out, rows.Err()
}

// role rend "admin", "membre" ou "" si le compte n'est pas membre.
func (s *Store) role(team, account string) (string, error) {
	var r string
	err := s.db.QueryRow(`SELECT role FROM membres WHERE equipe = ? AND compte = ?`, team, account).Scan(&r)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	return r, err
}

type Member struct {
	Account string   `json:"compte"`
	Email   string   `json:"email"`
	Role    string   `json:"role"`
	Since   int64    `json:"depuis"`
	Devices []Device `json:"appareils"`
}

func (s *Store) members(team string) ([]Member, error) {
	rows, err := s.db.Query(`SELECT m.compte, c.email, m.role, m.depuis FROM membres m JOIN comptes c ON c.id = m.compte WHERE m.equipe = ? ORDER BY m.depuis`, team)
	if err != nil {
		return nil, err
	}
	var out []Member
	for rows.Next() {
		var m Member
		if err := rows.Scan(&m.Account, &m.Email, &m.Role, &m.Since); err != nil {
			rows.Close()
			return nil, err
		}
		out = append(out, m)
	}
	rows.Close()
	for i := range out {
		d, err := s.devicesOf(out[i].Account)
		if err != nil {
			return nil, err
		}
		out[i].Devices = d
	}
	return out, nil
}

func (s *Store) teamsOf(account string) ([]map[string]any, error) {
	rows, err := s.db.Query(`SELECT e.id, e.nom, m.role, e.cree FROM membres m JOIN equipes e ON e.id = m.equipe WHERE m.compte = ? ORDER BY m.depuis`, account)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []map[string]any
	for rows.Next() {
		var id, name, role string
		var created int64
		if err := rows.Scan(&id, &name, &role, &created); err != nil {
			return nil, err
		}
		// « cree » distingue deux équipes du même nom dans l'app.
		out = append(out, map[string]any{"id": id, "nom": name, "role": role, "cree": created})
	}
	return out, rows.Err()
}

func (s *Store) addMember(team, account, role string) error {
	_, err := s.db.Exec(`INSERT INTO membres (equipe, compte, role, depuis) VALUES (?, ?, ?, ?) ON CONFLICT DO NOTHING`, team, account, role, now())
	return err
}

func (s *Store) setRole(team, account, role string) error {
	_, err := s.db.Exec(`UPDATE membres SET role = ? WHERE equipe = ? AND compte = ?`, role, team, account)
	return err
}

func (s *Store) removeMember(team, account string) error {
	_, err := s.db.Exec(`DELETE FROM membres WHERE equipe = ? AND compte = ?`, team, account)
	return err
}

func (s *Store) adminCount(team string) (int, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM membres WHERE equipe = ? AND role = 'admin'`, team).Scan(&n)
	return n, err
}

// --- Invitations ------------------------------------------------------------

type Invitation struct {
	ID      string  `json:"id"`
	Team    string  `json:"equipe"`
	Email   string  `json:"email"`
	By      string  `json:"par"`
	Created int64   `json:"cree"`
	Expires int64   `json:"expire"`
	Device  *string `json:"appareil,omitempty"`
	Proof   *string `json:"preuve,omitempty"`
	secret  string
	closed  *int64
}

func (s *Store) addInvitation(inv *Invitation, secretHash string) error {
	_, err := s.db.Exec(`INSERT INTO invitations (id, equipe, email, empreinte_secret, par, cree, expire) VALUES (?, ?, ?, ?, ?, ?, ?)`,
		inv.ID, inv.Team, inv.Email, secretHash, inv.By, inv.Created, inv.Expires)
	return err
}

func (s *Store) countInvitations(where string, args ...any) (int, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM invitations WHERE `+where, args...).Scan(&n)
	return n, err
}

func (s *Store) invitationsWhere(where string, args ...any) ([]Invitation, error) {
	rows, err := s.db.Query(`SELECT id, equipe, email, empreinte_secret, par, cree, expire, appareil, preuve, close FROM invitations WHERE `+where+` ORDER BY cree`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Invitation
	for rows.Next() {
		var inv Invitation
		var dev, proof sql.NullString
		var closed sql.NullInt64
		if err := rows.Scan(&inv.ID, &inv.Team, &inv.Email, &inv.secret, &inv.By, &inv.Created, &inv.Expires, &dev, &proof, &closed); err != nil {
			return nil, err
		}
		if dev.Valid {
			inv.Device = &dev.String
		}
		if proof.Valid {
			inv.Proof = &proof.String
		}
		if closed.Valid {
			inv.closed = &closed.Int64
		}
		out = append(out, inv)
	}
	return out, rows.Err()
}

func (s *Store) invitation(id string) (*Invitation, error) {
	l, err := s.invitationsWhere(`id = ?`, id)
	if err != nil {
		return nil, err
	}
	if len(l) == 0 {
		return nil, ErrNotFound
	}
	return &l[0], nil
}

func (s *Store) answerInvitation(id, device, proof string) error {
	_, err := s.db.Exec(`UPDATE invitations SET appareil = ?, preuve = ? WHERE id = ? AND close IS NULL`, device, proof, id)
	return err
}

func (s *Store) closeInvitation(id string) error {
	_, err := s.db.Exec(`UPDATE invitations SET close = ? WHERE id = ?`, now(), id)
	return err
}

// --- Registre et enveloppes -------------------------------------------------

type RegistryEntry struct {
	Seq       int64  `json:"seq"`
	Previous  string `json:"precedent"`
	Digest    string `json:"empreinte"`
	Entry     string `json:"entree"`
	Signature string `json:"signature"`
	Device    string `json:"appareil"`
	Created   int64  `json:"cree"`
}

var errChain = errors.New("le registre a avancé : relire la dernière entrée")

// appendRegistry ajoute une entrée si elle suit la dernière (empreinte du
// précédent), avec les enveloppes de clé qu'elle apporte, en une écriture. Elle
// est conditionnelle : deux appareils qui écrivent en même temps, un seul
// passe. Une enveloppe ne se remplace pas : celle d'un appareil pour une époque
// n'est écrite qu'une fois, par l'entrée qui l'a justifiée.
func (s *Store) appendRegistry(team string, e *RegistryEntry, epoch int64, envelopes map[string]string) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var lastSeq int64
	var lastDigest string
	err = tx.QueryRow(`SELECT seq, empreinte FROM registre WHERE equipe = ? ORDER BY seq DESC LIMIT 1`, team).Scan(&lastSeq, &lastDigest)
	if errors.Is(err, sql.ErrNoRows) {
		lastSeq, lastDigest = 0, ""
	} else if err != nil {
		return err
	}
	if e.Previous != lastDigest {
		return errChain
	}
	e.Seq = lastSeq + 1
	e.Created = now()
	if _, err := tx.Exec(`INSERT INTO registre (equipe, seq, precedent, empreinte, entree, signature, appareil, cree) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
		team, e.Seq, e.Previous, e.Digest, e.Entry, e.Signature, e.Device, e.Created); err != nil {
		return err
	}
	for dev, blob := range envelopes {
		if _, err := tx.Exec(`INSERT INTO enveloppes (equipe, epoque, appareil, contenu, cree) VALUES (?, ?, ?, ?, ?)`,
			team, epoch, dev, blob, e.Created); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *Store) registry(team string, after int64) ([]RegistryEntry, error) {
	rows, err := s.db.Query(`SELECT seq, precedent, empreinte, entree, signature, appareil, cree FROM registre WHERE equipe = ? AND seq > ? ORDER BY seq`, team, after)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []RegistryEntry{}
	for rows.Next() {
		var e RegistryEntry
		if err := rows.Scan(&e.Seq, &e.Previous, &e.Digest, &e.Entry, &e.Signature, &e.Device, &e.Created); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

func (s *Store) envelopesFor(team, device string) (map[int64]string, error) {
	rows, err := s.db.Query(`SELECT epoque, contenu FROM enveloppes WHERE equipe = ? AND appareil = ? ORDER BY epoque`, team, device)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[int64]string{}
	for rows.Next() {
		var ep int64
		var c string
		if err := rows.Scan(&ep, &c); err != nil {
			return nil, err
		}
		out[ep] = c
	}
	return out, rows.Err()
}

// --- Identités NATS émises --------------------------------------------------

func (s *Store) recordIssued(key, team, device string, expires int64) error {
	_, err := s.db.Exec(`INSERT OR REPLACE INTO emis (cle, equipe, appareil, expire) VALUES (?, ?, ?, ?)`, key, team, device, expires)
	return err
}

// revokeIssued passe en révoquées les identités encore valides d'un appareil
// (ou de tous les appareils d'un compte) dans une équipe, et rend la liste des
// révocations en cours de l'équipe.
func (s *Store) revokeIssued(team string, devices []string) error {
	if len(devices) == 0 {
		return nil
	}
	q := `INSERT OR IGNORE INTO revoques (equipe, cle, depuis, expire)
		SELECT equipe, cle, ?, expire FROM emis WHERE equipe = ? AND expire > ? AND appareil IN (?` + strings.Repeat(",?", len(devices)-1) + `)`
	args := []any{now(), team, now()}
	for _, d := range devices {
		args = append(args, d)
	}
	_, err := s.db.Exec(q, args...)
	return err
}

func (s *Store) revocations(team string) (map[string]int64, error) {
	_, _ = s.db.Exec(`DELETE FROM revoques WHERE expire < ?`, now())
	_, _ = s.db.Exec(`DELETE FROM emis WHERE expire < ?`, now())
	rows, err := s.db.Query(`SELECT cle, depuis FROM revoques WHERE equipe = ?`, team)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]int64{}
	for rows.Next() {
		var k string
		var at int64
		if err := rows.Scan(&k, &at); err != nil {
			return nil, err
		}
		out[k] = at
	}
	return out, rows.Err()
}
