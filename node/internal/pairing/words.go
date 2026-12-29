package pairing

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"unicode"

	"golang.org/x/text/unicode/norm"
)

// An eight-word code stands for eight bytes, one per word: two for the
// nameplate (16 bits, enough to find each other), six for the password (48
// bits; SPAKE2 allows a single guess per attempt). The words are only how
// people read, say or paste those bytes, so the same code can be shown in the
// language of each Mac: the joining side accepts words from any list, even
// mixed. The lists are disjoint, so a word always says which byte it is. A
// word's byte is its place in its list: reordering or editing a list breaks
// codes between two versions of the app.

// Language of the words a code is shown in.
type Language string

const (
	English Language = "en" // the default
	French  Language = "fr"
)

// ParseLanguage reads a language tag such as "en", "fr", "fr-FR" or
// "fr_FR.UTF-8". Empty means English.
func ParseLanguage(tag string) (Language, error) {
	primary := strings.ToLower(strings.TrimSpace(tag))
	if i := strings.IndexAny(primary, "-_.@"); i >= 0 {
		primary = primary[:i]
	}
	switch primary {
	case "", "en":
		return English, nil
	case "fr":
		return French, nil
	}
	return English, fmt.Errorf("unknown language for the code words: %q (expected en or fr)", tag)
}

func (l Language) words() *[256]string {
	if l == French {
		return &frenchWords
	}
	return &englishWords
}

// englishWords: 256 words of the mnemonicode list by Oren Tirosh (MIT, see
// THIRD_PARTY_NOTICES.md), made to be read over the phone. Kept: common words,
// no names or brands, the same spelling in US and UK English, a unique
// three-letter prefix, never one letter away from another word of either list
// (a typo gives an unknown word, not a wrong code), and no near-spelling of a
// French word (tiger and tigre would stand for two different bytes).
var englishWords = [256]string{
	"academy", "airport", "almond", "alpha", "animal", "antenna", "arctic", "arrow",
	"artist", "atlas", "avenue", "baker", "balloon", "banjo", "barcode", "basket",
	"battery", "bazaar", "beach", "bicycle", "biscuit", "blue", "bottle", "bravo",
	"bread", "bronze", "bucket", "button", "buzzer", "camel", "canvas", "capsule",
	"caramel", "cello", "cheese", "chicken", "cinema", "circus", "cliff", "cloud",
	"coconut", "compass", "condor", "copper", "costume", "cowboy", "cricket", "crown",
	"dance", "delta", "dinner", "doctor", "door", "drama", "dream", "drum",
	"eagle", "earth", "east", "echo", "eclipse", "emerald", "energy", "engine",
	"family", "farmer", "father", "field", "film", "fire", "fish", "flag",
	"flower", "food", "fortune", "fossil", "freedom", "friend", "frog", "fruit",
	"future", "galaxy", "gamma", "garlic", "ginger", "gold", "green", "hammer",
	"harvest", "heart", "helium", "hexagon", "holiday", "honey", "hope", "horizon",
	"hotel", "house", "idea", "indigo", "jacket", "jazz", "jester", "judo",
	"juice", "jungle", "karate", "kilo", "kimono", "king", "kitchen", "ladder",
	"lake", "laptop", "laser", "legend", "letter", "light", "lobster", "lucky",
	"lunch", "magic", "mailbox", "marble", "mayor", "milk", "monkey", "morning",
	"mother", "music", "mystery", "nebula", "nectar", "needle", "north", "novel",
	"octopus", "office", "omega", "opera", "orbit", "orca", "oregano", "origami",
	"oxygen", "panther", "paprika", "pencil", "pepper", "photo", "picnic", "pilot",
	"pinball", "pioneer", "pixel", "pizza", "pocket", "poem", "poncho", "popcorn",
	"potato", "powder", "prelude", "printer", "puma", "puzzle", "pyramid", "queen",
	"quick", "rabbit", "radio", "rainbow", "ranger", "ravioli", "rhino", "ribbon",
	"rider", "rodeo", "roof", "safari", "sailor", "salsa", "samba", "sardine",
	"scarlet", "school", "scuba", "season", "shadow", "shelf", "shirt", "shoe",
	"sigma", "simple", "sister", "slalom", "smart", "snake", "snow", "soda",
	"solar", "soprano", "south", "spark", "sphere", "spider", "spoon", "spring",
	"star", "stereo", "storm", "studio", "subway", "sugar", "summer", "sunset",
	"super", "sushi", "tango", "taxi", "teacher", "tempo", "tennis", "ticket",
	"toast", "today", "tonight", "torch", "tower", "tractor", "tripod", "truck",
	"tuna", "uncle", "unicorn", "velvet", "video", "voyage", "water", "wave",
	"weekend", "welcome", "wheel", "winter", "wizard", "wolf", "wonder", "world",
	"yellow", "yoga", "young", "yoyo", "zero", "zigzag", "zipper", "zoom",
}

// frenchWords: French words without accents.
var frenchWords = [256]string{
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

// wordIndex maps every word of every list to its byte.
var wordIndex = func() map[string]byte {
	m := make(map[string]byte, 2*256)
	for _, list := range []*[256]string{&englishWords, &frenchWords} {
		for i, w := range list {
			if _, dup := m[w]; dup {
				panic("pairing: word in two lists or twice in one: " + w)
			}
			m[w] = byte(i)
		}
	}
	return m
}()

// Code is what both sides of a pairing share: the nameplate says which
// invitation is meant, the password feeds SPAKE2. An invitation link carries
// its own; an eight-word code gives the hexadecimal form of its bytes, so the
// secret does not depend on the language the words are shown in.
type Code struct {
	Nameplate string
	Password  string
}

func codeOf(b [8]byte) Code {
	return Code{Nameplate: hex.EncodeToString(b[:2]), Password: hex.EncodeToString(b[2:])}
}

// NewCode draws an eight-word code.
func NewCode() (Code, error) {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return Code{}, err
	}
	return codeOf(b), nil
}

// Words renders an eight-word code in a language, words joined by dashes.
// False for the code of an invitation link.
func (c Code) Words(l Language) (string, bool) {
	if len(c.Nameplate) != 4 || len(c.Password) != 12 {
		return "", false
	}
	var b [8]byte
	if _, err := hex.Decode(b[:2], []byte(c.Nameplate)); err != nil {
		return "", false
	}
	if _, err := hex.Decode(b[2:], []byte(c.Password)); err != nil {
		return "", false
	}
	list := l.words()
	w := make([]string, len(b))
	for i, x := range b {
		w[i] = list[x]
	}
	return strings.Join(w, "-"), true
}

// ParseCode reads eight words from any of the lists, mixed if need be, in any
// case, with or without accents, separated by anything that is not a letter.
func ParseCode(s string) (Code, error) {
	f := strings.FieldsFunc(fold(s), func(r rune) bool { return !unicode.IsLetter(r) })
	if len(f) != 8 {
		return Code{}, errors.New("a code has eight words")
	}
	var b [8]byte
	for i, w := range f {
		x, ok := wordIndex[w]
		if !ok {
			return Code{}, errors.New("unknown word in the code: " + w)
		}
		b[i] = x
	}
	return codeOf(b), nil
}

// fold lowercases and strips accents: "Forêt" and "foret" are the same word.
func fold(s string) string {
	var out strings.Builder
	for _, r := range norm.NFD.String(strings.ToLower(s)) {
		if !unicode.Is(unicode.Mn, r) {
			out.WriteRune(r)
		}
	}
	return out.String()
}
