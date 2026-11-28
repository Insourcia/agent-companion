package identity

import (
	"os"
	"path/filepath"
	"testing"
)

func TestLoadKeepsTheSameKey(t *testing.T) {
	d := t.TempDir()
	a, err := Load(d)
	if err != nil {
		t.Fatal(err)
	}
	b, err := Load(d)
	if err != nil {
		t.Fatal(err)
	}
	if a.ID != b.ID {
		t.Fatalf("two IDs for the same directory: %s, %s", a.ID, b.ID)
	}
	st, err := os.Stat(filepath.Join(d, keyFile))
	if err != nil {
		t.Fatal(err)
	}
	if st.Mode().Perm() != 0o600 {
		t.Fatalf("key readable by other accounts: %v", st.Mode().Perm())
	}
}
