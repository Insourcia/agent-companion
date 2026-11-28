package pairing

import (
	"crypto/rand"
	"errors"
	"strings"
)

// Words: 256 French words without accents, one byte each. They are what people
// read out or paste, so they follow the app's source language like its other
// user-facing text. Eight words = 64 bits: two for the nameplate (16 bits, long
// enough to find each other), six for the password (48 bits; SPAKE2 allows a
// single guess per attempt).
var Words = [256]string{
	"abeille", "abricot", "acier", "agneau", "aigle", "algue", "allee", "amande",
	"ananas", "ancre", "anneau", "arbre", "arche", "argent", "armoire", "astre",
	"atelier", "aurore", "avion", "badge", "baleine", "balle", "banane", "barque",
	"bassin", "bateau", "berger", "beurre", "biche", "bijou", "bison", "blason",
	"bocal", "bois", "bonnet", "bouleau", "boussole", "branche", "brique", "brume",
	"buffle", "cabane", "cactus", "cadre", "caillou", "camion", "canard", "canoe",
	"carotte", "castor", "cerise", "chalet", "chameau", "chapeau", "chat", "chemin",
	"cheval", "chocolat", "cigale", "citron", "clocher", "cobalt", "colline", "comete",
	"coquille", "corail", "corde", "coton", "crabe", "crayon", "cristal", "cuivre",
	"dauphin", "desert", "diamant", "domino", "dragon", "dune", "ecureuil", "egout",
	"elan", "email", "encre", "epice", "etang", "etoile", "fable", "facteur",
	"falaise", "farine", "faucon", "fenetre", "fer", "feuille", "figue", "flamme",
	"fleuve", "foret", "fourmi", "fraise", "frelon", "fromage", "fusee", "galet",
	"gazelle", "geyser", "girafe", "glacier", "gland", "gorille", "granit", "grenier",
	"griffon", "grotte", "guitare", "hamac", "hameau", "harpe", "herisson", "hibou",
	"homard", "horloge", "hublot", "igloo", "ile", "jardin", "jasmin", "jonquille",
	"kayak", "kiwi", "lagon", "lama", "lampe", "lapin", "lavande", "lezard",
	"licorne", "lilas", "lion", "loutre", "lune", "lynx", "magnolia", "maison",
	"mammouth", "mangue", "marmotte", "marteau", "melon", "menthe", "meteore", "miel",
	"miroir", "moulin", "mouton", "muguet", "navire", "neige", "noisette", "nuage",
	"oasis", "ocean", "olive", "ombre", "orage", "orange", "orchidee", "ours",
	"pagaie", "palmier", "panda", "papillon", "parapluie", "pastel", "pelican", "perle",
	"phare", "piano", "pierre", "pingouin", "pinson", "piment", "plage", "plume",
	"poivre", "pomme", "pont", "potiron", "prairie", "puits", "quartz", "radeau",
	"raisin", "renard", "requin", "riviere", "robot", "rocher", "roseau", "rubis",
	"ruche", "sable", "safran", "salade", "sapin", "saumon", "savane", "serpent",
	"silex", "soleil", "source", "sucre", "tambour", "tapis", "taupe", "tempete",
	"terrier", "tigre", "tilleul", "tomate", "tonnerre", "torrent", "tortue", "toucan",
	"train", "trefle", "tresor", "tulipe", "tunnel", "turquoise", "vague", "vallee",
	"vanille", "velo", "verger", "vigne", "village", "violon", "volcan", "wagon",
	"yaourt", "zebre", "zenith", "abysse", "bambou", "cascade", "fjord", "gondole",
	"hermine", "iceberg", "jaguar", "koala", "lotus", "manchot", "nenuphar", "opale",
}

var wordIndex = func() map[string]byte {
	m := make(map[string]byte, len(Words))
	for i, w := range Words {
		m[w] = byte(i)
	}
	return m
}()

// Code is a pairing code.
type Code struct {
	Nameplate string // first two words
	Password  string // last six words
}

func (c Code) String() string { return c.Nameplate + "-" + c.Password }

// NewCode draws eight words.
func NewCode() (Code, error) {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return Code{}, err
	}
	w := make([]string, 8)
	for i, x := range b {
		w[i] = Words[x]
	}
	return Code{Nameplate: strings.Join(w[:2], "-"), Password: strings.Join(w[2:], "-")}, nil
}

// ParseCode accepts words separated by dashes, spaces or commas, in any case.
func ParseCode(s string) (Code, error) {
	f := strings.FieldsFunc(strings.ToLower(s), func(r rune) bool { return r == '-' || r == ' ' || r == ',' || r == '\t' })
	if len(f) != 8 {
		return Code{}, errors.New("a code has eight words")
	}
	for _, w := range f {
		if _, ok := wordIndex[w]; !ok {
			return Code{}, errors.New("unknown word in the code: " + w)
		}
	}
	return Code{Nameplate: strings.Join(f[:2], "-"), Password: strings.Join(f[2:], "-")}, nil
}
