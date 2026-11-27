package main

// Registre de l'espace, côté Go : le portage des règles de l'app (Sources/AgtCore/EspaceCrypto.swift, protocole v2).
// Le serveur rejoue le registre avant d'y admettre une entrée : une entrée que les apps refuseraient n'entre pas,
// sans quoi un seul membre rendrait le registre illisible pour toujours.
// Ce code ne doit jamais accepter une entrée que l'app refuse. Là où deux lecteurs JSON pourraient diverger, la
// lecture est stricte : corps en ASCII imprimable sans « \ », clés exactes, sans doublon ni clé inconnue, entiers
// seulement. Les vecteurs de testdata/vecteurs.json sont produits par l'app et vérifient l'accord des deux côtés.

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
)

// domain joint les parties par « | », comme `Domain.bytes` côté app.
func domain(parts ...string) []byte { return []byte(strings.Join(parts, "|")) }

const registryVersion = 2

// --- Jeu de caractères ---------------------------------------------------------

// isIdentifier : identifiant rendu par le serveur (compte, appareil, invitation, équipe), `EspaceCode.isIdentifier`.
func isIdentifier(s string) bool {
	if len(s) == 0 || len(s) > 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || c == '-' || c == '.') {
			return false
		}
	}
	return true
}

// isRegistryEmail : adresse admise au registre (`EspaceCode.isRegistryEmail`), règle lue en octets.
func isRegistryEmail(s string) bool {
	if len(s) < 3 || len(s) > 254 || !strings.Contains(s, "@") {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c <= 0x20 || c >= 0x7F || c == '|' || c == '"' || c == '\\' || (c >= 'A' && c <= 'Z') {
			return false
		}
	}
	return true
}

// isRegistryBody : ASCII imprimable sans « \ », donc un JSON sans séquence d'échappement (`EspaceCode.isRegistryBody`).
func isRegistryBody(raw []byte) bool {
	if len(raw) == 0 {
		return false
	}
	for _, c := range raw {
		if c < 0x20 || c >= 0x7F || c == '\\' {
			return false
		}
	}
	return true
}

// --- Lecture stricte du corps ------------------------------------------------------

type fields map[string]json.RawMessage

// strictObject lit un objet JSON clé par clé : clés exactes, sans doublon, toutes connues, rien après l'objet.
func strictObject(raw []byte, known ...string) (fields, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	if t, err := dec.Token(); err != nil || t != json.Delim('{') {
		return nil, errors.New("objet attendu")
	}
	out := fields{}
	for dec.More() {
		t, err := dec.Token()
		k, ok := t.(string)
		if err != nil || !ok {
			return nil, errors.New("clé illisible")
		}
		if !slices.Contains(known, k) && len(known) > 0 {
			return nil, fmt.Errorf("clé inconnue : %s", k)
		}
		if _, dup := out[k]; dup {
			return nil, fmt.Errorf("clé en double : %s", k)
		}
		var v json.RawMessage
		if err := dec.Decode(&v); err != nil {
			return nil, errors.New("valeur illisible")
		}
		out[k] = bytes.TrimSpace(v)
	}
	if t, err := dec.Token(); err != nil || t != json.Delim('}') {
		return nil, errors.New("objet mal fermé")
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, errors.New("données après l'objet")
	}
	return out, nil
}

// present : la clé est là et ne vaut pas null (un champ facultatif à null est absent, comme pour l'app).
func (f fields) present(k string) bool {
	v, ok := f[k]
	return ok && string(v) != "null"
}

// jsonString : une chaîne JSON du corps. Sans « \ » dans le corps, son contenu est littéral.
func jsonString(v json.RawMessage) (string, bool) {
	if len(v) < 2 || v[0] != '"' || v[len(v)-1] != '"' || bytes.IndexByte(v[1:len(v)-1], '"') >= 0 {
		return "", false
	}
	return string(v[1 : len(v)-1]), true
}

func (f fields) str(k string) (string, error) {
	if s, ok := jsonString(f[k]); ok {
		return s, nil
	}
	return "", fmt.Errorf("%s : chaîne attendue", k)
}

func (f fields) optStr(k string) (*string, error) {
	if !f.present(k) {
		return nil, nil
	}
	s, err := f.str(k)
	return &s, err
}

var integerRE = regexp.MustCompile(`^(0|-?[1-9][0-9]*)$`)

func (f fields) integer(k string) (int64, error) {
	if !integerRE.Match(f[k]) {
		return 0, fmt.Errorf("%s : entier attendu", k)
	}
	n, err := strconv.ParseInt(string(f[k]), 10, 64)
	if err != nil {
		return 0, fmt.Errorf("%s : entier trop grand", k)
	}
	return n, nil
}

func (f fields) optInt(k string) (*int64, error) {
	if !f.present(k) {
		return nil, nil
	}
	n, err := f.integer(k)
	return &n, err
}

func (f fields) boolean(k string) (bool, error) {
	switch string(f[k]) {
	case "true":
		return true, nil
	case "false":
		return false, nil
	}
	return false, fmt.Errorf("%s : booléen attendu", k)
}

func jsonArray(v json.RawMessage) ([]json.RawMessage, bool) {
	if len(v) == 0 || v[0] != '[' {
		return nil, false
	}
	var l []json.RawMessage
	if err := json.Unmarshal(v, &l); err != nil {
		return nil, false
	}
	if l == nil {
		l = []json.RawMessage{}
	}
	return l, true
}

// optStrs : liste de chaînes facultative ; nil si absente, liste (même vide) sinon.
func (f fields) optStrs(k string) ([]string, error) {
	if !f.present(k) {
		return nil, nil
	}
	l, ok := jsonArray(f[k])
	if !ok {
		return nil, fmt.Errorf("%s : liste attendue", k)
	}
	out := make([]string, 0, len(l))
	for _, v := range l {
		s, ok := jsonString(bytes.TrimSpace(v))
		if !ok {
			return nil, fmt.Errorf("%s : liste de chaînes attendue", k)
		}
		out = append(out, s)
	}
	return out, nil
}

// --- Registre ----------------------------------------------------------------

type registryDevice struct {
	ID           string `json:"id"`
	Account      string `json:"compte"`
	AgreementKey string `json:"cle_accord"`
	SigningKey   string `json:"cle_signature"`
}

type registryRecord struct {
	Seq       int    `json:"seq"`
	Previous  string `json:"precedent"`
	Digest    string `json:"empreinte"`
	Entry     string `json:"entree"`
	Signature string `json:"signature"`
	Device    string `json:"appareil"`
}

type registryRole struct {
	Account string
	Admin   bool
}

// registryBody : corps signé d'une entrée (`RegistryBody`). Un champ facultatif absent est nil.
type registryBody struct {
	V            int64
	Team         string
	Seq          int64
	Previous     string
	Type         string
	Author       string
	Date         int64
	Devices      []registryDevice
	Emails       map[string]string
	Admins       []string
	Removed      []string
	RemovedAccts []string
	Role         *registryRole
	Epoch        *int64
	Commitment   *string
	Chain        *string
	RecoveryKey  *string
	RecoveryEnv  *string
}

var bodyKeys = []string{"v", "equipe", "seq", "precedent", "type", "auteur", "date", "appareils", "adresses", "admins", "retires",
	"comptes_retires", "role", "epoque", "engagement", "chaine", "cle_secours", "enveloppe_secours", "invitation", "attestation"}

func parseRegistryBody(raw []byte) (*registryBody, error) {
	if !isRegistryBody(raw) {
		return nil, errors.New("corps hors du jeu de caractères du registre")
	}
	f, err := strictObject(raw, bodyKeys...)
	if err != nil {
		return nil, err
	}
	b := &registryBody{}
	var errs []error
	keep := func(err error) {
		if err != nil {
			errs = append(errs, err)
		}
	}
	b.V, err = f.integer("v")
	keep(err)
	b.Team, err = f.str("equipe")
	keep(err)
	b.Seq, err = f.integer("seq")
	keep(err)
	b.Previous, err = f.str("precedent")
	keep(err)
	b.Type, err = f.str("type")
	keep(err)
	b.Author, err = f.str("auteur")
	keep(err)
	b.Date, err = f.integer("date")
	keep(err)
	b.Admins, err = f.optStrs("admins")
	keep(err)
	b.Removed, err = f.optStrs("retires")
	keep(err)
	b.RemovedAccts, err = f.optStrs("comptes_retires")
	keep(err)
	b.Epoch, err = f.optInt("epoque")
	keep(err)
	b.Commitment, err = f.optStr("engagement")
	keep(err)
	b.Chain, err = f.optStr("chaine")
	keep(err)
	b.RecoveryKey, err = f.optStr("cle_secours")
	keep(err)
	b.RecoveryEnv, err = f.optStr("enveloppe_secours")
	keep(err)
	_, err = f.optStr("invitation")
	keep(err)
	_, err = f.optStr("attestation")
	keep(err)
	if f.present("appareils") {
		l, ok := jsonArray(f["appareils"])
		if !ok {
			return nil, errors.New("appareils : liste attendue")
		}
		b.Devices = make([]registryDevice, 0, len(l))
		for _, v := range l {
			d, err := strictObject(v, "id", "compte", "cle_accord", "cle_signature")
			if err != nil {
				return nil, fmt.Errorf("appareils : %w", err)
			}
			var dev registryDevice
			dev.ID, err = d.str("id")
			keep(err)
			dev.Account, err = d.str("compte")
			keep(err)
			dev.AgreementKey, err = d.str("cle_accord")
			keep(err)
			dev.SigningKey, err = d.str("cle_signature")
			keep(err)
			b.Devices = append(b.Devices, dev)
		}
	}
	if f.present("adresses") {
		a, err := strictObject(f["adresses"])
		if err != nil {
			return nil, fmt.Errorf("adresses : %w", err)
		}
		b.Emails = map[string]string{}
		for k := range a {
			b.Emails[k], err = a.str(k)
			keep(err)
		}
	}
	if f.present("role") {
		r, err := strictObject(f["role"], "compte", "admin")
		if err != nil {
			return nil, fmt.Errorf("role : %w", err)
		}
		role := &registryRole{}
		role.Account, err = r.str("compte")
		keep(err)
		role.Admin, err = r.boolean("admin")
		keep(err)
		b.Role = role
	}
	if len(errs) > 0 {
		return nil, errs[0]
	}
	return b, nil
}

type teamMember struct {
	dev registryDevice
	// removedAt : époque à partir de laquelle l'appareil n'écrit plus ; 0 s'il est actif.
	removedAt int
	// removedOn : date (ms) de l'entrée qui l'a retiré ; un contenu signé après n'est pas de lui.
	removedOn int64
}

// teamState est l'état obtenu en rejouant le registre depuis la création (`TeamState` côté app).
type teamState struct {
	team        string
	genesis     string
	head        string
	seq         int
	epoch       int
	devices     map[string]teamMember
	admins      map[string]bool
	emails      map[string]string // compte → adresse signée à l'entrée du compte
	commitments map[int]string    // époque → engagement de sa clé
	recoveryKey string
	chains      map[int]string
	digests     []string // empreinte de chaque entrée, dans l'ordre
	// added : appareils inscrits par la dernière entrée appliquée ; opened : époque qu'elle a ouverte, ou 0.
	added  []string
	opened int
}

func newTeamState(team string) *teamState {
	return &teamState{team: team, devices: map[string]teamMember{}, admins: map[string]bool{}, emails: map[string]string{},
		commitments: map[int]string{}, chains: map[int]string{}}
}

func cloneMap[K comparable, V any](m map[K]V) map[K]V {
	c := make(map[K]V, len(m))
	for k, v := range m {
		c[k] = v
	}
	return c
}

func (s *teamState) clone() *teamState {
	c := *s
	c.devices, c.admins, c.emails = cloneMap(s.devices), cloneMap(s.admins), cloneMap(s.emails)
	c.commitments, c.chains = cloneMap(s.commitments), cloneMap(s.chains)
	c.digests = slices.Clone(s.digests)
	c.added, c.opened = nil, 0
	return &c
}

func (s *teamState) activeAccounts() map[string]bool {
	out := map[string]bool{}
	for _, m := range s.devices {
		if m.removedAt == 0 {
			out[m.dev.Account] = true
		}
	}
	return out
}

// activeDevices : identifiants des appareils inscrits et non retirés, triés.
func (s *teamState) activeDevices() []string {
	var out []string
	for id, m := range s.devices {
		if m.removedAt == 0 {
			out = append(out, id)
		}
	}
	sort.Strings(out)
	return out
}

func (s *teamState) hasActiveAdmin() bool {
	for acc := range s.activeAccounts() {
		if s.admins[acc] {
			return true
		}
	}
	return false
}

func (s *teamState) isAdmin(device string) bool {
	m, ok := s.devices[device]
	return ok && m.removedAt == 0 && s.admins[m.dev.Account]
}

func (s *teamState) emailTaken(email string) bool {
	for _, e := range s.emails {
		if e == email {
			return true
		}
	}
	return false
}

// extends : ce registre prolonge-t-il celui dont la tête (numéro, empreinte) a été retenue ?
func (s *teamState) extends(seq int, digest string) bool {
	return seq >= 1 && seq <= len(s.digests) && s.digests[seq-1] == digest
}

// replayRegistry rejoue les entrées dans l'ordre.
func replayRegistry(records []registryRecord, team string) (*teamState, error) {
	s := newTeamState(team)
	for _, r := range records {
		next, err := s.apply(r)
		if err != nil {
			return nil, err
		}
		s = next
	}
	if s.seq == 0 {
		return nil, errors.New("registre vide")
	}
	return s, nil
}

// canonicalP256 : clé publique en base64 canonique d'un point P-256 non compressé. L'app la relit avec un autre
// décodeur : seule la forme que tous les décodeurs acceptent passe.
func canonicalP256(b64 string) error {
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil || base64.StdEncoding.EncodeToString(raw) != b64 {
		return errors.New("clé publique : base64 canonique attendu")
	}
	_, err = parseP256(b64)
	return err
}

// apply rend l'état après l'entrée r, ou l'erreur qui la refuse. Mêmes contrôles, dans le même ordre, que
// `TeamState.apply` côté app.
func (s *teamState) apply(r registryRecord) (*teamState, error) {
	fail := func(format string, a ...any) error {
		return fmt.Errorf("registre, entrée %d : %s", r.Seq, fmt.Sprintf(format, a...))
	}
	raw, err1 := base64.StdEncoding.DecodeString(r.Entry)
	sig, err2 := base64.StdEncoding.DecodeString(r.Signature)
	if err1 != nil || err2 != nil {
		return nil, fail("base64 illisible")
	}
	sum := sha256.Sum256(raw)
	digest := hex.EncodeToString(sum[:])
	b, err := parseRegistryBody(raw)
	if err != nil {
		return nil, fail("corps illisible (%v)", err)
	}
	if b.V != registryVersion {
		if b.V < registryVersion {
			return nil, fail("équipe créée avant le protocole v2 : elle se recrée, son registre n'est plus lu")
		}
		return nil, fail("version inconnue")
	}
	if b.Team != s.team {
		return nil, fail("autre équipe")
	}
	// L'ordre est celui que l'auteur a signé, pas celui que le serveur présente.
	if b.Seq != int64(s.seq)+1 || int64(r.Seq) != b.Seq {
		return nil, fail("numéro inattendu")
	}
	if b.Previous != s.head {
		return nil, fail("ne suit pas l'entrée précédente")
	}
	if b.Author != r.Device {
		return nil, fail("auteur différent de l'appareil déposant")
	}

	next := s.clone()
	// enroll inscrit des appareils avec l'adresse de leur compte : celle déjà connue, sinon celle que l'entrée donne.
	enroll := func(devs []registryDevice) error {
		for _, d := range devs {
			if !isIdentifier(d.ID) || !isIdentifier(d.Account) {
				return fail("identifiant d'appareil ou de compte inattendu")
			}
			if _, dup := next.devices[d.ID]; dup {
				return fail("appareil déjà inscrit : %s", d.ID)
			}
			if err := canonicalP256(d.AgreementKey); err != nil {
				return fail("%v", err)
			}
			if err := canonicalP256(d.SigningKey); err != nil {
				return fail("%v", err)
			}
			if _, known := next.emails[d.Account]; !known {
				email, given := b.Emails[d.Account]
				if !given || !isRegistryEmail(email) {
					return fail("compte sans adresse : %s", d.Account)
				}
				if next.emailTaken(email) {
					return fail("adresse déjà prise par un autre compte")
				}
				next.emails[d.Account] = email
			}
			next.devices[d.ID] = teamMember{dev: d}
			next.added = append(next.added, d.ID)
		}
		for account, email := range b.Emails {
			if next.emails[account] != email {
				return fail("adresse d'un compte déjà inscrit ou absent de l'entrée")
			}
		}
		return nil
	}
	// open : une entrée qui ouvre une époque engage sa clé.
	open := func(e int) error {
		if b.Commitment == nil || len(*b.Commitment) != 64 {
			return fail("époque ouverte sans engagement de sa clé")
		}
		next.epoch, next.opened = e, e
		next.commitments[e] = *b.Commitment
		if b.RecoveryKey != nil {
			next.recoveryKey = *b.RecoveryKey
		}
		if next.recoveryKey != "" && b.RecoveryEnv == nil {
			return fail("nouvelle époque sans enveloppe pour la clé de secours")
		}
		return nil
	}
	nextEpoch := func() (int, bool) {
		if b.Epoch == nil || *b.Epoch != int64(s.epoch)+1 {
			return 0, false
		}
		return s.epoch + 1, true
	}

	if s.seq == 0 {
		var author *registryDevice
		for i := range b.Devices {
			if b.Devices[i].ID == b.Author {
				author = &b.Devices[i]
				break
			}
		}
		if b.Type != "creation" || b.Devices == nil || author == nil {
			return nil, fail("la première entrée doit être une création signée par un de ses appareils")
		}
		if !verifyDevice(*author, raw, sig) {
			return nil, fail("signature invalide")
		}
		if b.Epoch == nil || *b.Epoch != 1 || b.Admins == nil || !slices.Contains(b.Admins, author.Account) {
			return nil, fail("création sans époque 1 ni admin")
		}
		if err := enroll(b.Devices); err != nil {
			return nil, err
		}
		next.admins = map[string]bool{}
		for _, a := range b.Admins {
			next.admins[a] = true
		}
		next.genesis = digest
		if err := open(1); err != nil {
			return nil, err
		}
	} else {
		author, ok := s.devices[b.Author]
		if !ok || author.removedAt != 0 {
			return nil, fail("auteur inconnu ou retiré")
		}
		if !verifyDevice(author.dev, raw, sig) {
			return nil, fail("signature invalide")
		}
		isAdmin := s.admins[author.dev.Account]
		switch b.Type {
		case "creation":
			return nil, fail("seconde création")
		case "ajout":
			if len(b.Devices) == 0 {
				return nil, fail("ajout vide")
			}
			for _, d := range b.Devices {
				if !isAdmin && d.Account != author.dev.Account {
					return nil, fail("seul un admin ajoute l'appareil d'un autre compte")
				}
			}
			if err := enroll(b.Devices); err != nil {
				return nil, err
			}
		case "retrait":
			// Un retrait ouvre une époque : celui qui l'écrit en choisit la clé et la distribue. Réservé aux admins.
			if !isAdmin {
				return nil, fail("retrait réservé aux admins")
			}
			if len(b.Removed) == 0 && len(b.RemovedAccts) == 0 {
				return nil, fail("retrait vide")
			}
			e, ok := nextEpoch()
			if !ok {
				return nil, fail("un retrait ouvre l'époque suivante")
			}
			if b.Chain == nil {
				return nil, fail("retrait sans chaîne vers l'époque précédente")
			}
			for _, id := range b.Removed {
				m, ok := s.devices[id]
				if !ok || m.removedAt != 0 {
					return nil, fail("appareil inconnu ou déjà retiré : %s", id)
				}
				m.removedAt, m.removedOn = e, b.Date
				next.devices[id] = m
			}
			for _, acc := range b.RemovedAccts {
				for id, m := range s.devices {
					if m.dev.Account == acc && m.removedAt == 0 {
						m.removedAt, m.removedOn = e, b.Date
						next.devices[id] = m
					}
				}
				delete(next.admins, acc)
			}
			if !next.hasActiveAdmin() {
				return nil, fail("l'équipe n'aurait plus d'admin")
			}
			next.chains[e] = *b.Chain
			if err := open(e); err != nil {
				return nil, err
			}
		case "epoque":
			if !isAdmin {
				return nil, fail("rotation réservée aux admins")
			}
			e, ok := nextEpoch()
			if !ok || b.Chain == nil {
				return nil, fail("une rotation ouvre l'époque suivante avec sa chaîne")
			}
			next.chains[e] = *b.Chain
			if err := open(e); err != nil {
				return nil, err
			}
		case "role":
			if !isAdmin {
				return nil, fail("changement de rôle réservé aux admins")
			}
			if b.Role == nil || !s.activeAccounts()[b.Role.Account] {
				return nil, fail("rôle d'un compte absent")
			}
			if b.Role.Admin {
				next.admins[b.Role.Account] = true
			} else {
				delete(next.admins, b.Role.Account)
			}
			if !next.hasActiveAdmin() {
				return nil, fail("l'équipe n'aurait plus d'admin")
			}
		case "secours":
			if !isAdmin {
				return nil, fail("clé de secours réservée aux admins")
			}
			if b.RecoveryKey == nil || b.RecoveryEnv == nil {
				return nil, fail("clé de secours sans enveloppe")
			}
			next.recoveryKey = *b.RecoveryKey
		default:
			return nil, fail("corps illisible (type inconnu)")
		}
	}
	next.seq = int(b.Seq)
	next.head = digest
	next.digests = append(next.digests, digest)
	return next, nil
}

func verifyDevice(d registryDevice, msg, sig []byte) bool {
	k, err := parseP256(d.SigningKey)
	if err != nil {
		return false
	}
	return verifyP256(k, msg, base64.StdEncoding.EncodeToString(sig))
}
