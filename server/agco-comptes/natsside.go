package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/nats-io/jwt/v2"
	"github.com/nats-io/nats.go"
	"github.com/nats-io/nats.go/jetstream"
	"github.com/nats-io/nkeys"
	callout "github.com/synadia-io/callout.go"
)

// Durées de garde décidées pour l'espace (carte « Ce que le serveur a le droit
// de garder ») et durée de vie d'une identité NATS d'appareil.
const (
	messagesMaxAge = 30 * 24 * time.Hour
	cardsTTL       = 72 * time.Hour
	sendsTTL       = 7 * 24 * time.Hour
	deviceJWTLife  = time.Hour
)

// Quotas d'un compte d'équipe. Un palier d'offre, plus tard, sera un autre jeu
// de limites.
type Quotas struct {
	DiskBytes   int64 `json:"disque"`
	Streams     int64 `json:"flux"`
	Consumers   int64 `json:"consommateurs"`
	Connections int64 `json:"connexions"`
}

var defaultQuotas = Quotas{DiskBytes: 1 << 30, Streams: 16, Consumers: 200, Connections: 100}

type NATSSide struct {
	root   *Bootstrap
	store  *Store
	url    string
	sys    *nats.Conn
	svc    *nats.Conn
	auth   *callout.AuthorizationService
	quotas Quotas
	log    func(string, ...any)
}

func credsOption(creds string) nats.Option {
	t, err := jwt.ParseDecoratedJWT([]byte(creds))
	if err != nil {
		return func(*nats.Options) error { return err }
	}
	seed, err := jwt.ParseDecoratedNKey([]byte(creds))
	if err != nil {
		return func(*nats.Options) error { return err }
	}
	s, _ := seed.Seed()
	return nats.UserJWTAndSeed(t, string(s))
}

func connectNATS(url, name, creds string) (*nats.Conn, error) {
	return nats.Connect(url, nats.Name(name), credsOption(creds),
		nats.MaxReconnects(-1), nats.ReconnectWait(time.Second))
}

// start se connecte en système (pousser les comptes) et en service (auth
// callout), puis remet chaque compte d'équipe au résolveur : un serveur NATS
// vidé retrouve ainsi ses comptes au redémarrage du service.
func (n *NATSSide) start() error {
	var err error
	if n.sys, err = connectNATS(n.url, "agco-comptes-systeme", n.root.SysUserCreds); err != nil {
		return fmt.Errorf("connexion système : %w", err)
	}
	if n.svc, err = connectNATS(n.url, "agco-comptes-callout", n.root.ServiceCreds); err != nil {
		return fmt.Errorf("connexion callout : %w", err)
	}
	n.auth, err = callout.NewAuthorizationService(n.svc,
		callout.Authorizer(n.authorize),
		callout.ResponseSignerKey(kp(n.root.AuthAccountSeed)),
		callout.EncryptionKey(kp(n.root.XKeySeed)),
		callout.Logger(quietLogger{n.log}),
	)
	if err != nil {
		return fmt.Errorf("auth callout : %w", err)
	}
	teams, err := n.store.teams()
	if err != nil {
		return err
	}
	for _, t := range teams {
		if err := n.pushAccount(&t); err != nil {
			n.log("compte de l'équipe %s non poussé : %v", t.ID, err)
		}
	}
	return nil
}

func (n *NATSSide) stop() {
	if n.auth != nil {
		_ = n.auth.Stop()
	}
	if n.svc != nil {
		n.svc.Close()
	}
	if n.sys != nil {
		n.sys.Close()
	}
}

// accountClaims décrit le compte NATS d'une équipe : JetStream avec quotas,
// révocations en cours.
func (n *NATSSide) accountClaims(t *Team) (*jwt.AccountClaims, error) {
	akp := kp(t.Seed)
	ac := jwt.NewAccountClaims(pub(akp))
	ac.Name = t.ID
	ac.Limits.JetStreamLimits = jwt.JetStreamLimits{
		MemoryStorage: 0, DiskStorage: n.quotas.DiskBytes,
		Streams: n.quotas.Streams, Consumer: n.quotas.Consumers, MaxBytesRequired: true,
	}
	ac.Limits.Conn = n.quotas.Connections
	ac.Limits.Payload = 1 << 20
	rev, err := n.store.revocations(t.ID)
	if err != nil {
		return nil, err
	}
	for k, at := range rev {
		ac.RevokeAt(k, time.UnixMilli(at))
	}
	return ac, nil
}

type claimsUpdate struct {
	Data struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	} `json:"data"`
	Error *struct {
		Description string `json:"description"`
	} `json:"error"`
}

func (n *NATSSide) pushAccount(t *Team) error {
	ac, err := n.accountClaims(t)
	if err != nil {
		return err
	}
	token, err := ac.Encode(kp(n.root.OperatorSeed))
	if err != nil {
		return err
	}
	msg, err := n.sys.Request("$SYS.REQ.CLAIMS.UPDATE", []byte(token), 3*time.Second)
	if err != nil {
		return err
	}
	var r claimsUpdate
	if err := json.Unmarshal(msg.Data, &r); err != nil {
		return err
	}
	if r.Error != nil {
		return errors.New(r.Error.Description)
	}
	if r.Data.Code != 200 {
		return fmt.Errorf("résolveur : %d %s", r.Data.Code, r.Data.Message)
	}
	return nil
}

// createTeamResources crée, dans le compte de l'équipe, les flux et seaux
// décidés : messages (30 jours), cartes (72 h), kit, envois (7 jours). Tout y
// est chiffré par l'app ; le serveur ne fixe que les durées et les quotas.
func (n *NATSSide) createTeamResources(t *Team) error {
	creds, err := userCreds(kp(t.Seed), "agco-comptes", func(uc *jwt.UserClaims) { uc.Expires = time.Now().Add(5 * time.Minute).Unix() })
	if err != nil {
		return err
	}
	nc, err := nats.Connect(n.url, nats.Name("agco-comptes-equipe"), credsOption(creds))
	if err != nil {
		return err
	}
	defer nc.Close()
	js, err := jetstream.New(nc)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	share := n.quotas.DiskBytes / 4
	if _, err := js.CreateOrUpdateStream(ctx, jetstream.StreamConfig{
		Name: "MESSAGES", Subjects: []string{"msg.>"}, Storage: jetstream.FileStorage,
		MaxAge: messagesMaxAge, MaxBytes: share, MaxMsgSize: 1 << 20, Discard: jetstream.DiscardOld,
	}); err != nil {
		return fmt.Errorf("flux MESSAGES : %w", err)
	}
	if _, err := js.CreateOrUpdateKeyValue(ctx, jetstream.KeyValueConfig{
		Bucket: "cartes", History: 1, TTL: cardsTTL, MaxValueSize: 16 << 10, MaxBytes: share / 4, Storage: jetstream.FileStorage,
	}); err != nil {
		return fmt.Errorf("seau cartes : %w", err)
	}
	if _, err := js.CreateOrUpdateObjectStore(ctx, jetstream.ObjectStoreConfig{
		Bucket: "kit", MaxBytes: share / 2, Storage: jetstream.FileStorage,
	}); err != nil {
		return fmt.Errorf("objets kit : %w", err)
	}
	if _, err := js.CreateOrUpdateObjectStore(ctx, jetstream.ObjectStoreConfig{
		Bucket: "envois", TTL: sendsTTL, MaxBytes: share, Storage: jetstream.FileStorage,
	}); err != nil {
		return fmt.Errorf("objets envois : %w", err)
	}
	return nil
}

var errNoTeam = errors.New("équipe inconnue ou appareil non membre")

// deniedToDevices : ce qu'un appareil ne peut pas demander à JetStream dans le compte de son équipe. Les flux et
// seaux sont créés par le service (createTeamResources) ; un membre ne les détruit pas et ne vide
// ni les messages ni les cartes. Les objets (kit, envois) restent ouverts en écriture et en purge à tout membre :
// remplacer ou retirer un objet passe par une purge de ses morceaux, et le seau du kit reçoit aussi les
// propositions des membres, sous des noms que le serveur ne sait pas distinguer de celui du kit. Un membre peut
// donc effacer le kit publié ; il ne peut pas en faire appliquer un autre, l'app n'acceptant qu'un kit signé par
// un admin du registre.
var deniedToDevices = []string{
	"$JS.API.STREAM.CREATE.>", "$JS.API.STREAM.UPDATE.>", "$JS.API.STREAM.DELETE.>",
	"$JS.API.STREAM.PURGE.MESSAGES", "$JS.API.STREAM.PURGE.KV_cartes",
	"$JS.API.STREAM.MSG.DELETE.>", "$JS.API.STREAM.SNAPSHOT.>", "$JS.API.STREAM.RESTORE.>",
	"$JS.API.STREAM.PEER.REMOVE.>", "$JS.API.STREAM.LEADER.STEPDOWN.>", "$JS.API.CONSUMER.LEADER.STEPDOWN.>",
}

// authorize est l'auth callout : le client se présente avec la sentinelle et un
// jeton « <équipe>.<jeton d'appareil> ». Il reçoit une identité d'une heure
// dans le compte de son équipe, s'il en est membre et que l'appareil n'est pas
// révoqué.
func (n *NATSSide) authorize(req *jwt.AuthorizationRequest) (string, error) {
	team, token, ok := strings.Cut(req.ConnectOptions.Token, ".")
	if !ok || team == "" || token == "" {
		return "", errNoTeam
	}
	dev, err := n.store.deviceByToken(token)
	if err != nil {
		return "", errNoTeam
	}
	t, err := n.store.team(team)
	if err != nil {
		return "", errNoTeam
	}
	role, err := n.store.role(t.ID, dev.Account)
	if err != nil || role == "" {
		return "", errNoTeam
	}
	exp := time.Now().Add(deviceJWTLife)
	uc := jwt.NewUserClaims(req.UserNkey)
	uc.Name = dev.ID
	uc.Audience = pub(kp(t.Seed))
	uc.Expires = exp.Unix()
	// Les sujets du système et des autres comptes sont hors d'atteinte par
	// construction ; dans le compte, l'appareil lit et écrit les contenus, tous
	// chiffrés par l'app. Il n'administre pas les flux : ni création, ni
	// modification, ni suppression, et pas de purge des messages ni des cartes.
	uc.Pub.Allow.Add(">")
	uc.Sub.Allow.Add(">")
	uc.Pub.Deny.Add(deniedToDevices...)
	if err := n.store.recordIssued(req.UserNkey, t.ID, dev.ID, exp.UnixMilli()); err != nil {
		return "", err
	}
	return uc.Encode(kp(t.Seed))
}

// revoke coupe les identités NATS encore valides des appareils donnés dans une
// équipe : le compte est republié avec leurs clés révoquées, et le serveur
// ferme leurs connexions.
func (n *NATSSide) revoke(t *Team, devices []string) error {
	if err := n.store.revokeIssued(t.ID, devices); err != nil {
		return err
	}
	return n.pushAccount(t)
}

func newTeamKey() (nkeys.KeyPair, string, error) {
	k, err := nkeys.CreateAccount()
	if err != nil {
		return nil, "", err
	}
	s, _ := k.Seed()
	return k, string(s), nil
}

type quietLogger struct{ f func(string, ...any) }

func (l quietLogger) Noticef(format string, v ...any) {}
func (l quietLogger) Warnf(format string, v ...any)   { l.f(format, v...) }
func (l quietLogger) Fatalf(format string, v ...any)  { l.f(format, v...) }
func (l quietLogger) Errorf(format string, v ...any)  { l.f(format, v...) }
func (l quietLogger) Debugf(format string, v ...any)  {}
func (l quietLogger) Tracef(format string, v ...any)  {}
