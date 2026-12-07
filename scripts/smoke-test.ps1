<#
  Scénarios de gouvernance, joués au nom de vraies personnes :
    - alice.dev     : Codex CLI, avec SA clé personnelle (USER_KEY_ALICE_CODEX)
    - bob.rh        : chatbot RH, l'application transmet son identité (champ "user")
    - carla.finance : reporting finance, l'application transmet son identité
  Usage : smoke-test.ps1 [-Bloc Tout|Acces|Politiques|Bascule|Budget]   (ou via demo.cmd)
#>
param([ValidateSet("Tout", "Acces", "Politiques", "Bascule", "Budget")][string]$Bloc = "Tout")
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$base = "http://localhost:4000"

$keys = @{}
foreach ($line in Get-Content (Join-Path $root ".secrets\app-keys.env")) {
    if ($line -match '^([A-Z_]+)=(.*)$') { $keys[$matches[1]] = $matches[2] }
}
$bob = "bob.rh@example.com"
$carla = "carla.finance@example.com"

function Test-Chat([string]$label, [string]$key, [string]$model, [string]$user = "", [string]$prompt = "Dis bonjour en une phrase.") {
    $req = @{ model = $model; messages = @(@{ role = "user"; content = $prompt }); max_tokens = 200 }
    if ($user) { $req.user = $user }   # identité transmise par l'application serveur
    $body = $req | ConvertTo-Json -Depth 5
    try {
        $r = Invoke-WebRequest -Method POST -Uri "$base/v1/chat/completions" -UseBasicParsing `
            -Headers @{ Authorization = "Bearer $key" } -ContentType "application/json" -Body $body
        $j = $r.Content | ConvertFrom-Json
        $cost = $r.Headers["x-litellm-response-cost"]
        $fb = $r.Headers["x-litellm-attempted-fallbacks"]
        $served = $j.model
        $txt = ($j.choices[0].message.content -replace "\s+", " ")
        $color = "Green"; $note = ""
        if ($fb -and $fb -ne "0") { $color = "Magenta"; $note = " [FALLBACK x$fb]" }
        Write-Host ("[OK ] {0,-48} -> servi par {1}{2} (cost={3}) : {4}" -f $label, $served, $note, $cost, $txt.Substring(0, [Math]::Min(40, $txt.Length))) -ForegroundColor $color
    } catch {
        $msg = $_.ErrorDetails.Message
        if (-not $msg) { $msg = $_.Exception.Message }
        $code = $null; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        Write-Host ("[{0}] {1,-48} -> {2}" -f $code, $label, ($msg -replace "\s+", " ").Substring(0, [Math]::Min(140, $msg.Length))) -ForegroundColor Yellow
    }
}
function Show-Spend {
    # La dépense est enregistrée par lots : on laisse quelques secondes avant de lire le récapitulatif
    Start-Sleep -Seconds 12
    & (Join-Path $PSScriptRoot "spend-report.ps1")
}

if ($Bloc -in "Tout", "Acces") {
    Write-Host "`n--- Démo 1 · Accès autorisés : 3 fournisseurs + local, même API ---"
    Test-Chat "alice (Codex, clé perso) -> gpt-nano"            $keys.USER_KEY_ALICE_CODEX "gpt-nano"
    Test-Chat "alice (Codex, clé perso) -> claude-haiku"        $keys.USER_KEY_ALICE_CODEX "claude-haiku"
    Test-Chat "alice (Codex, clé perso) -> gemini-flash-lite"   $keys.USER_KEY_ALICE_CODEX "gemini-flash-lite"
    Test-Chat "bob (via chatbot RH) -> local-qwen"              $keys.APP_KEY_CHATBOT_RH "local-qwen" $bob
}

if ($Bloc -in "Tout", "Politiques") {
    Write-Host "`n--- Démo 3 · Politiques de gouvernance (refus attendus) ---"
    Test-Chat "bob (via chatbot RH) -> gpt-nano (cloud interdit)"  $keys.APP_KEY_CHATBOT_RH "gpt-nano" $bob
    Test-Chat "carla (via reporting) -> claude-haiku (non autorisé)" $keys.APP_KEY_REPORTING_FINANCE "claude-haiku" $carla
    Test-Chat "clé invalide"                                       "sk-invalide-123" "gemini-flash-lite"
}

if ($Bloc -in "Tout", "Bascule") {
    Write-Host "`n--- Démo 5 · Bascule : gpt-nano-panne a une clé invalide (401), la gateway bascule ---"
    Test-Chat "alice (Codex) -> gpt-nano-panne"                    $keys.USER_KEY_ALICE_CODEX "gpt-nano-panne"
    Write-Host "    L'application reçoit 200 : seul l'en-tête x-litellm-attempted-fallbacks révèle la bascule." -ForegroundColor DarkGray
}

if ($Bloc -in "Tout", "Budget") {
    Write-Host "`n--- Démo 6 · Budget finance (0.001 USD/jour) : on consomme jusqu'au refus (coût réel < 0.002 USD) ---"
    for ($i = 1; $i -le 5; $i++) {
        Test-Chat "carla (via reporting) -> gemini-flash-lite #$i" $keys.APP_KEY_REPORTING_FINANCE "gemini-flash-lite" $carla ("Analyse longue du budget trimestriel. " * 400)
    }
}

if ($Bloc -in "Tout", "Budget") { Show-Spend }
