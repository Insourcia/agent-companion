package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math/big"
	"net"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

type Config struct {
	PublicNATSURL string // adresse NATS rendue aux appareils
	OpenSignups   bool   // inscriptions ouvertes (offre hébergée) ou sur invitation
	Owner         string // e-mail du propriétaire de l'instance
	ServerName    string // nom affiché dans les e-mails
	CodeTTL       time.Duration
	InviteTTL     time.Duration
	UpdatesDir    string // mises à jour de l'app (flux Sparkle et paquets), servies en lecture seule ; vide : aucune
}

type API struct {
	cfg   Config
	store *Store
	nats  *NATSSide
	mail  Mailer
	root  *Bootstrap
	mu    sync.Mutex // sérialise les opérations qui republient un compte NATS
	reg   sync.Mutex // sérialise la validation et l'écriture des entrées de registre
	// later lance un envoi d'e-mail hors de la requête (nil : dans une goroutine). Les essais le rendent synchrone.
	later func(func())
	asks  rateLimiter
}

// rateLimiter plafonne des demandes par clé sur une fenêtre glissante, en mémoire.
type rateLimiter struct {
	mu   sync.Mutex
	seen map[string][]int64
}

// allow compte une demande pour key et dit si elle tient sous max sur la fenêtre.
func (l *rateLimiter) allow(key string, max int, window time.Duration) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.seen == nil {
		l.seen = map[string][]int64{}
	}
	t, from := now(), now()-window.Milliseconds()
	kept := l.seen[key][:0]
	for _, at := range l.seen[key] {
		if at > from {
			kept = append(kept, at)
		}
	}
	if len(l.seen) > 10_000 { // une table qui enfle sous un balayage : on repart de zéro plutôt que de la garder
		l.seen = map[string][]int64{}
	}
	if len(kept) >= max {
		l.seen[key] = kept
		return false
	}
	l.seen[key] = append(kept, t)
	return true
}

func (a *API) sendLater(to, subject, body string) {
	send := func() {
		if err := a.mail.Send(to, subject, body); err != nil {
			log.Printf("envoi d'un e-mail impossible : %v", err)
		}
	}
	if a.later != nil {
		a.later(send)
		return
	}
	go send()
}

func (a *API) routes() http.Handler {
	m := http.NewServeMux()
	m.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { writeJSON(w, 200, map[string]any{"ok": true}) })
	m.HandleFunc("GET /v1/mises-a-jour/{fichier}", a.updateFile)
	m.HandleFunc("POST /v1/connexion/demande", a.askCode)
	m.HandleFunc("POST /v1/connexion/verifier", a.verifyCode)
	m.HandleFunc("GET /v1/moi", a.auth(a.me))
	m.HandleFunc("DELETE /v1/appareils/{id}", a.auth(a.revokeDevice))
	m.HandleFunc("POST /v1/equipes", a.auth(a.createTeam))
	m.HandleFunc("GET /v1/equipes/{eq}", a.auth(a.member(a.getTeam)))
	// Invitations : un admin invite qui il veut ; un membre n'invite que sa propre adresse, pour ajouter un autre de
	// ses Mac, et ne voit, n'approuve et n'annule que ses invitations.
	m.HandleFunc("POST /v1/equipes/{eq}/invitations", a.auth(a.member(a.invite)))
	m.HandleFunc("GET /v1/equipes/{eq}/invitations", a.auth(a.member(a.teamInvitations)))
	m.HandleFunc("POST /v1/equipes/{eq}/invitations/{inv}/approuver", a.auth(a.member(a.approve)))
	m.HandleFunc("DELETE /v1/equipes/{eq}/invitations/{inv}", a.auth(a.member(a.cancelInvitation)))
	m.HandleFunc("GET /v1/invitations", a.auth(a.myInvitations))
	m.HandleFunc("POST /v1/invitations/{inv}/repondre", a.auth(a.answer))
	m.HandleFunc("DELETE /v1/equipes/{eq}/membres/{compte}", a.auth(a.member(a.removeMember)))
	m.HandleFunc("PUT /v1/equipes/{eq}/membres/{compte}/role", a.auth(a.admin(a.setRole)))
	m.HandleFunc("GET /v1/equipes/{eq}/registre", a.auth(a.member(a.getRegistry)))
	// Les enveloppes de clé se déposent avec l'entrée de registre qui les justifie, et par aucune autre voie.
	m.HandleFunc("POST /v1/equipes/{eq}/registre", a.auth(a.member(a.postRegistry)))
	m.HandleFunc("GET /v1/equipes/{eq}/enveloppes", a.auth(a.member(a.myEnvelopes)))
	return limitBody(m)
}

func limitBody(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		r.Body = http.MaxBytesReader(w, r.Body, 1<<20)
		h.ServeHTTP(w, r)
	})
}

// --- Réponses ---------------------------------------------------------------

type apiError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func fail(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, map[string]apiError{"erreur": {Code: code, Message: msg}})
}

func internal(w http.ResponseWriter, err error) {
	fail(w, 500, "interne", err.Error())
}

func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	if err := json.NewDecoder(r.Body).Decode(v); err != nil {
		fail(w, 400, "requete", "corps JSON invalide : "+err.Error())
		return false
	}
	return true
}

// --- Authentification -------------------------------------------------------

type caller struct {
	device  *Device
	account *Account
	team    *Team
	role    string
}

type handler func(http.ResponseWriter, *http.Request, *caller)

func (a *API) auth(h handler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok || token == "" {
			fail(w, 401, "jeton", "jeton d'appareil manquant")
			return
		}
		d, err := a.store.deviceByToken(token)
		if err != nil {
			fail(w, 401, "jeton", "jeton d'appareil inconnu ou révoqué")
			return
		}
		acc, err := a.store.accountByID(d.Account)
		if err != nil {
			internal(w, err)
			return
		}
		h(w, r, &caller{device: d, account: acc})
	}
}

func (a *API) member(h handler) handler {
	return func(w http.ResponseWriter, r *http.Request, c *caller) {
		t, err := a.store.team(r.PathValue("eq"))
		if err != nil {
			fail(w, 404, "equipe", "équipe inconnue")
			return
		}
		role, err := a.store.role(t.ID, c.account.ID)
		if err != nil {
			internal(w, err)
			return
		}
		if role == "" {
			fail(w, 404, "equipe", "équipe inconnue")
			return
		}
		c.team, c.role = t, role
		h(w, r, c)
	}
}

func (a *API) admin(h handler) handler {
	return a.member(func(w http.ResponseWriter, r *http.Request, c *caller) {
		if c.role != "admin" {
			fail(w, 403, "admin", "réservé aux admins de l'équipe")
			return
		}
		h(w, r, c)
	})
}

// --- Connexion par e-mail et code -------------------------------------------

var emailRE = regexp.MustCompile(`^[^@\s]+@[^@\s]+\.[^@\s]+$`)

// mayLogIn : en mode « sur invitation », seuls le propriétaire, les comptes
// existants et les adresses invitées reçoivent un code.
func (a *API) mayLogIn(email string) (bool, error) {
	if a.cfg.OpenSignups || email == a.cfg.Owner {
		return true, nil
	}
	if _, err := a.store.accountByEmail(email); err == nil {
		return true, nil
	} else if !errors.Is(err, ErrNotFound) {
		return false, err
	}
	return a.store.hasPendingInvitation(email)
}

func sixDigits() string {
	n, _ := rand.Int(rand.Reader, big.NewInt(1_000_000))
	return fmt.Sprintf("%06d", n.Int64())
}

func (a *API) askCode(w http.ResponseWriter, r *http.Request) {
	var in struct {
		Email string `json:"email"`
	}
	if !decode(w, r, &in) {
		return
	}
	email := normalizeEmail(in.Email)
	if !emailRE.MatchString(email) || len(email) > 254 {
		fail(w, 400, "email", "adresse e-mail invalide")
		return
	}
	// Plafond par adresse appelante, le même que l'adresse demandée existe ou non.
	if !a.asks.allow(clientIP(r), askMax, askWindow) {
		fail(w, 429, "trop", "trop de demandes de code depuis cette adresse : réessayer dans quelques minutes")
		return
	}
	ok, err := a.mayLogIn(email)
	if err != nil {
		internal(w, err)
		return
	}
	// Même réponse dans tous les cas : adresse admise ou non, code déjà envoyé à l'instant, envoi qui échoue. Rien
	// de ce que voit l'appelant ne dit qui a un compte ; l'e-mail part hors de la requête, pour que sa durée ne le
	// dise pas non plus.
	if ok {
		code := sixDigits()
		if err := a.store.putCode(email, code, a.cfg.CodeTTL); err == nil {
			a.sendLater(email, fmt.Sprintf("Code de connexion %s / Sign-in code", a.cfg.ServerName),
				fmt.Sprintf("Votre code de connexion à %[1]s : %[2]s\n\nIl expire dans %[3]d minutes. Si vous n'avez rien demandé, ignorez ce message.\n\n---\n\n"+
					"Your sign-in code for %[1]s: %[2]s\n\nIt expires in %[3]d minutes. If you did not ask for it, ignore this message.\n",
					a.cfg.ServerName, code, int(a.cfg.CodeTTL.Minutes())))
		} else if !errors.Is(err, errTooSoon) && !errors.Is(err, errLocked) {
			internal(w, err)
			return
		}
	} else {
		// Sans l'adresse : le journal dit seulement qu'un code a été refusé, pour qu'un « je n'ai rien reçu » se
		// diagnostique sans ouvrir la base.
		log.Printf("code de connexion non envoyé : adresse ni inscrite ni invitée")
	}
	writeJSON(w, 202, map[string]any{"envoye": true})
}

const (
	askMax    = 60
	askWindow = 10 * time.Minute
)

// clientIP : adresse de l'appelant vue par le serveur. Derrière un relais, c'est celle du relais : le plafond
// est alors commun à ses clients, d'où sa largeur.
func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

type deviceIn struct {
	Name         string `json:"nom"`
	AgreementKey string `json:"cle_accord"`
	SigningKey   string `json:"cle_signature"`
}

func (d deviceIn) valid() error {
	if strings.TrimSpace(d.Name) == "" || len(d.Name) > 100 {
		return errors.New("nom d'appareil manquant ou trop long")
	}
	for _, k := range []string{d.AgreementKey, d.SigningKey} {
		if _, err := parseP256(k); err != nil {
			return err
		}
	}
	return nil
}

func (a *API) verifyCode(w http.ResponseWriter, r *http.Request) {
	var in struct {
		Email  string   `json:"email"`
		Code   string   `json:"code"`
		Device deviceIn `json:"appareil"`
	}
	if !decode(w, r, &in) {
		return
	}
	email := normalizeEmail(in.Email)
	if err := in.Device.valid(); err != nil {
		fail(w, 400, "appareil", err.Error())
		return
	}
	if err := a.store.checkCode(email, strings.TrimSpace(in.Code)); err != nil {
		status := 401
		if errors.Is(err, errTooMany) {
			status = 429
		}
		fail(w, status, "code", err.Error())
		return
	}
	acc, err := a.store.ensureAccount(email)
	if err != nil {
		internal(w, err)
		return
	}
	dev, token, err := a.store.addDevice(acc.ID, in.Device.Name, in.Device.AgreementKey, in.Device.SigningKey)
	if err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 201, map[string]any{
		"compte": acc, "appareil": dev, "jeton": token,
		"nats": map[string]any{"url": a.cfg.PublicNATSURL, "sentinelle": a.root.SentinelCreds},
	})
}

func (a *API) me(w http.ResponseWriter, r *http.Request, c *caller) {
	devs, err := a.store.devicesOf(c.account.ID)
	if err != nil {
		internal(w, err)
		return
	}
	teams, err := a.store.teamsOf(c.account.ID)
	if err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{
		"compte": c.account, "appareil": c.device, "appareils": devs, "equipes": teams,
		"peut_creer_equipe": a.mayCreateTeam(c.account.Email),
		"nats":              map[string]any{"url": a.cfg.PublicNATSURL, "sentinelle": a.root.SentinelCreds},
	})
}

// revokeDevice : une personne retire l'un de ses appareils. Ses identités NATS
// sont coupées dans chaque équipe.
func (a *API) revokeDevice(w http.ResponseWriter, r *http.Request, c *caller) {
	d, err := a.store.deviceByID(r.PathValue("id"))
	if err != nil || d.Account != c.account.ID {
		fail(w, 404, "appareil", "appareil inconnu")
		return
	}
	if err := a.store.revokeDevice(d.ID); err != nil {
		internal(w, err)
		return
	}
	if err := a.revokeInTeams(c.account.ID, []string{d.ID}); err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"revoque": d.ID})
}

func (a *API) revokeInTeams(account string, devices []string) error {
	teams, err := a.store.teamsOf(account)
	if err != nil {
		return err
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	for _, t := range teams {
		team, err := a.store.team(t["id"].(string))
		if err != nil {
			return err
		}
		if err := a.nats.revoke(team, devices); err != nil {
			return err
		}
	}
	return nil
}

// --- Équipes ----------------------------------------------------------------

func (a *API) mayCreateTeam(email string) bool {
	return a.cfg.OpenSignups || email == a.cfg.Owner
}

func (a *API) createTeam(w http.ResponseWriter, r *http.Request, c *caller) {
	var in struct {
		Name string `json:"nom"`
	}
	if !decode(w, r, &in) {
		return
	}
	name := strings.TrimSpace(in.Name)
	if name == "" || len(name) > 80 {
		fail(w, 400, "nom", "nom d'équipe manquant ou trop long")
		return
	}
	// Le nom part dans des e-mails et dans des fichiers lus par des agents : une ligne, sans balise.
	if !utf8.ValidString(name) || strings.ContainsFunc(name, func(r rune) bool {
		return unicode.IsControl(r) || r == '<' || r == '>' || r == '\u2028' || r == '\u2029'
	}) {
		fail(w, 400, "nom", "nom d'équipe : une seule ligne, sans « < » ni « > »")
		return
	}
	if !a.mayCreateTeam(c.account.Email) {
		fail(w, 403, "creation", "sur ce serveur, seul le propriétaire de l'instance crée des équipes")
		return
	}
	_, seed, err := newTeamKey()
	if err != nil {
		internal(w, err)
		return
	}
	t := &Team{ID: randomID("e_"), Name: name, Seed: seed, Creator: c.account.ID, Created: now()}
	a.mu.Lock()
	defer a.mu.Unlock()
	if err := a.nats.pushAccount(t); err != nil {
		fail(w, 502, "nats", "compte NATS non créé : "+err.Error())
		return
	}
	if err := a.nats.createTeamResources(t); err != nil {
		fail(w, 502, "nats", "ressources JetStream non créées : "+err.Error())
		return
	}
	if err := a.store.addTeam(t); err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 201, map[string]any{"equipe": t, "role": "admin"})
}

func (a *API) getTeam(w http.ResponseWriter, r *http.Request, c *caller) {
	members, err := a.store.members(c.team.ID)
	if err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"equipe": c.team, "role": c.role, "membres": members})
}

// --- Invitations ------------------------------------------------------------

const (
	maxOpenInvitations  = 50
	invitationsPerHour  = 20
	invitationMailEvery = time.Hour
)

func (a *API) invite(w http.ResponseWriter, r *http.Request, c *caller) {
	var in struct {
		Email      string `json:"email"`
		SecretHash string `json:"empreinte_secret"`
	}
	if !decode(w, r, &in) {
		return
	}
	email := normalizeEmail(in.Email)
	if !emailRE.MatchString(email) || len(email) > 254 {
		fail(w, 400, "email", "adresse e-mail invalide")
		return
	}
	// Sa propre adresse : c'est l'ajout d'un autre de ses Mac, ouvert à tout membre. Toute autre : un admin.
	own := email == c.account.Email
	if !own && c.role != "admin" {
		fail(w, 403, "admin", "réservé aux admins de l'équipe")
		return
	}
	if len(in.SecretHash) != 64 {
		fail(w, 400, "secret", "empreinte du secret attendue (SHA-256 en hexadécimal)")
		return
	}
	open, err := a.store.countInvitations(`equipe = ? AND close IS NULL AND expire > ?`, c.team.ID, now())
	if err != nil {
		internal(w, err)
		return
	}
	recent, err := a.store.countInvitations(`par = ? AND cree > ?`, c.account.ID, now()-time.Hour.Milliseconds())
	if err != nil {
		internal(w, err)
		return
	}
	if open >= maxOpenInvitations || recent >= invitationsPerHour {
		fail(w, 429, "invitations", "trop d'invitations ouvertes ou récentes : en annuler, ou réessayer plus tard")
		return
	}
	// Un avis par adresse et par équipe sur la période : réinviter (code perdu) ne renvoie pas d'e-mail.
	told, err := a.store.countInvitations(`equipe = ? AND email = ? AND cree > ?`, c.team.ID, email, now()-invitationMailEvery.Milliseconds())
	if err != nil {
		internal(w, err)
		return
	}
	inv := &Invitation{ID: randomID("i_"), Team: c.team.ID, Email: email, By: c.account.ID, Created: now(), Expires: now() + a.cfg.InviteTTL.Milliseconds()}
	if err := a.store.addInvitation(inv, strings.ToLower(in.SecretHash)); err != nil {
		internal(w, err)
		return
	}
	notice := !own && told == 0
	if notice {
		// En français et en anglais : le serveur ne connaît pas la langue de l'invité. Le lien d'invitation, qui
		// porte le secret, n'est jamais dans ce message : il arrive par un autre canal.
		a.sendLater(email, fmt.Sprintf("Invitation dans l'équipe %s / Invitation to the %s team", c.team.Name, c.team.Name),
			fmt.Sprintf("%[1]s vous invite dans l'équipe « %[2]s » sur %[3]s.\n\n"+
				"1. %[1]s vous envoie un lien d'invitation (agentcompanion://…) par message direct : ouvrez-le, ou collez-le dans Agent Companion, Réglages › Équipe.\n"+
				"2. Un second e-mail vous apporte un code à 6 chiffres : saisissez-le. Le Mac de %[1]s vous fait ensuite entrer tout seul.\n\n"+
				"---\n\n"+
				"%[1]s invites you to the \"%[2]s\" team on %[3]s.\n\n"+
				"1. %[1]s sends you an invitation link (agentcompanion://…) by direct message: open it, or paste it in Agent Companion, Settings › Team.\n"+
				"2. A second email brings you a 6-digit code: enter it. %[1]s's Mac then lets you in on its own.\n",
				c.account.Email, c.team.Name, a.cfg.ServerName))
	}
	writeJSON(w, 201, map[string]any{"invitation": inv, "avis_envoye": notice})
}

func (a *API) teamInvitations(w http.ResponseWriter, r *http.Request, c *caller) {
	l, err := a.store.invitationsWhere(`equipe = ? AND close IS NULL`, c.team.ID)
	if err != nil {
		internal(w, err)
		return
	}
	// Pour une invitation à laquelle l'invité a répondu, les clés publiques de
	// son appareil : celui qui a invité vérifie la preuve (HMAC du secret sur
	// l'appareil entier) avant de l'inscrire au registre. Le serveur ne peut pas
	// les substituer sans connaître le secret.
	out := make([]map[string]any, 0, len(l))
	for _, inv := range l {
		if c.role != "admin" && inv.By != c.account.ID {
			continue
		}
		o := map[string]any{"invitation": inv}
		if inv.Device != nil {
			if d, err := a.store.deviceByID(*inv.Device); err == nil && d.Revoked == nil {
				o["appareil"] = d
			}
		}
		out = append(out, o)
	}
	writeJSON(w, 200, map[string]any{"invitations": out})
}

func (a *API) myInvitations(w http.ResponseWriter, r *http.Request, c *caller) {
	l, err := a.store.invitationsWhere(`email = ? AND close IS NULL AND expire > ?`, c.account.Email, now())
	if err != nil {
		internal(w, err)
		return
	}
	out := make([]map[string]any, 0, len(l))
	for _, inv := range l {
		t, err := a.store.team(inv.Team)
		if err != nil {
			continue
		}
		out = append(out, map[string]any{"invitation": inv, "equipe": map[string]string{"id": t.ID, "nom": t.Name}})
	}
	writeJSON(w, 200, map[string]any{"invitations": out})
}

// answer : l'invité dépose la preuve qu'il connaît le secret (HMAC de ses clés
// publiques). Le serveur ne peut pas la vérifier, il n'a que l'empreinte du
// secret : c'est l'admin qui la vérifie avant d'approuver.
func (a *API) answer(w http.ResponseWriter, r *http.Request, c *caller) {
	inv, err := a.store.invitation(r.PathValue("inv"))
	if err != nil || inv.Email != c.account.Email || inv.closed != nil || inv.Expires < now() {
		fail(w, 404, "invitation", "invitation inconnue ou expirée")
		return
	}
	var in struct {
		Proof string `json:"preuve"`
	}
	if !decode(w, r, &in) {
		return
	}
	if len(in.Proof) != 64 {
		fail(w, 400, "preuve", "preuve attendue (HMAC-SHA-256 en hexadécimal)")
		return
	}
	if err := a.store.answerInvitation(inv.ID, c.device.ID, strings.ToLower(in.Proof)); err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"repondu": true})
}

// approve : celui qui a invité, après avoir inscrit l'appareil au registre, le fait membre sur le serveur. Un
// admin approuve toute invitation ; un membre, la sienne, et seulement pour un appareil de son propre compte.
func (a *API) approve(w http.ResponseWriter, r *http.Request, c *caller) {
	inv, err := a.store.invitation(r.PathValue("inv"))
	if err != nil || inv.Team != c.team.ID || inv.closed != nil || (c.role != "admin" && inv.By != c.account.ID) {
		fail(w, 404, "invitation", "invitation inconnue")
		return
	}
	if inv.Device == nil {
		fail(w, 409, "invitation", "l'invité n'a pas encore répondu")
		return
	}
	dev, err := a.store.deviceByID(*inv.Device)
	if err != nil || dev.Revoked != nil {
		fail(w, 409, "invitation", "l'appareil de l'invité a été retiré")
		return
	}
	if c.role != "admin" && dev.Account != c.account.ID {
		fail(w, 403, "admin", "réservé aux admins de l'équipe")
		return
	}
	// Membre sur le serveur seulement s'il l'est au registre : l'entrée d'ajout, signée par celui qui a vérifié la
	// preuve, doit déjà y être.
	a.reg.Lock()
	st, _, err := a.registryState(c.team.ID)
	a.reg.Unlock()
	if err != nil {
		fail(w, 409, "registre", err.Error())
		return
	}
	if m, ok := st.devices[dev.ID]; !ok || m.removedAt != 0 || m.dev.Account != dev.Account {
		fail(w, 409, "invitation", "l'appareil de l'invité n'est pas encore inscrit au registre de l'équipe")
		return
	}
	if err := a.store.addMember(c.team.ID, dev.Account, "membre"); err != nil {
		internal(w, err)
		return
	}
	if err := a.store.closeInvitation(inv.ID); err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"membre": dev.Account, "appareil": dev})
}

func (a *API) cancelInvitation(w http.ResponseWriter, r *http.Request, c *caller) {
	inv, err := a.store.invitation(r.PathValue("inv"))
	if err != nil || inv.Team != c.team.ID || (c.role != "admin" && inv.By != c.account.ID) {
		fail(w, 404, "invitation", "invitation inconnue")
		return
	}
	if err := a.store.closeInvitation(inv.ID); err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"annulee": inv.ID})
}

// removeMember : un admin retire un membre, ou un membre se retire lui-même.
// Le dernier admin ne peut pas partir. Les identités NATS du membre sont
// coupées ; la nouvelle époque de clé est écrite par l'app dans le registre.
func (a *API) removeMember(w http.ResponseWriter, r *http.Request, c *caller) {
	target := r.PathValue("compte")
	if target != c.account.ID && c.role != "admin" {
		fail(w, 403, "admin", "réservé aux admins de l'équipe")
		return
	}
	role, err := a.store.role(c.team.ID, target)
	if err != nil {
		internal(w, err)
		return
	}
	if role == "" {
		fail(w, 404, "membre", "membre inconnu")
		return
	}
	if role == "admin" {
		n, err := a.store.adminCount(c.team.ID)
		if err != nil {
			internal(w, err)
			return
		}
		if n <= 1 {
			fail(w, 409, "dernier_admin", "nommer un autre admin avant de retirer le dernier")
			return
		}
	}
	devs, err := a.store.devicesOf(target)
	if err != nil {
		internal(w, err)
		return
	}
	if err := a.store.removeMember(c.team.ID, target); err != nil {
		internal(w, err)
		return
	}
	ids := make([]string, len(devs))
	for i, d := range devs {
		ids[i] = d.ID
	}
	a.mu.Lock()
	err = a.nats.revoke(c.team, ids)
	a.mu.Unlock()
	if err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"retire": target})
}

func (a *API) setRole(w http.ResponseWriter, r *http.Request, c *caller) {
	var in struct {
		Role string `json:"role"`
	}
	if !decode(w, r, &in) {
		return
	}
	if in.Role != "admin" && in.Role != "membre" {
		fail(w, 400, "role", "rôle attendu : admin ou membre")
		return
	}
	target := r.PathValue("compte")
	cur, err := a.store.role(c.team.ID, target)
	if err != nil {
		internal(w, err)
		return
	}
	if cur == "" {
		fail(w, 404, "membre", "membre inconnu")
		return
	}
	if cur == "admin" && in.Role == "membre" {
		if n, _ := a.store.adminCount(c.team.ID); n <= 1 {
			fail(w, 409, "dernier_admin", "l'équipe doit garder au moins un admin")
			return
		}
	}
	if err := a.store.setRole(c.team.ID, target, in.Role); err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"compte": target, "role": in.Role})
}

// --- Registre et enveloppes -------------------------------------------------

func parseP256(b64 string) (*ecdsa.PublicKey, error) {
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return nil, errors.New("clé publique : base64 invalide")
	}
	k, err := ecdsa.ParseUncompressedPublicKey(elliptic.P256(), raw)
	if err != nil {
		return nil, errors.New("clé publique : P-256 non compressée (x963) attendue")
	}
	return k, nil
}

// verifyP256 vérifie une signature ECDSA P-256 brute (r‖s, 64 octets), comme
// la rend CryptoKit (`rawRepresentation`), sur le SHA-256 du message.
func verifyP256(key *ecdsa.PublicKey, msg []byte, sigB64 string) bool {
	sig, err := base64.StdEncoding.DecodeString(sigB64)
	if err != nil || len(sig) != 64 {
		return false
	}
	h := sha256.Sum256(msg)
	r := new(big.Int).SetBytes(sig[:32])
	s := new(big.Int).SetBytes(sig[32:])
	return ecdsa.Verify(key, h[:], r, s)
}

func (a *API) getRegistry(w http.ResponseWriter, r *http.Request, c *caller) {
	after, _ := strconv.ParseInt(r.URL.Query().Get("depuis"), 10, 64)
	l, err := a.store.registry(c.team.ID, after)
	if err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"entrees": l})
}

// registryState rejoue le registre d'une équipe. Sans entrée, rend un état vide. À appeler sous a.reg.
func (a *API) registryState(team string) (*teamState, int, error) {
	l, err := a.store.registry(team, 0)
	if err != nil {
		return nil, 0, err
	}
	st := newTeamState(team)
	for _, e := range l {
		next, err := st.apply(registryRecord{Seq: int(e.Seq), Previous: e.Previous, Digest: e.Digest, Entry: e.Entry, Signature: e.Signature, Device: e.Device})
		if err != nil {
			return nil, len(l), fmt.Errorf("le registre de cette équipe ne se relit pas (%v) : une équipe d'avant le protocole v2 se recrée", err)
		}
		st = next
	}
	return st, len(l), nil
}

const (
	maxEntryBytes    = 64 << 10
	maxEnvelopeBytes = 4096
	entryClockSkew   = 10 * 60_000
)

// postRegistry ajoute une entrée signée par l'appareil appelant, avec les enveloppes de clé qu'elle justifie.
//
// Le serveur rejoue le registre avec les règles des apps et refuse ce qu'elles refuseraient : une entrée admise
// à tort resterait dans le registre pour toujours et le rendrait illisible à toute l'équipe. Il ne peut pas pour
// autant en fabriquer une : chaque app vérifie les signatures de son côté.
//
// Enveloppes : une entrée qui ouvre une époque (création, retrait, rotation) en apporte une par appareil actif ;
// un ajout en apporte une par appareil ajouté, pour l'époque en cours ; les autres entrées n'en apportent pas.
// Tout part dans la même écriture, et aucune autre route ne dépose d'enveloppe : personne ne remplace celle d'un
// autre, et une époque ne s'ouvre pas sans ses clés.
func (a *API) postRegistry(w http.ResponseWriter, r *http.Request, c *caller) {
	var in struct {
		Entry     string            `json:"entree"`
		Signature string            `json:"signature"`
		Epoch     int64             `json:"epoque"`
		Envelopes map[string]string `json:"enveloppes"`
	}
	if !decode(w, r, &in) {
		return
	}
	raw, err := base64.StdEncoding.DecodeString(in.Entry)
	if err != nil || len(raw) == 0 || len(raw) > maxEntryBytes {
		fail(w, 400, "entree", "entrée attendue en base64, 64 Kio au plus")
		return
	}
	sig, err := base64.StdEncoding.DecodeString(in.Signature)
	if err != nil || len(sig) != 64 {
		fail(w, 400, "signature", "signature attendue en base64 (64 octets)")
		return
	}
	body, err := parseRegistryBody(raw)
	if err != nil {
		fail(w, 400, "entree", "entrée refusée : "+err.Error())
		return
	}
	if d := body.Date - now(); d > entryClockSkew || d < -entryClockSkew {
		fail(w, 400, "horloge", "la date de l'entrée s'écarte de plus de dix minutes de l'heure du serveur : régler l'horloge de ce Mac")
		return
	}
	// Ce que le serveur range est ce qu'il a décodé, réécrit en base64 canonique : les apps le relisent avec un
	// autre décodeur.
	rec := registryRecord{Seq: int(body.Seq), Previous: body.Previous, Entry: base64.StdEncoding.EncodeToString(raw),
		Signature: base64.StdEncoding.EncodeToString(sig), Device: c.device.ID}

	a.reg.Lock()
	defer a.reg.Unlock()
	st, n, err := a.registryState(c.team.ID)
	if err != nil {
		fail(w, 400, "registre", err.Error())
		return
	}
	if body.Seq != int64(n)+1 || body.Previous != st.head {
		fail(w, 409, "registre", errChain.Error())
		return
	}
	next, err := st.apply(rec)
	if err != nil {
		fail(w, 400, "entree", "entrée refusée : "+err.Error())
		return
	}
	// Destinataires attendus des enveloppes.
	var targets []string
	epoch := int64(next.epoch)
	if next.opened != 0 {
		targets = next.activeDevices()
	} else {
		targets = next.added
	}
	if len(targets) == 0 && len(in.Envelopes) != 0 {
		fail(w, 400, "enveloppes", "cette entrée n'ouvre pas d'époque et n'ajoute pas d'appareil : aucune enveloppe attendue")
		return
	}
	if len(targets) != 0 && (in.Epoch != epoch || len(in.Envelopes) != len(targets)) {
		fail(w, 400, "enveloppes", fmt.Sprintf("enveloppes attendues pour l'époque %d : une par appareil concerné (%d)", epoch, len(targets)))
		return
	}
	envelopes := map[string]string{}
	for _, dev := range targets {
		blob, ok := in.Envelopes[dev]
		d, err := base64.StdEncoding.DecodeString(blob)
		if !ok || err != nil || len(d) <= 65 || len(blob) > maxEnvelopeBytes {
			fail(w, 400, "enveloppes", "enveloppe absente ou illisible pour "+dev)
			return
		}
		envelopes[dev] = base64.StdEncoding.EncodeToString(d)
	}
	h := sha256.Sum256(raw)
	e := &RegistryEntry{Previous: body.Previous, Digest: fmt.Sprintf("%x", h), Entry: rec.Entry, Signature: rec.Signature, Device: c.device.ID}
	if err := a.store.appendRegistry(c.team.ID, e, epoch, envelopes); errors.Is(err, errChain) {
		fail(w, 409, "registre", err.Error())
		return
	} else if err != nil {
		internal(w, err)
		return
	}
	writeJSON(w, 201, map[string]any{"entree": e})
}

func (a *API) myEnvelopes(w http.ResponseWriter, r *http.Request, c *caller) {
	m, err := a.store.envelopesFor(c.team.ID, c.device.ID)
	if err != nil {
		internal(w, err)
		return
	}
	out := map[string]string{}
	for ep, blob := range m {
		out[strconv.FormatInt(ep, 10)] = blob
	}
	writeJSON(w, 200, map[string]any{"enveloppes": out})
}

func orEmpty[T any](l []T) []T {
	if l == nil {
		return []T{}
	}
	return l
}
