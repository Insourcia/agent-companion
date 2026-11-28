// Commande agco-relais : le relais pair à pair d'Agent Companion.
//
// Le relais met deux Mac en contact quand aucun ne peut joindre l'autre en direct :
// il leur tient une place (réservation circuit v2), relaie le trafic chiffré de
// bout en bout le temps que DCUtR tente le passage en direct, et sert de point de
// rendez-vous pour les codes d'appariement. Il ne garde rien : ni compte, ni
// message, ni base. Déploiement : deploy/relais/README.md.
package main

import (
	"fmt"
	"log"
	"os"
	"strings"
)

// version est posée à la construction (-ldflags "-X main.version=…").
var version = "dev"

const usage = `agco-relais : relais pair à pair d'Agent Companion

  agco-relais [servir] [options]       fait tourner le relais (défaut)
  agco-relais id [--donnees D]         affiche l'identifiant de pair du relais
  agco-relais essai attendre --relais A
                                       tient une place sur le relais et attend
  agco-relais essai joindre --relais A <identifiant>
                                       joint une machine qui attend, par le relais,
                                       puis guette le passage en direct
  agco-relais version

« agco-relais servir -h » détaille les options du relais.
`

func main() {
	// Sous systemd, journald date déjà chaque ligne.
	if os.Getenv("JOURNAL_STREAM") != "" {
		log.SetFlags(0)
	}
	args := os.Args[1:]
	cmd := "servir"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		cmd, args = args[0], args[1:]
	}
	var err error
	switch cmd {
	case "servir":
		err = cmdServir(args)
	case "id":
		err = cmdID(args)
	case "essai":
		err = cmdEssai(args)
	case "version":
		fmt.Println(version)
	case "aide", "help":
		fmt.Print(usage)
	default:
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
	if err != nil {
		log.Fatalf("agco-relais %s : %v", cmd, err)
	}
}
