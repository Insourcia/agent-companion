// Command agco-relay is the peer-to-peer relay of Agent Companion.
//
// The relay connects two Macs when neither can reach the other directly: it
// holds a slot for them (circuit v2 reservation), relays their end-to-end
// encrypted traffic while DCUtR attempts a direct connection, and serves as the
// rendezvous point for pairing codes. It keeps nothing: no account, no message,
// no database. Deployment: deploy/relay/README.md.
package main

import (
	"fmt"
	"log"
	"os"
	"strings"
)

// version is set at build time (-ldflags "-X main.version=…").
var version = "dev"

const usage = `agco-relay: the peer-to-peer relay of Agent Companion

  agco-relay [serve] [options]        run the relay (default)
  agco-relay id [--data D | --key F]  print the relay's peer ID
  agco-relay probe listen --relay A   hold a slot on the relay and wait
  agco-relay probe dial --relay A <peer ID>
                                      reach a waiting machine through the relay,
                                      then watch for a direct connection
  agco-relay version

"agco-relay serve -h" lists the relay options.
`

func main() {
	// Under systemd, journald already timestamps every line.
	if os.Getenv("JOURNAL_STREAM") != "" {
		log.SetFlags(0)
	}
	args := os.Args[1:]
	cmd := "serve"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		cmd, args = args[0], args[1:]
	}
	var err error
	switch cmd {
	case "serve":
		err = cmdServe(args)
	case "id":
		err = cmdID(args)
	case "probe":
		err = cmdProbe(args)
	case "version":
		fmt.Println(version)
	case "help":
		fmt.Print(usage)
	default:
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
	if err != nil {
		log.Fatalf("agco-relay %s: %v", cmd, err)
	}
}
