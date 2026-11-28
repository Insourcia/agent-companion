package pairing

import "testing"

func TestWordsAreDistinct(t *testing.T) {
	seen := map[string]bool{}
	for _, w := range Words {
		if w == "" || seen[w] {
			t.Fatalf("empty or duplicate word: %q", w)
		}
		seen[w] = true
	}
}

func TestCodeRoundTrip(t *testing.T) {
	c, err := NewCode()
	if err != nil {
		t.Fatal(err)
	}
	d, err := ParseCode(" " + c.String() + " ")
	if err != nil || d != c {
		t.Fatalf("parsed %v (%v), want %v", d, err, c)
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
