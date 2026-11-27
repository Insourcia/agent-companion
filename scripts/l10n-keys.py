#!/usr/bin/env python3
"""Clés de traduction des vues de l'app, telles que SwiftUI les cherche.

`Text("…")`, `Button("…")`, `.help("…")`… prennent un `LocalizedStringKey` : le texte français, où chaque
interpolation devient un format selon le type de la valeur (`%lld` pour un entier, `%@` pour une chaîne,
`%lf` pour un réel). Le type ne se lit pas dans le source : ce script le prend dans l'arbre typé du
compilateur (`swiftc -dump-ast`), avec les options de compilation du module AgtApp relevées par SwiftPM.

Il relève aussi les textes passés à `L("…")` et `L(format: "…")` (textes portés par une variable, démon, CLI).

Usage, après un `swift build` :
    python3 -I scripts/l10n-keys.py           # clés absentes de en.lproj/Localizable.strings
    python3 -I scripts/l10n-keys.py --all     # toutes les clés, en JSON (clé → fichier:ligne)
"""
import codecs
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TABLE = os.path.join(ROOT, "Resources/bundle/en.lproj/Localizable.strings")
SPEC = {"Int": "%lld", "Int64": "%lld", "Int32": "%d", "Int16": "%d", "Int8": "%d", "UInt": "%llu",
        "UInt64": "%llu", "UInt32": "%u", "Double": "%lf", "Float": "%f", "CGFloat": "%lf",
        "String": "%@", "Substring": "%@", "Text": "%@"}
VAL = re.compile(r'value="((?:[^"\\]|\\.)*)"')
LOC = re.compile(r"location=(\S+?):(\d+):\d+")


def compile_args():
    """Commande de compilation d'AgtApp écrite par SwiftPM, transformée en `-dump-ast`."""
    y = open(os.path.join(ROOT, ".build/debug.yaml")).read()
    m = re.search(r'"C\.AgtApp-[^"]*-debug\.module":.*?\n\s+args: (\[.*?\])\n', y, re.S)
    if not m:
        sys.exit("Commande de compilation d'AgtApp introuvable : lancer `swift build` d'abord.")
    a = json.loads(m.group(1))
    out, i = [a[0], "-dump-ast"], 1
    with_arg = {"-emit-module-path", "-output-file-map", "-index-store-path", "-module-cache-path"}
    alone = {"-emit-dependencies", "-emit-module", "-incremental", "-c", "-enable-batch-mode", "-parseable-output"}
    while i < len(a):
        x = a[i]
        if x in with_arg:
            i += 2
        elif x in alone or re.fullmatch(r"-j\d+", x):
            i += 1
        elif x == "-Xfrontend" and a[i + 1] in ("-entry-point-function-name", "AgtApp_main"):
            i += 2
        elif x.startswith("@"):
            out += [l.strip() for l in open(x[1:]) if l.strip()]
            i += 1
        else:
            out.append(x)
            i += 1
    # Un seul travail : en parallèle, les arbres de plusieurs fichiers s'entremêlent sur la même sortie et des
    # fichiers entiers manquaient au relevé (857 clés au lieu de 903, le 23/11).
    return out + ["-j1", "-module-cache-path", os.path.join(tempfile.gettempdir(), "agt-l10n-modulecache")]


def decode(v):
    return codecs.escape_decode(v.encode("latin-1"))[0].decode("utf-8")


def keys_from_ast(path):
    keys, cur = {}, None

    def add(k, loc):
        keys.setdefault(k, set()).add(f"{loc[0].split('/Sources/')[-1]}:{loc[1]}")

    for line in open(path, encoding="utf-8", errors="replace"):
        ind = len(line) - len(line.lstrip(" "))
        if cur is not None and ind <= cur["ind"] and line.strip():
            add("".join(cur["parts"]), cur["loc"])
            cur = None
        if cur is None:
            if '(string_literal_expr type="LocalizedStringKey"' in line:
                m, lm = VAL.search(line), LOC.search(line)
                if m and lm:
                    add(decode(m.group(1)), lm.groups())
            elif '(interpolated_string_literal_expr type="LocalizedStringKey"' in line:
                cur = {"ind": ind, "loc": LOC.search(line).groups(), "parts": [], "lit": False}
            continue
        if "LocalizedStringKey.StringInterpolation.appendLiteral\"" in line:
            cur["lit"] = True
        elif "LocalizedStringKey.StringInterpolation.appendInterpolation" in line and "decl=" in line:
            m = re.search(r'type="\(inout LocalizedStringKey\.StringInterpolation\) -> \((.*?)\) -> \(\)"', line)
            first = re.split(r",\s*", m.group(1))[0].strip() if m else "?"
            cur["parts"].append(SPEC.get(first, "%@"))
            cur["lit"] = False
        elif cur["lit"] and '(string_literal_expr type="String"' in line:
            # Un « % » écrit dans le texte devient « %% » dans la clé d'un texte à trous.
            cur["parts"].append(decode(VAL.search(line).group(1)).replace("%", "%%"))
            cur["lit"] = False
    return keys


SWIFT_LIT = re.compile(r'\bL\((?:format:\s*)?"((?:[^"\\\n]|\\.)*)"')


def swift_unescape(v):
    v = re.sub(r"\\u\{([0-9A-Fa-f]+)\}", lambda m: chr(int(m.group(1), 16)), v)
    return v.replace('\\"', '"').replace("\\n", "\n").replace("\\t", "\t").replace("\\\\", "\\")


def keys_from_calls():
    """Textes passés à `L("…")` et `L(format: "…")`, dans tous les modules (app, démon, CLI)."""
    keys = {}
    for d, _, files in os.walk(os.path.join(ROOT, "Sources")):
        for f in files:
            if not f.endswith(".swift"):
                continue
            path = os.path.join(d, f)
            for n, line in enumerate(open(path, encoding="utf-8"), 1):
                for m in SWIFT_LIT.finditer(line):
                    keys.setdefault(swift_unescape(m.group(1)), set()).add(f"{os.path.relpath(path, os.path.join(ROOT, 'Sources'))}:{n}")
    return keys


def main():
    with tempfile.NamedTemporaryFile(suffix=".ast", delete=False) as f:
        ast = f.name
    print("Arbre typé d'AgtApp (une à deux minutes)…", file=sys.stderr)
    with open(ast, "w") as err:
        r = subprocess.run(compile_args(), cwd=ROOT, stdout=subprocess.DEVNULL, stderr=err)
    if r.returncode != 0:
        sys.exit(f"swiftc a échoué : voir {ast}")
    keys = keys_from_ast(ast)
    os.unlink(ast)
    for k, v in keys_from_calls().items():
        keys.setdefault(k, set()).update(v)
    if "--all" in sys.argv:
        print(json.dumps({k: sorted(v) for k, v in sorted(keys.items())}, ensure_ascii=False, indent=1))
        return
    known = set(json.loads(subprocess.run(["plutil", "-convert", "json", "-o", "-", TABLE],
                                          capture_output=True, text=True, check=True).stdout))
    # Les clés sans lettre (« %@ · %@ », « ×%lld ») et les noms propres restent tels quels.
    missing = [(min(v), k) for k, v in keys.items()
               if k not in known and re.search(r"[A-Za-zÀ-ÿ]", re.sub(r"%(?:lld|llu|lf|d|u|f|@)", "", k))]
    for loc, k in sorted(missing):
        print(f"{loc}\t{json.dumps(k, ensure_ascii=False)}")
    print(f"{len(missing)} clés sans traduction sur {len(keys)}", file=sys.stderr)


if __name__ == "__main__":
    main()
