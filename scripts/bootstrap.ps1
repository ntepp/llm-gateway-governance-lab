<#
  Provisionne la gouvernance dans LiteLLM via son API d'admin :
    - 3 équipes (= groupes Keycloak) avec modèles autorisés, budgets, quotas
    - 1 virtual key par application serveur (chatbot RH, reporting finance)
    - identité par personne, sur deux modèles :
        * outil dans les mains de l'utilisateur (Codex CLI) : clé PERSONNELLE,
          rattachée à l'identifiant Keycloak de la personne, budget par membre d'équipe
        * application serveur : l'application transmet l'utilisateur (champ "user"),
          budget par utilisateur final
  Idempotent : ce qui existe déjà est conservé (paramètres réalignés).
#>
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$base = "http://localhost:4000"

function Read-EnvFile([string]$path) {
    $h = @{}
    if (Test-Path $path) {
        foreach ($line in Get-Content $path) {
            if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $h[$matches[1]] = $matches[2] }
        }
    }
    return $h
}

$envVars = Read-EnvFile (Join-Path $root ".env")
$headers = @{ Authorization = "Bearer $($envVars['LITELLM_MASTER_KEY'])" }

function Invoke-Admin([string]$method, [string]$path, $body = $null) {
    $params = @{ Method = $method; Uri = "$base$path"; Headers = $headers; ContentType = "application/json" }
    if ($body) { $params.Body = ($body | ConvertTo-Json -Depth 6) }
    return Invoke-RestMethod @params
}

# ------------------------------------------------------------------ Équipes
$teams = @(
    @{ team_id = "team-dev"; team_alias = "Engineering"
       models = @("gpt-nano", "gpt-6-luna", "claude-haiku", "gemini-flash-lite", "local-qwen", "gpt-nano-panne")
       max_budget = 50; budget_duration = "30d"; tpm_limit = 200000; rpm_limit = 120
       metadata = @{ cost_center = "CC-ENG-001"; owner = "alice.dev@example.com" } },
    @{ team_id = "team-rh"; team_alias = "Ressources Humaines"
       models = @("local-qwen")   # données sensibles : modèle local uniquement
       max_budget = 5; budget_duration = "30d"; tpm_limit = 50000; rpm_limit = 30
       metadata = @{ cost_center = "CC-RH-002"; data_classification = "confidentiel"; owner = "bob.rh@example.com" } },
    @{ team_id = "team-finance"; team_alias = "Finance"
       models = @("gemini-flash-lite", "gpt-nano")
       max_budget = 1; budget_duration = "1d"; tpm_limit = 50000; rpm_limit = 10   # la démo de dépassement repose sur le plafond de la CLÉ (0,001 $), remise à zéro par prepare-demo.ps1
       metadata = @{ cost_center = "CC-FIN-003"; owner = "carla.finance@example.com" } }
)

foreach ($t in $teams) {
    $exists = $false
    try { Invoke-Admin GET "/team/info?team_id=$($t.team_id)" | Out-Null; $exists = $true } catch { }
    if ($exists) {
        # équipe existante : on réaligne modèles, budget et quotas (la dépense est conservée)
        $upd = @{} + $t; $upd.Remove("team_alias")
        Invoke-Admin POST "/team/update" $upd | Out-Null
        Write-Host "Équipe $($t.team_id) : déjà présente, paramètres réalignés"
    }
    else { Invoke-Admin POST "/team/new" $t | Out-Null; Write-Host "Équipe $($t.team_id) : créée" }
}

# ------------------------------------------------------------ Clés par app
$secretsDir = Join-Path $root ".secrets"
New-Item -ItemType Directory -Force $secretsDir | Out-Null
$keysFile = Join-Path $secretsDir "app-keys.env"
$keys = Read-EnvFile $keysFile

function New-KeyValue {
    $b = New-Object byte[] 24
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    return "sk-" + ([Convert]::ToBase64String($b)).TrimEnd('=').Replace('+', 'A').Replace('/', 'B')
}

# Applications serveur : la clé appartient à l'application, jamais à un utilisateur
$apps = @(
    @{ var = "APP_KEY_CHATBOT_RH"; key_alias = "app-chatbot-rh"; team_id = "team-rh"
       models = @("local-qwen"); max_budget = 5; budget_duration = "30d"; rpm_limit = 20
       metadata = @{ application = "chatbot-rh"; environment = "demo" } },
    @{ var = "APP_KEY_REPORTING_FINANCE"; key_alias = "app-reporting-finance"; team_id = "team-finance"
       models = @("gemini-flash-lite", "gpt-nano"); max_budget = 0.001; budget_duration = "1d"; rpm_limit = 10
       metadata = @{ application = "reporting-finance"; environment = "demo" } },
    # Assistant IA (chat/, demo chat) : une clé par équipe cliente ; l'utilisateur connecté en SSO est transmis
    @{ var = "APP_KEY_ASSISTANT_DEV"; key_alias = "app-assistant-dev"; team_id = "team-dev"
       models = @("gpt-nano", "gpt-6-luna", "claude-haiku", "gemini-flash-lite", "local-qwen", "gpt-nano-panne"); max_budget = 10; budget_duration = "30d"; rpm_limit = 60
       metadata = @{ application = "assistant-ia"; environment = "demo" } },
    @{ var = "APP_KEY_ASSISTANT_RH"; key_alias = "app-assistant-rh"; team_id = "team-rh"
       models = @("local-qwen"); max_budget = 5; budget_duration = "30d"; rpm_limit = 30
       metadata = @{ application = "assistant-ia"; environment = "demo" } },
    @{ var = "APP_KEY_ASSISTANT_FINANCE"; key_alias = "app-assistant-finance"; team_id = "team-finance"
       models = @("gemini-flash-lite", "gpt-nano"); max_budget = 1; budget_duration = "1d"; rpm_limit = 20
       metadata = @{ application = "assistant-ia"; environment = "demo" } }
)

function Set-Key($spec) {
    if ($keys.ContainsKey($spec.var)) {
        $info = $null
        try { $info = (Invoke-Admin GET "/key/info?key=$($keys[$spec.var])").info } catch { }
        if ($info -and -not $info.blocked) {
            # clé existante : on réaligne modèles, plafond et quotas (dépense et date d'expiration conservées)
            $upd = @{} + $spec; foreach ($f in "var", "team_id", "user_id", "duration") { $upd.Remove($f) }
            $upd.key = $keys[$spec.var]
            Invoke-Admin POST "/key/update" $upd | Out-Null
            Write-Host "Clé $($spec.key_alias) : déjà présente, paramètres réalignés"; return
        }
    }
    $value = New-KeyValue
    $body = @{} + $spec; $body.Remove("var"); $body.key = $value
    Invoke-Admin POST "/key/generate" $body | Out-Null
    $keys[$spec.var] = $value
    Write-Host "Clé $($spec.key_alias) : créée"
}
foreach ($a in $apps) { Set-Key $a }

# ------------------------------------------- Identité par personne (Keycloak)
# L'identifiant LiteLLM d'un utilisateur SSO est son "sub" Keycloak (GENERIC_USER_ID_ATTRIBUTE=sub) :
# on le lit dans Keycloak pour que la clé personnelle et la connexion SSO désignent la même personne.
$kcBase = "http://localhost:8080"
$kcToken = (Invoke-RestMethod -Method POST -Uri "$kcBase/realms/master/protocol/openid-connect/token" `
    -ContentType "application/x-www-form-urlencoded" `
    -Body @{ grant_type = "password"; client_id = "admin-cli"; username = "admin"; password = $envVars['KEYCLOAK_ADMIN_PASSWORD'] }).access_token
function Get-KeycloakUser([string]$username) {
    $found = @(Invoke-RestMethod -Uri "$kcBase/admin/realms/llm-gateway/users?username=$username&exact=true" -Headers @{ Authorization = "Bearer $kcToken" } |
        ForEach-Object { $_ } | Where-Object { $_.username -eq $username })
    if ($found.Count -ne 1) { throw "Utilisateur Keycloak introuvable : $username" }
    return $found[0]
}

# 1) Outil dans les mains de l'utilisateur : Codex CLI -> clé personnelle
$devs = @(
    @{ username = "alice.dev"; team_id = "team-dev"; budget_in_team = 10; var = "USER_KEY_ALICE_CODEX" }
)
foreach ($d in $devs) {
    $kc = Get-KeycloakUser $d.username
    $exists = $false
    try { Invoke-Admin GET "/user/info?user_id=$($kc.id)" | Out-Null; $exists = $true } catch { }
    if (-not $exists) {
        Invoke-Admin POST "/user/new" @{ user_id = $kc.id; user_email = $kc.email; user_role = "internal_user"; auto_create_key = $false } | Out-Null
        Write-Host "Utilisateur $($d.username) : créé dans la gateway (id Keycloak $($kc.id))"
    }
    $team = Invoke-Admin GET "/team/info?team_id=$($d.team_id)"
    $isMember = @($team.team_info.members_with_roles | Where-Object { $_.user_id -eq $kc.id }).Count -gt 0
    if (-not $isMember) {
        Invoke-Admin POST "/team/member_add" @{ team_id = $d.team_id; member = @{ user_id = $kc.id; role = "user" } } | Out-Null
    }
    # budget PAR PERSONNE dans l'équipe : fixé par l'admin, il prime sur le plafond de la clé
    Invoke-Admin POST "/team/member_update" @{ team_id = $d.team_id; user_id = $kc.id; max_budget_in_team = $d.budget_in_team } | Out-Null
    Write-Host "Utilisateur $($d.username) : membre de $($d.team_id), budget $($d.budget_in_team) $ dans l'équipe"
    Set-Key @{ var = $d.var; key_alias = "codex-$($d.username)"; user_id = $kc.id; team_id = $d.team_id; duration = "30d"
               models = @("gpt-6-luna", "gpt-nano", "claude-haiku", "gemini-flash-lite", "local-qwen", "gpt-nano-panne"); rpm_limit = 60
               metadata = @{ application = "codex-cli"; owner = $kc.email; environment = "demo" } }
}
# Les membres de team-dev peuvent créer LEURS clés depuis la console (jamais pour autrui) ; rien d'autre.
Invoke-Admin POST "/team/permissions_update" @{ team_id = "team-dev"; team_member_permissions = @("/key/generate", "/key/info", "/key/list") } | Out-Null
Write-Host "Équipe team-dev : libre-service des clés personnelles activé"

# 2) Applications serveur : l'application transmet l'utilisateur -> budget par utilisateur final
$endUsers = @(
    @{ user_id = "alice.dev@example.com";     alias = "Alice (Dev, via l'assistant IA)";           max_budget = 2;   budget_duration = "30d" },
    @{ user_id = "bob.rh@example.com";        alias = "Bob (RH, via chatbot RH)";                  max_budget = 1;   budget_duration = "30d" },
    @{ user_id = "carla.finance@example.com"; alias = "Carla (Finance, via reporting finance)";    max_budget = 0.5; budget_duration = "1d" }
)
foreach ($u in $endUsers) {
    $exists = $false
    try { Invoke-Admin GET "/customer/info?end_user_id=$($u.user_id)" | Out-Null; $exists = $true } catch { }
    if ($exists) { Invoke-Admin POST "/customer/update" $u | Out-Null; Write-Host "Utilisateur final $($u.user_id) : budget réaligné" }
    else { Invoke-Admin POST "/customer/new" $u | Out-Null; Write-Host "Utilisateur final $($u.user_id) : créé" }
}

# 3) Client Keycloak de l'assistant IA (connexion SSO de chaque utilisateur).
#    Le realm n'est importé qu'au premier démarrage : on le crée ici s'il manque.
$kcAdmin = @{ Authorization = "Bearer $kcToken" }
$chatClient = @(Invoke-RestMethod -Uri "$kcBase/admin/realms/llm-gateway/clients?clientId=demo-chat" -Headers $kcAdmin |
    ForEach-Object { $_ } | Where-Object { $_.clientId -eq "demo-chat" })
if ($chatClient.Count -eq 0) {
    $rep = @{
        clientId = "demo-chat"; name = "Assistant IA (application de démo, SSO)"; enabled = $true; protocol = "openid-connect"
        publicClient = $false; clientAuthenticatorType = "client-secret"; secret = $envVars['APP_CLIENTS_SECRET']
        standardFlowEnabled = $true; implicitFlowEnabled = $false; directAccessGrantsEnabled = $false; serviceAccountsEnabled = $false
        redirectUris = @("http://localhost:8501/callback"); webOrigins = @("http://localhost:8501")
        attributes = @{ "post.logout.redirect.uris" = "http://localhost:8501/*" }
        protocolMappers = @(@{ name = "groups"; protocol = "openid-connect"; protocolMapper = "oidc-group-membership-mapper"
            config = @{ "full.path" = "false"; "claim.name" = "groups"; "id.token.claim" = "true"; "access.token.claim" = "true"; "userinfo.token.claim" = "true" } })
    }
    Invoke-RestMethod -Method POST -Uri "$kcBase/admin/realms/llm-gateway/clients" -Headers $kcAdmin -ContentType "application/json; charset=utf-8" `
        -Body ([Text.Encoding]::UTF8.GetBytes(($rep | ConvertTo-Json -Depth 6))) | Out-Null
    Write-Host "Client Keycloak demo-chat : créé"
} else { Write-Host "Client Keycloak demo-chat : déjà présent" }

# Ancienne clé partagée de Codex (versions précédentes) : désactivée, historique conservé
if ($keys.ContainsKey("APP_KEY_CODEX_CLI")) {
    try { Invoke-Admin POST "/key/block" @{ key = $keys["APP_KEY_CODEX_CLI"] } | Out-Null; Write-Host "Clé partagée app-codex-cli : désactivée (aucun humain n'utilise de clé partagée)" } catch { }
}

$out = ($keys.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join "`n"
[IO.File]::WriteAllText($keysFile, "# Virtual keys LiteLLM (générées par bootstrap.ps1) : APP_KEY_* = applications, USER_KEY_* = personnes`n$out`n", (New-Object Text.UTF8Encoding $false))
Write-Host "Clés écrites dans .secrets/app-keys.env"
