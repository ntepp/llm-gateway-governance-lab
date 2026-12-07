"""
Assistant IA de démo, branché sur la gateway LiteLLM.

Chaque utilisateur se connecte avec son compte d'entreprise (SSO Keycloak, OIDC).
L'application est une APPLICATION SERVEUR :
  - elle détient les clés de la gateway (une par équipe cliente), jamais le navigateur ;
  - elle choisit la clé selon l'équipe de l'utilisateur (claim "groups" du SSO) ;
  - elle transmet l'utilisateur qu'elle a authentifié (champ "user") : la gateway
    impute chaque appel et applique le budget de cette personne.
Chaque utilisateur ne voit que SES modèles et SA consommation.

Bibliothèque standard Python uniquement.
"""
import json
import os
import secrets
import time
import urllib.error
import urllib.parse
import urllib.request
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GATEWAY = os.environ.get("GATEWAY_URL", "http://litellm:4000")
MASTER_KEY = os.environ.get("LITELLM_MASTER_KEY", "")
KEYS_FILE = os.environ.get("KEYS_FILE", "/secrets/app-keys.env")
APP_URL = os.environ.get("APP_URL", "http://localhost:8501")
KC_PUBLIC = os.environ.get("KEYCLOAK_PUBLIC_URL", "http://localhost:8080") + "/realms/llm-gateway/protocol/openid-connect"
KC_INTERNAL = os.environ.get("KEYCLOAK_INTERNAL_URL", "http://keycloak:8080") + "/realms/llm-gateway/protocol/openid-connect"
CLIENT_ID = os.environ.get("OIDC_CLIENT_ID", "demo-chat")
CLIENT_SECRET = os.environ.get("OIDC_CLIENT_SECRET", "")
HERE = os.path.dirname(os.path.abspath(__file__))

# Équipe (groupe Keycloak) -> clé de l'application pour cette équipe
TEAMS = {
    "team-dev": {"label": "Dev", "key_var": "APP_KEY_ASSISTANT_DEV"},
    "team-rh": {"label": "RH", "key_var": "APP_KEY_ASSISTANT_RH"},
    "team-finance": {"label": "Finance", "key_var": "APP_KEY_ASSISTANT_FINANCE"},
}

SESSIONS = {}   # sid -> {"user": {...}, "id_token": ...}
PENDING = {}    # state -> horodatage (protection CSRF du retour SSO)


def read_keys():
    keys = {}
    with open(KEYS_FILE, encoding="utf-8") as f:
        for line in f:
            if "=" in line and not line.startswith("#"):
                k, v = line.strip().split("=", 1)
                keys[k] = v
    return keys


def http_json(method, url, headers=None, body=None, form=None, timeout=90):
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers = {**(headers or {}), "Content-Type": "application/x-www-form-urlencoded"}
    else:
        data = json.dumps(body).encode() if body is not None else None
        headers = {**(headers or {}), "Content-Type": "application/json"}
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, {k.lower(): v for k, v in r.headers.items()}, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            payload = json.loads(raw)
        except ValueError:
            payload = {"error": {"message": raw.decode(errors="replace")}}
        return e.code, {k.lower(): v for k, v in e.headers.items()}, payload


def gateway(method, path, key, body=None, timeout=90):
    return http_json(method, GATEWAY + path, {"Authorization": f"Bearer {key}"}, body, timeout=timeout)


def model_ids(key):
    code, _, j = gateway("GET", "/v1/models", key)
    return sorted(m["id"] for m in j.get("data", [])) if code == 200 else []


def team_of(groups):
    return next((g for g in groups or [] if g in TEAMS), None)


# ------------------------------------------------------------------ métier

def me_payload(user):
    team = user["team"]
    if not team:
        return {"authenticated": True, **user, "allowed": [], "all": [],
                "warning": "Votre compte n'appartient à aucune équipe : aucun modèle autorisé."}
    key = read_keys()[TEAMS[team]["key_var"]]
    return {"authenticated": True, **user, "team_label": TEAMS[team]["label"],
            "allowed": model_ids(key), "all": model_ids(MASTER_KEY)}


def chat(user, model, message):
    if not user["team"]:
        return {"status": 403, "error": "Aucune équipe : accès refusé par l'application."}
    key = read_keys()[TEAMS[user["team"]]["key_var"]]
    body = {"model": model, "max_tokens": 400, "user": user["email"],   # utilisateur authentifié par l'application
            "messages": [{"role": "user", "content": message}]}
    t0 = time.time()
    code, h, j = gateway("POST", "/v1/chat/completions", key, body)
    res = {"status": code, "duration_ms": int((time.time() - t0) * 1000), "requested": model, "identity": user["email"]}
    if code == 200:
        res |= {"content": j["choices"][0]["message"]["content"], "served": j.get("model"),
                "cost": h.get("x-litellm-response-cost"), "fallbacks": h.get("x-litellm-attempted-fallbacks", "0"),
                "guardrails": h.get("x-litellm-applied-guardrails", ""), "tokens": (j.get("usage") or {}).get("total_tokens")}
        # Modèles cloud : texte tel que le guardrail l'a transmis au fournisseur (mêmes règles, recalculées)
        if "pii-rgpd-cloud" in (res["guardrails"] or ""):
            gc, _, g = gateway("POST", "/guardrails/apply_guardrail", MASTER_KEY,
                               {"guardrail_name": "pii-rgpd-cloud", "text": message}, timeout=15)
            if gc == 200 and g.get("response_text") and g["response_text"] != message:
                res["sent_text"] = g["response_text"]
    else:
        err = j.get("error", {}) if isinstance(j, dict) else {}
        res |= {"error": err.get("message") if isinstance(err, dict) else str(err)}
    return res


def my_spend(user):
    """Consommation de la personne connectée, lue dans la gateway."""
    out = {"channels": [], "recent": []}
    code, _, c = gateway("GET", f"/customer/info?end_user_id={urllib.parse.quote(user['email'])}", MASTER_KEY)
    if code == 200:
        b = c.get("litellm_budget_table") or {}
        out |= {"spend": c.get("spend") or 0, "budget": b.get("max_budget"), "period": b.get("budget_duration"),
                "reset": b.get("budget_reset_at")}
    keys = read_keys()
    # Ses appels via les applications (journal de la gateway, filtré sur la personne)
    for team, t in TEAMS.items():
        app_key = keys.get(t["key_var"])
        if not app_key:
            continue
        _, _, logs = gateway("GET", f"/spend/logs?api_key={app_key}", MASTER_KEY)
        for row in logs if isinstance(logs, list) else []:
            if row.get("end_user") == user["email"]:
                out["recent"].append({"time": row.get("startTime"), "requested": row.get("model_group") or row.get("model"),
                                      "served": row.get("model"), "tokens": row.get("total_tokens"),
                                      "spend": row.get("spend"), "status": row.get("status")})
    out["recent"] = sorted(out["recent"], key=lambda r: r["time"] or "", reverse=True)[:8]
    out["channels"].append({"name": "Assistant IA et applications", "spend": out.get("spend", 0)})
    # Ses outils personnels (ex. Codex CLI) : clés personnelles dont elle est propriétaire
    for var, value in keys.items():
        if not var.startswith("USER_KEY_"):
            continue
        kc, _, k = gateway("GET", f"/key/info?key={value}", MASTER_KEY)
        info = k.get("info", {}) if kc == 200 else {}
        if (info.get("metadata") or {}).get("owner") == user["email"]:
            _, _, t = gateway("GET", f"/team/info?team_id={info['team_id']}", MASTER_KEY)
            m = next((x for x in t.get("team_memberships", []) if x.get("user_id") == info.get("user_id")), {})
            out["channels"].append({"name": f"Codex CLI (clé {info.get('key_alias')})", "spend": m.get("spend") or 0,
                                    "budget": (m.get("litellm_budget_table") or {}).get("max_budget")})
    return out


# ------------------------------------------------------------------ SSO

def login_url():
    state = secrets.token_urlsafe(24)
    PENDING[state] = time.time()
    q = urllib.parse.urlencode({"client_id": CLIENT_ID, "response_type": "code", "scope": "openid email profile",
                                "redirect_uri": f"{APP_URL}/callback", "state": state})
    return f"{KC_PUBLIC}/auth?{q}"


def finish_login(code_, state):
    if not state or PENDING.pop(state, 0) < time.time() - 600:
        raise ValueError("Retour SSO invalide ou expiré.")
    # Échange du code contre les jetons, en direct avec Keycloak (back-channel, authentifié par le secret client)
    sc, _, tok = http_json("POST", f"{KC_INTERNAL}/token", form={
        "grant_type": "authorization_code", "code": code_, "redirect_uri": f"{APP_URL}/callback",
        "client_id": CLIENT_ID, "client_secret": CLIENT_SECRET})
    if sc != 200:
        raise ValueError(f"Échange du code refusé par Keycloak ({sc}).")
    uc, _, info = http_json("GET", f"{KC_INTERNAL}/userinfo", {"Authorization": f"Bearer {tok['access_token']}"})
    if uc != 200:
        raise ValueError(f"Profil utilisateur indisponible ({uc}).")
    user = {"email": info.get("email"), "name": info.get("name") or info.get("preferred_username"),
            "username": info.get("preferred_username"), "team": team_of(info.get("groups"))}
    sid = secrets.token_urlsafe(32)
    SESSIONS[sid] = {"user": user, "id_token": tok.get("id_token")}
    return sid


class Handler(BaseHTTPRequestHandler):
    def _session(self):
        c = SimpleCookie(self.headers.get("Cookie", ""))
        sid = c["sid"].value if "sid" in c else None
        return sid, SESSIONS.get(sid)

    def _send(self, code, payload, ctype="application/json; charset=utf-8", headers=None):
        data = payload if isinstance(payload, bytes) else json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _redirect(self, url, cookie=None):
        self.send_response(302)
        self.send_header("Location", url)
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()

    def do_GET(self):
        try:
            path, _, query = self.path.partition("?")
            q = urllib.parse.parse_qs(query)
            sid, sess = self._session()
            if path in ("/", "/index.html"):
                with open(os.path.join(HERE, "index.html"), "rb") as f:
                    return self._send(200, f.read(), "text/html; charset=utf-8")
            if path == "/login":
                return self._redirect(login_url())
            if path == "/callback":
                if "error" in q:
                    return self._redirect(f"{APP_URL}/?erreur=" + urllib.parse.quote(q["error"][0]))
                new_sid = finish_login(q.get("code", [""])[0], q.get("state", [""])[0])
                return self._redirect(f"{APP_URL}/", f"sid={new_sid}; HttpOnly; SameSite=Lax; Path=/")
            if path == "/logout":
                SESSIONS.pop(sid, None)
                params = {"client_id": CLIENT_ID, "post_logout_redirect_uri": f"{APP_URL}/"}
                if sess and sess.get("id_token"):
                    params["id_token_hint"] = sess["id_token"]
                return self._redirect(f"{KC_PUBLIC}/logout?" + urllib.parse.urlencode(params),
                                      "sid=; Max-Age=0; HttpOnly; SameSite=Lax; Path=/")
            if path == "/api/me":
                return self._send(200, me_payload(sess["user"]) if sess else {"authenticated": False})
            if path == "/api/spend":
                if not sess:
                    return self._send(401, {"error": "non connecté"})
                return self._send(200, my_spend(sess["user"]))
            self._send(404, {"error": "introuvable"})
        except Exception as e:  # noqa: BLE001 - une démo ne doit jamais planter
            self._send(500, {"error": str(e)})

    def do_POST(self):
        try:
            _, sess = self._session()
            if self.path == "/api/chat":
                if not sess:
                    return self._send(401, {"status": 401, "error": "Session expirée : reconnectez-vous."})
                n = int(self.headers.get("Content-Length", 0))
                req = json.loads(self.rfile.read(n) or b"{}")
                return self._send(200, chat(sess["user"], req["model"], req["message"]))
            self._send(404, {"error": "introuvable"})
        except Exception as e:  # noqa: BLE001
            self._send(500, {"error": str(e)})

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    print(f"Assistant IA de démo sur {APP_URL}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", 8501), Handler).serve_forever()
