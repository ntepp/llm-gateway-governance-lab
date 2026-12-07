"""
Mini application de démo « Assistant IA » branchée sur la gateway LiteLLM.

Elle joue le rôle d'une APPLICATION SERVEUR : c'est elle qui détient les clés
(jamais le navigateur) et qui transmet l'identité de l'utilisateur à la gateway.

  - bob   (RH)      -> clé de l'application chatbot RH      + champ "user"
  - carla (Finance) -> clé de l'application reporting       + champ "user"
  - alice (Dev)     -> sa clé PERSONNELLE (celle de Codex CLI)

Aucune dépendance : bibliothèque standard Python uniquement.
"""
import json
import os
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GATEWAY = os.environ.get("GATEWAY_URL", "http://litellm:4000")
MASTER_KEY = os.environ.get("LITELLM_MASTER_KEY", "")
KEYS_FILE = os.environ.get("KEYS_FILE", "/secrets/app-keys.env")
HERE = os.path.dirname(os.path.abspath(__file__))

USERS = [
    {"id": "bob", "name": "Bob", "email": "bob.rh@example.com", "team": "RH", "app": "Chatbot RH",
     "key_var": "APP_KEY_CHATBOT_RH", "send_user": True,
     "how": "L'application chatbot RH transmet son identité"},
    {"id": "carla", "name": "Carla", "email": "carla.finance@example.com", "team": "Finance", "app": "Reporting finance",
     "key_var": "APP_KEY_REPORTING_FINANCE", "send_user": True,
     "how": "L'application de reporting transmet son identité"},
    {"id": "alice", "name": "Alice", "email": "alice.dev@example.com", "team": "Dev", "app": "Clé personnelle (Codex)",
     "key_var": "USER_KEY_ALICE_CODEX", "send_user": False,
     "how": "Sa clé personnelle, issue du SSO"},
]


def read_keys():
    keys = {}
    with open(KEYS_FILE, encoding="utf-8") as f:
        for line in f:
            if "=" in line and not line.startswith("#"):
                k, v = line.strip().split("=", 1)
                keys[k] = v
    return keys


def gateway(method, path, key, body=None, timeout=90):
    """Appel à la gateway : renvoie (code HTTP, en-têtes, JSON)."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(GATEWAY + path, data=data, method=method,
                                 headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, dict(r.headers), json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            payload = json.loads(raw)
        except ValueError:
            payload = {"error": {"message": raw.decode(errors="replace")}}
        return e.code, dict(e.headers), payload


def model_ids(key):
    code, _, j = gateway("GET", "/v1/models", key)
    return sorted(m["id"] for m in j.get("data", [])) if code == 200 else []


def users_payload():
    keys = read_keys()
    all_models = model_ids(MASTER_KEY)
    out = []
    for u in USERS:
        allowed = model_ids(keys[u["key_var"]])
        out.append({k: u[k] for k in ("id", "name", "email", "team", "app", "how")} |
                   {"allowed": allowed, "all": all_models})
    return out


def chat(user_id, model, message):
    u = next(x for x in USERS if x["id"] == user_id)
    key = read_keys()[u["key_var"]]
    body = {"model": model, "max_tokens": 400, "messages": [{"role": "user", "content": message}]}
    if u["send_user"]:
        body["user"] = u["email"]  # l'application transmet l'utilisateur qu'elle a authentifié
    t0 = time.time()
    code, h, j = gateway("POST", "/v1/chat/completions", key, body)
    h = {k.lower(): v for k, v in h.items()}
    res = {"status": code, "duration_ms": int((time.time() - t0) * 1000), "requested": model,
           "identity": u["email"], "via": u["app"]}
    if code == 200:
        res |= {
            "content": j["choices"][0]["message"]["content"],
            "served": j.get("model"),
            "cost": h.get("x-litellm-response-cost"),
            "fallbacks": h.get("x-litellm-attempted-fallbacks", "0"),
            "guardrails": h.get("x-litellm-applied-guardrails", ""),
            "tokens": (j.get("usage") or {}).get("total_tokens"),
        }
        # Pour les modèles cloud : texte tel que le guardrail l'a transmis au fournisseur
        # (mêmes règles, recalculées par la gateway ; le journal, lui, ne stocke jamais le prompt).
        if "pii-rgpd-cloud" in (res["guardrails"] or ""):
            gc, _, g = gateway("POST", "/guardrails/apply_guardrail", MASTER_KEY,
                               {"guardrail_name": "pii-rgpd-cloud", "text": message}, timeout=15)
            if gc == 200 and g.get("response_text") and g["response_text"] != message:
                res["sent_text"] = g["response_text"]
    else:
        err = j.get("error", {}) if isinstance(j, dict) else {}
        res |= {"error": err.get("message") if isinstance(err, dict) else str(err),
                "error_type": err.get("type") if isinstance(err, dict) else None}
    return res


def spend_payload():
    keys = read_keys()
    rows = []
    for u in USERS:
        row = {"name": u["name"], "team": u["team"], "via": u["app"], "spend": None, "budget": None}
        if u["send_user"]:
            code, _, j = gateway("GET", f"/customer/info?end_user_id={u['email']}", MASTER_KEY)
            if code == 200:
                b = j.get("litellm_budget_table") or {}
                row |= {"spend": j.get("spend"), "budget": b.get("max_budget"), "period": b.get("budget_duration")}
        else:
            code, _, k = gateway("GET", f"/key/info?key={keys[u['key_var']]}", MASTER_KEY)
            if code == 200:
                info = k["info"]
                _, _, t = gateway("GET", f"/team/info?team_id={info['team_id']}", MASTER_KEY)
                m = next((x for x in t.get("team_memberships", []) if x.get("user_id") == info.get("user_id")), {})
                row |= {"spend": m.get("spend"), "budget": (m.get("litellm_budget_table") or {}).get("max_budget"),
                        "period": "équipe"}
        rows.append(row)
    return rows


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, payload, ctype="application/json; charset=utf-8"):
        data = payload if isinstance(payload, bytes) else json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        try:
            if self.path in ("/", "/index.html"):
                with open(os.path.join(HERE, "index.html"), "rb") as f:
                    return self._send(200, f.read(), "text/html; charset=utf-8")
            if self.path == "/api/users":
                return self._send(200, users_payload())
            if self.path == "/api/spend":
                return self._send(200, spend_payload())
            self._send(404, {"error": "introuvable"})
        except Exception as e:  # noqa: BLE001 - une démo ne doit jamais planter
            self._send(500, {"error": str(e)})

    def do_POST(self):
        try:
            if self.path == "/api/chat":
                n = int(self.headers.get("Content-Length", 0))
                req = json.loads(self.rfile.read(n) or b"{}")
                return self._send(200, chat(req["user"], req["model"], req["message"]))
            self._send(404, {"error": "introuvable"})
        except Exception as e:  # noqa: BLE001
            self._send(500, {"error": str(e)})

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    print("Assistant IA de démo sur http://localhost:8501", flush=True)
    ThreadingHTTPServer(("0.0.0.0", 8501), Handler).serve_forever()
