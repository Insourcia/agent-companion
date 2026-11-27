"""Faux serveur MCP stdio pour les tests du pont (python3 -I, bibliothèque standard seulement).

Outils :
- echo {text}            : rend le texte ;
- slow {text, ms}        : rend le texte après ms millisecondes (dans un fil : plusieurs requêtes en parallèle),
                           avec deux notifications de progression si la requête porte un progressToken ;
- notify                 : émet notifications/tools/list_changed puis répond ;
- touch {uri}            : émet notifications/resources/updated pour l'URI ;
- sample                 : demande sampling/createMessage au client, attend sa réponse et la rend ;
- crash                  : sort aussitôt (code 3) ;
- stats                  : pid, nombre d'initialize reçus, abonnements, dernière requête d'initialize.
"""
import json
import os
import sys
import threading
import time

lock = threading.Lock()
state = {"initialize": 0, "subscriptions": [], "init_params": None}
waiting = {}  # id d'une requête du serveur -> (Event, [réponse])


def send(msg):
    with lock:
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


def text(t):
    return {"content": [{"type": "text", "text": t}]}


def call_tool(rid, params):
    name = params.get("name")
    args = params.get("arguments") or {}
    token = (params.get("_meta") or {}).get("progressToken")
    if name == "echo":
        send({"jsonrpc": "2.0", "id": rid, "result": text(args.get("text", ""))})
    elif name == "slow":
        def later():
            ms = args.get("ms", 100)
            if token is not None:
                for i in (1, 2):
                    send({"jsonrpc": "2.0", "method": "notifications/progress",
                          "params": {"progressToken": token, "progress": i, "total": 2}})
            time.sleep(ms / 1000.0)
            send({"jsonrpc": "2.0", "id": rid, "result": text(args.get("text", ""))})
        threading.Thread(target=later, daemon=True).start()
    elif name == "notify":
        send({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
        send({"jsonrpc": "2.0", "id": rid, "result": text("ok")})
    elif name == "touch":
        send({"jsonrpc": "2.0", "method": "notifications/resources/updated", "params": {"uri": args.get("uri")}})
        send({"jsonrpc": "2.0", "id": rid, "result": text("ok")})
    elif name == "sample":
        def ask():
            ev = threading.Event()
            box = []
            waiting["s1"] = (ev, box)
            send({"jsonrpc": "2.0", "id": "s1", "method": "sampling/createMessage",
                  "params": {"messages": [], "maxTokens": 10}})
            ev.wait(5)
            send({"jsonrpc": "2.0", "id": rid, "result": text(json.dumps(box[0] if box else None))})
        threading.Thread(target=ask, daemon=True).start()
    elif name == "crash":
        os._exit(3)
    elif name == "stats":
        with lock:
            s = {"pid": os.getpid(), "initialize": state["initialize"], "subscriptions": list(state["subscriptions"]),
                 "init_params": state["init_params"]}
        send({"jsonrpc": "2.0", "id": rid, "result": text(json.dumps(s))})
    else:
        send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": "outil inconnu"}})


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        msg = json.loads(line)
        method = msg.get("method")
        rid = msg.get("id")
        if method is None:
            # Réponse à une requête du serveur.
            entry = waiting.pop(rid, None)
            if entry:
                entry[1].append(msg)
                entry[0].set()
            continue
        if rid is None:
            continue
        params = msg.get("params") or {}
        if method == "initialize":
            with lock:
                state["initialize"] += 1
                state["init_params"] = params
            send({"jsonrpc": "2.0", "id": rid, "result": {
                "protocolVersion": params.get("protocolVersion", "2025-06-18"),
                "capabilities": {"tools": {"listChanged": True}, "resources": {"subscribe": True}},
                "serverInfo": {"name": "faux", "version": "1.0"}}})
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": rid, "result": {"tools": [
                {"name": n, "inputSchema": {"type": "object"}}
                for n in ("echo", "slow", "notify", "touch", "sample", "crash", "stats")]}})
        elif method == "tools/call":
            call_tool(rid, params)
        elif method == "resources/subscribe":
            with lock:
                state["subscriptions"].append(params.get("uri"))
            send({"jsonrpc": "2.0", "id": rid, "result": {}})
        elif method == "resources/unsubscribe":
            with lock:
                if params.get("uri") in state["subscriptions"]:
                    state["subscriptions"].remove(params.get("uri"))
            send({"jsonrpc": "2.0", "id": rid, "result": {}})
        elif method == "ping":
            send({"jsonrpc": "2.0", "id": rid, "result": {}})
        else:
            send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "méthode inconnue"}})


main()
