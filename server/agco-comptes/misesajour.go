package main

import (
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// Fichiers des mises à jour de l'app : le flux Sparkle (`appcast.xml`, notes de version comprises) et les paquets
// qu'il cite, déposés dans MISES_A_JOUR par scripts/publier-mise-a-jour.sh. Lecture seule et sans authentification :
// l'API n'est publiée que sur le tailnet, et un paquet ne contient rien de plus que l'app que chaque membre installe.
// Sparkle vérifie la signature EdDSA du flux et de chaque paquet avant de l'installer. HEAD (taille d'un paquet déjà
// publié) passe par la même route.
var updateName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]*\.(xml|zip)$`)

func (a *API) updateFile(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("fichier")
	if a.cfg.UpdatesDir == "" || !updateName.MatchString(name) || strings.Contains(name, "..") {
		http.NotFound(w, r)
		return
	}
	path := filepath.Join(a.cfg.UpdatesDir, name)
	if st, err := os.Stat(path); err != nil || !st.Mode().IsRegular() {
		http.NotFound(w, r)
		return
	}
	if strings.HasSuffix(name, ".xml") {
		// Le flux change à chaque version : jamais de copie périmée entre l'app et le serveur.
		w.Header().Set("Cache-Control", "no-cache")
	}
	http.ServeFile(w, r, path)
}
