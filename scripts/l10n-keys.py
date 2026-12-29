#!/usr/bin/env python3
"""Translation keys of the app's views, as SwiftUI looks them up, checked against the French table.

`Text("…")`, `Button("…")`, `.help("…")`… take a `LocalizedStringKey`: the English text, where each
interpolation becomes a format specifier according to the type of the value (`%lld` for an integer, `%@` for a
string, `%lf` for a real). The type cannot be read from the source: this script takes it from the compiler's
typed tree (`swiftc -dump-ast`), with the compile options of the AgtApp module recorded by SwiftPM.

It also collects the texts passed to `L("…")` and `L(format: "…")` (texts held in a variable, daemon, CLI).

Usage, after a `swift build`:
    python3 -I scripts/l10n-keys.py           # keys missing from fr.lproj/Localizable.strings, French lines no
                                              # longer used, and format specifiers that differ between a key and
                                              # its French value; exits with 1 if a key is missing or differs
    python3 -I scripts/l10n-keys.py --all     # every key, as JSON (key -> file:line)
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
TABLE = os.path.join(ROOT, "Resources/bundle/fr.lproj/Localizable.strings")
SPEC = {"Int": "%lld", "Int64": "%lld", "Int32": "%d", "Int16": "%d", "Int8": "%d", "UInt": "%llu",
        "UInt64": "%llu", "UInt32": "%u", "Double": "%lf", "Float": "%f", "CGFloat": "%lf",
        "String": "%@", "Substring": "%@", "Text": "%@"}
VAL = re.compile(r'value="((?:[^"\\]|\\.)*)"')
LOC = re.compile(r"location=(\S+?):(\d+):\d+")


def compile_args():
    """AgtApp's compile command written by SwiftPM, turned into `-dump-ast`."""
    y = open(os.path.join(ROOT, ".build/debug.yaml")).read()
    m = re.search(r'"C\.AgtApp-[^"]*-debug\.module":.*?\n\s+args: (\[.*?\])\n', y, re.S)
    if not m:
        sys.exit("AgtApp compile command not found: run `swift build` first.")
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
    # A single job: in parallel, the trees of several files interleave on the same output and whole files were
    # missing from the scan (857 keys instead of 903, on 23/11).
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
            # A "%" written in the text becomes "%%" in the key of an interpolated text.
            cur["parts"].append(decode(VAL.search(line).group(1)).replace("%", "%%"))
            cur["lit"] = False
    return keys


SWIFT_LIT = re.compile(r'\bL\((?:format:\s*)?("""\n.*?\n[ \t]*"""|"(?:[^"\\\n]|\\.)*")', re.S)
ANY_LIT = re.compile(r'"""\n.*?\n[ \t]*"""|"(?:[^"\\\n]|\\.)*"', re.S)


def swift_unescape(v):
    v = re.sub(r"\\u\{([0-9A-Fa-f]+)\}", lambda m: chr(int(m.group(1), 16)), v)
    return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t", "0": "\0"}.get(m.group(1), m.group(1)), v)


def literal_text(lit):
    """Text of a one-line or multi-line (`\"\"\"`) Swift literal: the indentation of the closing delimiter is
    removed from each line, and a backslash at the end of a line joins it to the next one."""
    if not lit.startswith('"""'):
        return swift_unescape(lit[1:-1])
    lines = lit[4:].split("\n")
    indent = lines[-1][:len(lines[-1]) - len(lines[-1].lstrip())]
    body = "\n".join(l[len(indent):] if l.startswith(indent) else l.lstrip() for l in lines[:-1])
    body = re.sub(r"(?<!\\)\\\n", "", body)
    return swift_unescape(body)


def keys_from_calls():
    """Texts passed to `L("…")` and `L(format: "…")`, in every module (app, daemon, CLI)."""
    keys = {}
    for d, _, files in os.walk(os.path.join(ROOT, "Sources")):
        for f in files:
            if not f.endswith(".swift"):
                continue
            path = os.path.join(d, f)
            src = open(path, encoding="utf-8").read()
            for m in SWIFT_LIT.finditer(src):
                n = src.count("\n", 0, m.start()) + 1
                keys.setdefault(literal_text(m.group(1)), set()).add(f"{os.path.relpath(path, os.path.join(ROOT, 'Sources'))}:{n}")
    return keys


# Conversions used by the app only: "5 % of" or "80 % du" in a plain sentence are not specifiers.
PRINTF = re.compile(r"%%|%(?:(\d+)\$)?[-+0#]*\d*(?:\.\d+)?(?:ll|l|h)?([diufxX@])")


def specifiers(fmt):
    """Format specifiers by argument position: {1: "lld", 2: "@"}. `%d` and `%lld`, `%f` and `%lf` count apart."""
    out, seq = {}, 0
    for m in PRINTF.finditer(fmt):
        if m.group(0) == "%%":
            continue
        if m.group(1):
            pos = int(m.group(1))
        else:
            seq += 1
            pos = seq
        out.setdefault(pos, set()).add(re.sub(r"^%(?:\d+\$)?[-+0#]*\d*(?:\.\d+)?", "", m.group(0)))
    return out


def literals():
    """Every plain string literal of the sources: a French line can serve a text passed around in a variable
    (`tile("CPU", …)` shown with `L(title)`), which is not an `L("…")` call."""
    found = set()
    for d, _, files in os.walk(os.path.join(ROOT, "Sources")):
        for f in files:
            if f.endswith(".swift"):
                found.update(literal_text(m.group(0)) for m in ANY_LIT.finditer(open(os.path.join(d, f), encoding="utf-8").read()))
    return found


def main():
    with tempfile.NamedTemporaryFile(suffix=".ast", delete=False) as f:
        ast = f.name
    print("Typed tree of AgtApp (one to two minutes)…", file=sys.stderr)
    with open(ast, "w") as err:
        r = subprocess.run(compile_args(), cwd=ROOT, stdout=subprocess.DEVNULL, stderr=err)
    if r.returncode != 0:
        sys.exit(f"swiftc failed: see {ast}")
    keys = keys_from_ast(ast)
    os.unlink(ast)
    for k, v in keys_from_calls().items():
        keys.setdefault(k, set()).update(v)
    if "--all" in sys.argv:
        print(json.dumps({k: sorted(v) for k, v in sorted(keys.items())}, ensure_ascii=False, indent=1))
        return
    table = json.loads(subprocess.run(["plutil", "-convert", "json", "-o", "-", TABLE],
                                      capture_output=True, text=True, check=True).stdout)
    # Keys with no letter ("%@ · %@", "×%lld") and proper names stay as they are.
    missing = [(min(v), k) for k, v in keys.items()
               if k not in table and re.search(r"[A-Za-zÀ-ÿ]", re.sub(r"%(?:lld|llu|lf|d|u|f|@)", "", k))]
    for loc, k in sorted(missing):
        print(f"missing\t{loc}\t{json.dumps(k, ensure_ascii=False)}")
    mismatched = sorted(k for k, v in table.items() if specifiers(k) != specifiers(v))
    for k in mismatched:
        print(f"specifiers\t{json.dumps(k, ensure_ascii=False)}\t{json.dumps(table[k], ensure_ascii=False)}")
    lits = literals()
    unused = sorted(k for k in table if k not in keys and k not in lits)
    for k in unused:
        print(f"unused\t{json.dumps(k, ensure_ascii=False)}")
    print(f"{len(missing)} keys with no French translation out of {len(keys)}, {len(mismatched)} with different "
          f"format specifiers, {len(unused)} French lines no longer used", file=sys.stderr)
    sys.exit(1 if missing or mismatched else 0)


if __name__ == "__main__":
    main()
