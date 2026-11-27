package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	"github.com/nats-io/jwt/v2"
	"github.com/nats-io/nkeys"
)

// Racine de confiance de l'espace, créée une fois par `agco-comptes init`.
//
// L'opérateur signe les comptes NATS ; le compte système sert à pousser les
// comptes d'équipe à chaud ; le compte d'authentification porte l'auth callout
// et la sentinelle, identité sans aucun droit que présentent les appareils avec
// leur jeton.
type Bootstrap struct {
	OperatorSeed    string `json:"operator_seed"`
	SysAccountSeed  string `json:"sys_account_seed"`
	SysUserCreds    string `json:"sys_user_creds"`
	AuthAccountSeed string `json:"auth_account_seed"`
	ServiceCreds    string `json:"service_creds"`
	SentinelCreds   string `json:"sentinel_creds"`
	XKeySeed        string `json:"xkey_seed"`
}

const bootstrapFile = "racine.json"

func loadBootstrap(dir string) (*Bootstrap, error) {
	b, err := os.ReadFile(filepath.Join(dir, bootstrapFile))
	if err != nil {
		return nil, err
	}
	var r Bootstrap
	if err := json.Unmarshal(b, &r); err != nil {
		return nil, fmt.Errorf("racine illisible : %w", err)
	}
	return &r, nil
}

// initRoot crée la racine si elle manque, et écrit la configuration de
// nats-server. Relancer l'image ne change pas les clés ; la configuration, elle,
// est réécrite à chaque fois depuis la racine : elle suit la version de l'image.
func initRoot(dataDir, confPath, natsStore string) (*Bootstrap, bool, error) {
	if b, err := loadBootstrap(dataDir); err == nil {
		if err := writeNATSConf(b, confPath, natsStore); err != nil {
			return nil, false, err
		}
		return b, false, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, false, err
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return nil, false, err
	}
	b, err := newBootstrap()
	if err != nil {
		return nil, false, err
	}
	raw, _ := json.MarshalIndent(b, "", " ")
	if err := os.WriteFile(filepath.Join(dataDir, bootstrapFile), raw, 0o600); err != nil {
		return nil, false, err
	}
	if err := writeNATSConf(b, confPath, natsStore); err != nil {
		return nil, false, err
	}
	return b, true, nil
}

func newBootstrap() (*Bootstrap, error) {
	okp, err := nkeys.CreateOperator()
	if err != nil {
		return nil, err
	}
	sys, err := nkeys.CreateAccount()
	if err != nil {
		return nil, err
	}
	auth, err := nkeys.CreateAccount()
	if err != nil {
		return nil, err
	}
	xkp, err := nkeys.CreateCurveKeys()
	if err != nil {
		return nil, err
	}
	sysUser, err := userCreds(sys, "systeme", nil)
	if err != nil {
		return nil, err
	}
	svcKP, err := nkeys.CreateUser()
	if err != nil {
		return nil, err
	}
	svcCreds, err := credsFor(svcKP, auth, "agco-comptes", nil)
	if err != nil {
		return nil, err
	}
	sentinel, err := userCreds(auth, "sentinelle", func(uc *jwt.UserClaims) {
		uc.Pub.Deny.Add(">")
		uc.Sub.Deny.Add(">")
	})
	if err != nil {
		return nil, err
	}
	seed := func(kp nkeys.KeyPair) string { s, _ := kp.Seed(); return string(s) }
	return &Bootstrap{
		OperatorSeed:    seed(okp),
		SysAccountSeed:  seed(sys),
		SysUserCreds:    sysUser,
		AuthAccountSeed: seed(auth),
		ServiceCreds:    svcCreds,
		SentinelCreds:   sentinel,
		XKeySeed:        seed(xkp),
	}, nil
}

func userCreds(account nkeys.KeyPair, name string, edit func(*jwt.UserClaims)) (string, error) {
	kp, err := nkeys.CreateUser()
	if err != nil {
		return "", err
	}
	return credsFor(kp, account, name, edit)
}

func credsFor(user nkeys.KeyPair, account nkeys.KeyPair, name string, edit func(*jwt.UserClaims)) (string, error) {
	pub, _ := user.PublicKey()
	uc := jwt.NewUserClaims(pub)
	uc.Name = name
	if edit != nil {
		edit(uc)
	}
	token, err := uc.Encode(account)
	if err != nil {
		return "", err
	}
	seed, _ := user.Seed()
	out, err := jwt.FormatUserConfig(token, seed)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func kp(seed string) nkeys.KeyPair {
	k, err := nkeys.FromSeed([]byte(seed))
	if err != nil {
		panic(fmt.Sprintf("graine invalide : %v", err))
	}
	return k
}

func pub(k nkeys.KeyPair) string { p, _ := k.PublicKey(); return p }

// Claims des trois jetons de la racine, recalculés à chaque écriture de la
// configuration : ils ne dépendent que des graines.
func (b *Bootstrap) operatorJWT() (string, error) {
	okp := kp(b.OperatorSeed)
	oc := jwt.NewOperatorClaims(pub(okp))
	oc.Name = "agco-espace"
	oc.SystemAccount = pub(kp(b.SysAccountSeed))
	return oc.Encode(okp)
}

func (b *Bootstrap) sysAccountJWT() (string, error) {
	ac := jwt.NewAccountClaims(pub(kp(b.SysAccountSeed)))
	ac.Name = "SYS"
	return ac.Encode(kp(b.OperatorSeed))
}

func (b *Bootstrap) authAccountJWT() (string, error) {
	ac := jwt.NewAccountClaims(pub(kp(b.AuthAccountSeed)))
	ac.Name = "AUTH"
	svc, err := jwt.DecodeUserClaims(credsJWT(b.ServiceCreds))
	if err != nil {
		return "", err
	}
	ac.Authorization.AuthUsers.Add(svc.Subject)
	ac.Authorization.AllowedAccounts.Add(jwt.AnyAccount)
	ac.Authorization.XKey = pub(kp(b.XKeySeed))
	return ac.Encode(kp(b.OperatorSeed))
}

func credsJWT(creds string) string {
	t, err := jwt.ParseDecoratedJWT([]byte(creds))
	if err != nil {
		return ""
	}
	return t
}

// writeNATSConf écrit la configuration de nats-server : mode opérateur,
// résolveur `full` (comptes d'équipe poussés à chaud), comptes système et
// d'authentification préchargés, JetStream.
func writeNATSConf(b *Bootstrap, path, store string) error {
	op, err := b.operatorJWT()
	if err != nil {
		return err
	}
	sys, err := b.sysAccountJWT()
	if err != nil {
		return err
	}
	auth, err := b.authAccountJWT()
	if err != nil {
		return err
	}
	var s strings.Builder
	fmt.Fprintf(&s, "# Écrit par agco-comptes init. Ne pas modifier à la main : relancer init.\n")
	fmt.Fprintf(&s, "server_name: agco-espace\nport: 4222\nhttp_port: 8222\nmax_payload: 1MB\n\n")
	fmt.Fprintf(&s, "operator: %q\nsystem_account: %s\n\n", op, pub(kp(b.SysAccountSeed)))
	fmt.Fprintf(&s, "resolver: {\n  type: full\n  dir: %q\n  allow_delete: false\n  interval: \"2m\"\n  timeout: \"1.9s\"\n}\n\n", filepath.Join(store, "jwt"))
	fmt.Fprintf(&s, "resolver_preload: {\n  %s: %q\n  %s: %q\n}\n\n", pub(kp(b.SysAccountSeed)), sys, pub(kp(b.AuthAccountSeed)), auth)
	fmt.Fprintf(&s, "jetstream: {\n  store_dir: %q\n}\n\n", filepath.Join(store, "js"))
	// Les apps joignent NATS par ce port, en wss:// : un proxy termine TLS devant lui (le même que devant l'API),
	// d'où no_tls. Il n'est publié que sur 127.0.0.1 par défaut. Le port 4222 sert aux services de la pile.
	fmt.Fprintf(&s, "websocket: {\n  port: %d\n  no_tls: true\n}\n", natsWebsocketPort)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	// Écriture puis renommage : nats-server ne lit jamais un fichier à moitié écrit.
	tmp := path + ".nouveau"
	if err := os.WriteFile(tmp, []byte(s.String()), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// natsWebsocketPort est le port WebSocket de nats-server dans la pile.
const natsWebsocketPort = 4223

// checkPublicNATSURL applique à l'adresse NATS annoncée aux apps la règle qu'elles appliquent elles-mêmes
// (Espace.checkedNatsURL) : hors de la machine locale, tls:// ou wss:// seulement. Le jeton d'appareil part dans le
// CONNECT ; en nats://, quelqu'un sur le chemin le lirait.
func checkPublicNATSURL(raw string) error {
	for _, r := range raw {
		if r <= 0x20 || r >= 0x7f || r == ',' {
			return errors.New("une seule adresse attendue, sans espace")
		}
	}
	u, err := url.Parse(raw)
	if err != nil || u.Hostname() == "" || u.User != nil || (u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" {
		return errors.New("adresse invalide (schéma://hôte:port attendu, sans identifiants ni chemin)")
	}
	host := u.Hostname()
	local := host == "localhost" || host == "127.0.0.1" || host == "::1"
	switch strings.ToLower(u.Scheme) {
	case "tls", "wss":
		return nil
	case "nats", "ws":
		if local {
			return nil
		}
		return errors.New("hors de la machine locale, les apps n'acceptent que tls:// ou wss:// (voir deploy/README.md, « Chiffrer NATS »)")
	default:
		return fmt.Errorf("schéma %q inconnu (tls://, wss://, ou nats:// et ws:// sur la machine locale)", u.Scheme)
	}
}
