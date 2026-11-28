package pairing

import (
	"strings"
	"testing"
)

func TestWordListsAreDisjoint(t *testing.T) {
	seen := map[string]bool{}
	for _, list := range []*[256]string{&englishWords, &frenchWords} {
		for _, w := range list {
			n := fold(w)
			if w == "" || n != w || seen[n] {
				t.Fatalf("empty, not folded, or duplicate word: %q", w)
			}
			seen[n] = true
		}
	}
}

// One typo must give an unknown word, not another valid one.
func TestEnglishWordsAreApart(t *testing.T) {
	prefixes := map[string]string{}
	for i, w := range englishWords {
		if p := prefixes[w[:3]]; p != "" {
			t.Errorf("%q and %q share their first three letters", p, w)
		}
		prefixes[w[:3]] = w
		for _, other := range englishWords[i+1:] {
			if distance(w, other) < 2 {
				t.Errorf("%q and %q are one letter apart", w, other)
			}
		}
		for _, f := range frenchWords {
			if distance(w, f) < 2 {
				t.Errorf("%q is one letter away from the French %q", w, f)
			}
		}
	}
}

func distance(a, b string) int {
	prev := make([]int, len(b)+1)
	for j := range prev {
		prev[j] = j
	}
	for i := 1; i <= len(a); i++ {
		cur := make([]int, len(b)+1)
		cur[0] = i
		for j := 1; j <= len(b); j++ {
			cost := 1
			if a[i-1] == b[j-1] {
				cost = 0
			}
			cur[j] = min(prev[j]+1, cur[j-1]+1, prev[j-1]+cost)
		}
		prev = cur
	}
	return prev[len(b)]
}

func TestCodeRoundTrip(t *testing.T) {
	for _, l := range []Language{English, French} {
		c, err := NewCode()
		if err != nil {
			t.Fatal(err)
		}
		words, ok := c.Words(l)
		if !ok {
			t.Fatalf("%s: no words for %v", l, c)
		}
		d, err := ParseCode(" " + words + " ")
		if err != nil || d != c {
			t.Fatalf("%s: parsed %v (%v), want %v", l, d, err, c)
		}
	}
}

// An English code and its French rendering are the same secret.
func TestCodeAcrossLanguages(t *testing.T) {
	c := codeOf([8]byte{0, 1, 2, 3, 252, 253, 254, 255})
	en, _ := c.Words(English)
	fr, _ := c.Words(French)
	if en != "academy-airport-almond-alpha-zero-zigzag-zipper-zoom" || fr != "abeille-abricot-acier-agneau-lotus-manchot-nenuphar-opale" {
		t.Fatalf("renderings: %q, %q", en, fr)
	}
	enWords, frWords := strings.Split(en, "-"), strings.Split(fr, "-")
	mixed := strings.Join(append(append([]string{}, enWords[:4]...), frWords[4:]...), " ")
	for _, s := range []string{en, fr, mixed} {
		d, err := ParseCode(s)
		if err != nil || d != c {
			t.Fatalf("%q: parsed %v (%v), want %v", s, d, err, c)
		}
	}
}

func TestParseCodeFoldsCaseAccentsAndSeparators(t *testing.T) {
	want, err := ParseCode("ecureuil-foret-riviere-tresor-etoile-comete-zebre-orchidee")
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{
		"Écureuil Forêt Rivière Trésor Étoile Comète Zèbre Orchidée",
		"e\u0301cureuil, fore\u0302t, rivie\u0300re, tre\u0301sor, e\u0301toile, come\u0300te, ze\u0300bre, orchide\u0301e",
		"ECUREUIL\tforet\nriviere\u2013tresor_etoile.comete;zebre / orchidee",
	} {
		got, err := ParseCode(s)
		if err != nil || got != want {
			t.Fatalf("%q: parsed %v (%v), want %v", s, got, err, want)
		}
	}
}

func TestParseCodeRejects(t *testing.T) {
	for _, s := range []string{
		"",
		"lion ours pomme train velo zebre tigre", // seven words
		"lion ours pomme train velo zebre tigre lune soleil", // nine
		"lion ours pomme train velo zebre tigre tiger",       // not in a list
		"lion ours pomme train velo zebre tigre lio",         // a prefix is not a word
	} {
		if c, err := ParseCode(s); err == nil {
			t.Fatalf("%q: accepted as %v", s, c)
		}
	}
}

// The code of an invitation link has no words.
func TestLinkCodeHasNoWords(t *testing.T) {
	if w, ok := (Code{Nameplate: "k3v9q2abcdefghij", Password: "ABCDEFGHIJKLMNOPQRSTUVWXYZ"}).Words(English); ok {
		t.Fatalf("words for a link: %q", w)
	}
	if w, ok := (Code{Nameplate: "zzzz", Password: "000000000000"}).Words(English); ok {
		t.Fatalf("words for a nameplate that is not hexadecimal: %q", w)
	}
}

func TestParseLanguage(t *testing.T) {
	for tag, want := range map[string]Language{"": English, "en": English, "en-GB": English, "FR": French, "fr_FR.UTF-8": French, "fr-CA": French} {
		if l, err := ParseLanguage(tag); err != nil || l != want {
			t.Errorf("%q: %v (%v), want %v", tag, l, err, want)
		}
	}
	for _, tag := range []string{"de", "C", "english"} {
		if _, err := ParseLanguage(tag); err == nil {
			t.Errorf("%q: accepted", tag)
		}
	}
}

func TestSPAKE2(t *testing.T) {
	ctx := []byte("A|B")
	a, _ := NewParty(true, "lion-ours-pomme-train-velo-zebre")
	b, _ := NewParty(false, "lion-ours-pomme-train-velo-zebre")
	ka, err := a.Finish(b.Msg, ctx)
	if err != nil {
		t.Fatal(err)
	}
	kb, err := b.Finish(a.Msg, ctx)
	if err != nil {
		t.Fatal(err)
	}
	if ka.Session != kb.Session || !Equal(ka.ConfirmA, kb.ConfirmA) || !Equal(ka.ConfirmB, kb.ConfirmB) {
		t.Fatal("same code, different keys")
	}
	c, _ := NewParty(false, "lion-ours-pomme-train-velo-tigre")
	kc, _ := c.Finish(a.Msg, ctx)
	ka2, _ := a.Finish(c.Msg, ctx)
	if Equal(ka2.ConfirmB, kc.ConfirmB) {
		t.Fatal("different codes, equal proofs")
	}
}
