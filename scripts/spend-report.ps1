<#
  Dépense et budget PAR PERSONNE, lus dans la gateway (API admin, clé maître du .env).
    - outil dans les mains de l'utilisateur (Codex CLI) : clé personnelle + budget de membre d'équipe
    - application serveur (chatbot RH, reporting finance) : utilisateur final transmis par l'application
#>
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$base = "http://localhost:4000"

function Read-EnvFile([string]$path) {
    $h = @{}
    foreach ($line in Get-Content $path) { if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { $h[$matches[1]] = $matches[2] } }
    return $h
}
$envVars = Read-EnvFile (Join-Path $root ".env")
$keys = Read-EnvFile (Join-Path $root ".secrets\app-keys.env")
$admin = @{ Authorization = "Bearer $($envVars['LITELLM_MASTER_KEY'])" }
function Get-Admin([string]$path) { Invoke-RestMethod -Uri "$base$path" -Headers $admin }
function Format-Usd($v) { if ($null -eq $v -or "$v" -eq "") { "-" } else { "{0:0.000000} $" -f [double]$v } }

$rows = @()

# 1) Clés personnelles (Codex CLI)
foreach ($k in ($keys.Keys | Where-Object { $_ -like "USER_KEY_*" } | Sort-Object)) {
    $info = (Get-Admin "/key/info?key=$($keys[$k])").info
    $team = Get-Admin "/team/info?team_id=$($info.team_id)"
    $m = @($team.team_memberships | Where-Object { $_.user_id -eq $info.user_id })[0]
    $rows += [pscustomobject]@{
        Personne = $info.metadata.owner; Acces = "clé personnelle ($($info.key_alias))"; Equipe = $info.team_id
        Depense = Format-Usd $m.spend; Plafond = Format-Usd $m.litellm_budget_table.max_budget; Expire = ([string]$info.expires).Substring(0, 10)
    }
}

# 2) Utilisateurs finaux transmis par les applications serveur
foreach ($u in "bob.rh@example.com", "carla.finance@example.com") {
    try {
        $c = Get-Admin "/customer/info?end_user_id=$u"
        $rows += [pscustomobject]@{
            Personne = $u; Acces = "via l'application (champ user)"; Equipe = "-"
            Depense = Format-Usd $c.spend; Plafond = (Format-Usd $c.litellm_budget_table.max_budget) + " / " + $c.litellm_budget_table.budget_duration; Expire = "-"
        }
    } catch { }
}

Write-Host "`n--- Dépense par personne (gateway) ---"
$rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
