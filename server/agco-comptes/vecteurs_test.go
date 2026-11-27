package main

import (
	"encoding/json"
	"os"
	"strconv"
	"strings"
	"testing"
)

// vecteurs.json est produit par l'app (Tests/AgtCoreTests/EspaceVectorsTests.swift), avec des clés jetables : un
// registre réel au protocole v2 (création, ajouts, retrait qui ouvre l'époque 2) et les adresses que le registre
// admet. Le serveur doit en lire exactement ce que l'app en lit.
type vectors struct {
	Team    string `json:"equipe"`
	Genesis string `json:"creation"`
	Head    struct {
		Seq    int    `json:"seq"`
		Digest string `json:"empreinte"`
	} `json:"tete"`
	Commitments map[string]string `json:"engagements"`
	Registry    []registryRecord  `json:"registre"`
	Emails      map[string]string `json:"adresses"`
	RemovedOn   int64             `json:"retire_le"`
	EmailCases  []struct {
		Email   string `json:"adresse"`
		Allowed bool   `json:"admise"`
	} `json:"cas_adresses"`
}

func loadVectors(t *testing.T) *vectors {
	t.Helper()
	raw, err := os.ReadFile("testdata/vecteurs.json")
	if err != nil {
		t.Fatal(err)
	}
	var v vectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	return &v
}

func TestRegistreLuCommeLApp(t *testing.T) {
	v := loadVectors(t)
	st, err := replayRegistry(v.Registry, v.Team)
	if err != nil {
		t.Fatalf("le registre de l'app ne se rejoue pas : %v", err)
	}
	if st.genesis != v.Genesis || st.head != v.Head.Digest || st.seq != v.Head.Seq || st.epoch != 2 {
		t.Errorf("création, tête ou époque différentes de celles de l'app (seq %d, époque %d)", st.seq, st.epoch)
	}
	for acc, email := range v.Emails {
		if st.emails[acc] != email {
			t.Errorf("adresse de %s : %q, l'app dit %q", acc, st.emails[acc], email)
		}
	}
	for e, c := range v.Commitments {
		n, _ := strconv.Atoi(e)
		if st.commitments[n] != c {
			t.Errorf("époque %s : engagement différent de celui de l'app", e)
		}
	}
	if m := st.devices["a_victor"]; m.removedAt != 2 || m.removedOn != v.RemovedOn {
		t.Errorf("retrait de Victor : époque %d, date %d", m.removedAt, m.removedOn)
	}
}

func TestRegistreFalsifieRefuse(t *testing.T) {
	v := loadVectors(t)
	// Entrée réordonnée, signature d'une autre entrée, empreinte fausse.
	swapped := append([]registryRecord(nil), v.Registry...)
	swapped[1], swapped[2] = swapped[2], swapped[1]
	if _, err := replayRegistry(swapped, v.Team); err == nil {
		t.Error("registre réordonné accepté")
	}
	forged := append([]registryRecord(nil), v.Registry...)
	forged[2].Signature = forged[1].Signature
	if _, err := replayRegistry(forged, v.Team); err == nil || !strings.Contains(err.Error(), "signature") {
		t.Errorf("signature d'une autre entrée acceptée : %v", err)
	}
	if _, err := replayRegistry(v.Registry, "e_autre"); err == nil {
		t.Error("registre d'une autre équipe accepté")
	}
	// Le numéro que le serveur donne à une entrée doit être celui que son auteur a signé.
	renumbered := append([]registryRecord(nil), v.Registry...)
	renumbered[3].Seq = 5
	if _, err := replayRegistry(renumbered, v.Team); err == nil {
		t.Error("entrée renumérotée acceptée")
	}
}

func TestAdressesAdmisesCommeLApp(t *testing.T) {
	v := loadVectors(t)
	if len(v.EmailCases) == 0 {
		t.Fatal("vecteurs sans cas d'adresses")
	}
	for _, c := range v.EmailCases {
		if got := isRegistryEmail(c.Email); got != c.Allowed {
			t.Errorf("isRegistryEmail(%q) = %v, l'app dit %v", c.Email, got, c.Allowed)
		}
	}
}
