package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestMisesAJour(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "mises-a-jour")
	for name, body := range map[string]string{
		filepath.Join(dir, "appcast.xml"):               "<rss/>",
		filepath.Join(dir, "Agent-Companion-0.4.0.zip"): "zip",
		filepath.Join(dir, "notes.txt"):                 "extension refusée",
		filepath.Join(dir, "notes.html"):                "extension refusée",
		filepath.Join(root, "secret.xml"):               "hors du dossier",
	} {
		if err := os.MkdirAll(filepath.Dir(name), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(name, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Mkdir(filepath.Join(dir, "dossier.zip"), 0o755); err != nil {
		t.Fatal(err)
	}
	hs := httptest.NewServer((&API{cfg: Config{UpdatesDir: dir}}).routes())
	defer hs.Close()

	get := func(path string) (int, string, http.Header) {
		t.Helper()
		resp, err := http.Get(hs.URL + path)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, string(b), resp.Header
	}

	if code, body, h := get("/v1/mises-a-jour/appcast.xml"); code != 200 || body != "<rss/>" || h.Get("Cache-Control") != "no-cache" {
		t.Errorf("flux : %d %q, Cache-Control %q", code, body, h.Get("Cache-Control"))
	}
	if code, body, _ := get("/v1/mises-a-jour/Agent-Companion-0.4.0.zip"); code != 200 || body != "zip" {
		t.Errorf("paquet : %d %q", code, body)
	}
	for _, p := range []string{
		"/v1/mises-a-jour/absent.zip",
		"/v1/mises-a-jour/notes.txt",
		"/v1/mises-a-jour/notes.html",
		"/v1/mises-a-jour/..%2Fsecret.xml",
		"/v1/mises-a-jour/.cache.xml",
		"/v1/mises-a-jour/dossier.zip",
	} {
		if code, _, _ := get(p); code != 404 {
			t.Errorf("%s : %d, 404 attendu", p, code)
		}
	}
	// scripts/publier-mise-a-jour.sh lit la taille d'un paquet déjà publié par une requête HEAD.
	head, err := http.Head(hs.URL + "/v1/mises-a-jour/Agent-Companion-0.4.0.zip")
	if err != nil {
		t.Fatal(err)
	}
	head.Body.Close()
	if head.StatusCode != 200 || head.ContentLength != 3 {
		t.Errorf("HEAD : %d, longueur %d", head.StatusCode, head.ContentLength)
	}
	resp, err := http.Post(hs.URL+"/v1/mises-a-jour/appcast.xml", "text/xml", nil)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusMethodNotAllowed {
		t.Errorf("POST : %d, 405 attendu", resp.StatusCode)
	}

	off := httptest.NewServer((&API{}).routes())
	defer off.Close()
	resp, err = http.Get(off.URL + "/v1/mises-a-jour/appcast.xml")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 404 {
		t.Errorf("sans dossier : %d, 404 attendu", resp.StatusCode)
	}
}
