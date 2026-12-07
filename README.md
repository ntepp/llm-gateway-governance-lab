# LLM Gateway — démo LiteLLM + Keycloak (Docker)

Stack locale pour montrer, en conditions réelles, ce qu'une **LLM Gateway** apporte en **sécurité**, **gouvernance** et **maîtrise des coûts** : un point d'entrée unique compatible OpenAI devant plusieurs fournisseurs et un modèle local, avec SSO, droits par équipe, budgets, filtrage des données personnelles et règles AI Act.

## Architecture

```
 Navigateur ──SSO OIDC──► Keycloak :8080  (realm llm-gateway, groupes = équipes)
     │                        ▲
     ▼                        │ back-channel (token, userinfo)
 LiteLLM UI /ui ◄──────── LiteLLM Proxy :4000 ──► Ollama (local-qwen, on-prem)
                              │   │           ──► OpenAI    gpt-5-nano, gpt-6-luna
 Applications ─virtual key──► │   │           ──► Anthropic claude-haiku-5-5
 Codex CLI    ─virtual key──► │   │           ──► Google    gemini-3.1-flash-lite
                              ▼   ▼
                         PostgreSQL  Redis (cache, quotas partagés)
```

| Service | Rôle |
|---|---|
| LiteLLM Proxy | gateway compatible OpenAI, clés virtuelles, budgets, guardrails, journal des coûts |
| Keycloak | SSO OIDC de la console ; groupes → équipes, attribut → rôle LiteLLM |
| PostgreSQL | équipes, clés, dépenses (une base et un compte par service) |
| Redis | cache de réponses, quotas partagés |
| Ollama | modèle local `qwen2.5:0.5b` pour les données sensibles |

## Prérequis

- Docker Desktop (backend WSL 2) et PowerShell 5.1+ (scripts écrits pour Windows).
- Clés API fournisseurs (facultatives : un modèle sans clé échoue, les autres fonctionnent) :
  `OPENAI_DEMO_LLM_KEY`, `ANTHROPIC_DEMO_LLM_KEY`, `GEMINI_DEMO_LLM_KEY`, dans `.env` ou en variables d'environnement.

## Démarrage

Tout passe par **`demo.cmd`**, natif Windows (il appelle les scripts PowerShell de `scripts\`) :

```
demo setup        installe et démarre la stack (première fois : génère .env, à compléter avec les clés fournisseurs)
demo prepare      remise en état avant de monter sur scène
demo acces        Démo 1 : une API, quatre modèles
demo sso          Démo 2 : ouvre la console, connexion SSO
demo chat         Assistant IA visuel (http://localhost:8501) : une personne, un modèle, un message
demo politiques   Démo 3 : refus 403 et 401
demo pii          Démo 4 : masquage et blocage des données personnelles
demo bascule      Démo 5 : bascule automatique (panne simulée)
demo budget       Démo 6 : dépassement de budget, 422
demo couts        dépense et budget par personne
demo start | stop | status | logs | bootstrap | tout | aide
```

`demo prepare` vérifie la stack, remet à zéro le budget finance, contrôle la clé personnelle d'alice et préchauffe le modèle local.

Arrêt : `docker compose down` · Remise à zéro complète : `docker compose down -v`, puis supprimer `.env` et `.secrets/`.

> `.env` et `.secrets/` sont générés localement et **ne doivent jamais être commités** (ils sont dans `.gitignore`).

## Accès

| Quoi | URL | Identifiants |
|---|---|---|
| API compatible OpenAI | http://localhost:4000/v1 | clés virtuelles dans `.secrets/app-keys.env` |
| Console LiteLLM (SSO) | http://localhost:4000/ui | utilisateurs ci-dessous, mot de passe `DEMO_USERS_PASSWORD` du `.env` |
| Console LiteLLM (secours) | http://localhost:4000/fallback/login | `UI_USERNAME` / `UI_PASSWORD` du `.env` |
| Console Keycloak | http://localhost:8080/admin | `admin` / `KEYCLOAK_ADMIN_PASSWORD` du `.env` |

### Utilisateurs Keycloak (realm `llm-gateway`)

| Utilisateur | Groupe → équipe LiteLLM | Rôle LiteLLM |
|---|---|---|
| admin.platform | — | proxy_admin |
| alice.dev | team-dev | internal_user |
| bob.rh | team-rh | internal_user |
| carla.finance | team-finance | internal_user_viewer |

### Équipes et applications

| Équipe | Modèles autorisés | Budget équipe | Applications (clé virtuelle, plafond) |
|---|---|---|---|
| team-dev | gpt-nano, gpt-6-luna, claude-haiku, gemini-flash-lite, local-qwen | 50 $ / 30 j | Codex CLI : **une clé par développeur** (`codex-alice.dev`, 30 jours), budget de 10 $ par membre |
| team-rh | **local-qwen uniquement** (données sensibles) | 5 $ / 30 j | app-chatbot-rh (5 $) |
| team-finance | gemini-flash-lite, gpt-nano | 1 $ / jour | app-reporting-finance (**0,001 $ / jour**, démo de dépassement) |

## Identité et coûts par personne

Les coûts sont suivis **par personne**, pas seulement par application, selon deux modèles :

| Type d'accès | Exemple | Qui tient la clé | Comment la personne est identifiée | Budget par personne |
|---|---|---|---|---|
| Outil dans les mains de l'utilisateur | Codex CLI | l'utilisateur | **clé personnelle**, rattachée à son identifiant Keycloak (`sub`) et à son équipe | budget de membre d'équipe, fixé par l'admin (prime sur le plafond de la clé) |
| Application serveur | chatbot RH, reporting finance | l'application | l'application transmet l'utilisateur authentifié dans le champ `user` | budget par utilisateur final (`/customer/new`) |

- Aucun humain n'utilise de clé partagée : l'ancienne clé `app-codex-cli` est désactivée par `bootstrap.ps1`.
- Les membres de `team-dev` peuvent créer **leur** clé depuis la console (`/key/generate`, `/key/info`, `/key/list`) ; une clé pour autrui ou pour une autre équipe est refusée.
- Règle de confiance. **Aujourd'hui** : la gateway authentifie l'application ; l'application transmet l'utilisateur qu'elle a authentifié (jamais une saisie libre). **Cible** : la gateway vérifie elle-même le jeton de l'utilisateur (authentification JWT, version Enterprise de LiteLLM).
- Dépense par personne à tout moment : `demo couts`.

## Assistant IA de démo (`demo chat`)

Petite application web (`chat/`, service `demo-chat`, http://localhost:8501) qui rend les démos visuelles.

- **Chaque utilisateur se connecte** avec son compte Keycloak (SSO OIDC, client `demo-chat`) : `alice.dev`, `bob.rh`, `carla.finance`.
- L'application est une **application serveur** : elle détient une clé par équipe cliente (`app-assistant-dev`, `-rh`, `-finance`), choisie selon le groupe Keycloak de la personne, et transmet l'utilisateur authentifié dans le champ `user`. Le navigateur ne voit jamais de clé.
- Chacun ne voit que **ses** modèles (lus dans la gateway avec la clé de son équipe) et **sa** consommation : dépense, budget personnel, détail par canal (assistant et, pour un développeur, Codex CLI) et dernières requêtes.
- Les modèles non autorisés restent sélectionnables, marqués 🔒, pour montrer le refus **403**.
- Chaque réponse affiche le modèle servi, la bascule éventuelle, le coût, les guardrails appliqués et la personne imputée ; pour un modèle cloud, l'encadré « texte transmis au fournisseur » montre le texte après le guardrail RGPD (`/guardrails/apply_guardrail`, mêmes règles).
- Messages types : bonjour, coordonnées client (masquage), numéro de sécu (blocage 400), notation sociale (AI Act).
- Le client Keycloak est déclaré dans le realm (installation neuve) et créé par `bootstrap.ps1` sur une stack existante.
## Modèles

| Nom gateway | Modèle fournisseur | Clé | Prix / M tokens (entrée / sortie) |
|---|---|---|---|
| `gpt-nano` | openai/gpt-5-nano | OPENAI_DEMO_LLM_KEY | 0,05 $ / 0,40 $ |
| `gpt-6-luna` | openai/gpt-6-luna | OPENAI_DEMO_LLM_KEY | 0,10 $ / 0,50 $ |
| `claude-haiku` | anthropic/claude-haiku-5-5 | ANTHROPIC_DEMO_LLM_KEY | 0,10 $ / 0,50 $ |
| `gemini-flash-lite` | gemini/gemini-3.1-flash-lite | GEMINI_DEMO_LLM_KEY | 0,25 $ / 1,50 $ |
| `local-qwen` | ollama qwen2.5:0.5b | — | 0 (on-prem) |
| `gpt-nano-panne` | openai/gpt-5-nano, **clé invalide volontaire** | — | démo 5 : bascule garantie vers `gemini-flash-lite` |

Prix issus de la table de coûts LiteLLM (novembre 2026), à vérifier sur les grilles officielles.
Bascule automatique entre fournisseurs : `gpt-nano → gemini-flash-lite → claude-haiku`.

## Scénarios de démo

| Scénario | Commande | Résultat attendu |
|---|---|---|
| Une API, quatre modèles | `demo acces` | réponses de OpenAI, Anthropic, Google et du local, avec le coût de chaque appel |
| SSO | console `/ui`, compte `alice.dev` | équipe et rôle repris de Keycloak |
| Moindre privilège | `demo politiques` | chatbot RH vers un modèle cloud : **403** |
| Budget | `demo budget` | appli finance : 1er appel accepté, suivants **422** |
| Bascule silencieuse | `demo bascule` | `gpt-nano-panne` (clé invalide volontaire) est servi par Gemini, sans erreur côté appli (en-tête `x-litellm-attempted-fallbacks`) |
| Données personnelles | `demo pii` | e-mail et téléphone masqués vers le cloud, NIR / IBAN / carte / clé AWS bloqués (**400**) |
| AI Act art. 5 | `demo pii` | « notation sociale » bloquée sur tous les modèles, local compris |

## Protection des données (RGPD) et AI Act

| Guardrail | Portée | Règles | Action |
|---|---|---|---|
| `pii-rgpd-cloud` | **modèles cloud uniquement** (attaché par modèle) | e-mail, téléphone FR (avec ou sans séparateurs) | **MASK** (`[EMAIL_REDACTED]`…) |
| | | NIR, IBAN, carte bancaire, passeport FR, clés AWS, tokens GitHub | **BLOCK** (HTTP 400) |
| `ai-act-art5` | **global**, tous modèles | pratiques interdites de l'article 5 (FR + EN) | **BLOCK** |

Le modèle local n'est pas filtré pour les données personnelles : la donnée ne quitte pas le périmètre.

Constats :
- Les règles fournies (`fr_phone`, `fr_nir`, `iban`) ne reconnaissent que les formats **sans espaces** : des expressions régulières ont été ajoutées pour les formats réels.
- Les expressions régulières ne détectent pas les **noms de personnes** (il faut un moteur de reconnaissance d'entités).
- En open source, les guardrails **par clé ou par équipe** sont réservés à la version Enterprise ; restent disponibles le global (`default_on`) et le **par modèle**.

## Codex CLI via la gateway

1. Installer Codex : `winget install OpenAI.Codex`.
2. Copier `codex/config.example.toml` vers `%USERPROFILE%\.codex\config.toml` (et `codex/claude.config.example.toml` vers `%USERPROFILE%\.codex\claude.config.toml` pour le profil Claude).
3. Placer **sa clé personnelle** dans la variable d'environnement `LITELLM_CODEX_KEY` : `USER_KEY_ALICE_CODEX` de `.secrets/app-keys.env` pour la démo, ou une clé créée depuis la console après connexion SSO.
4. `codex` utilise `gpt-6-luna` ; `codex --profile claude` utilise Claude Haiku. Les dépenses sont imputées à la personne, dans son équipe (`demo couts`).

## Limites de LiteLLM open source rencontrées

- SSO de la console : gratuit jusqu'à **5 utilisateurs**.
- Authentification des **applications par jeton OIDC** (JWT) : réservée à la version Enterprise ; les applications utilisent des clés virtuelles. Les clients `app-*` (client_credentials) sont déclarés dans Keycloak pour une éventuelle passerelle d'échange de jeton.
- Guardrails par clé ou par équipe : Enterprise.

## Arborescence

```
docker-compose.yml        stack complète
litellm/config.yaml       modèles, guardrails, routage, cache
keycloak/realm-*.json     realm importé au démarrage (secrets injectés depuis .env)
postgres/init-*.sh        une base et un compte par service
demo.cmd                  point d'entrée unique (Windows natif)
scripts/                  setup, bootstrap, smoke-test, pii-test, prepare-demo, spend-report
codex/                    exemples de configuration Codex CLI
```
