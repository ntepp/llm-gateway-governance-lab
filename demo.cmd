@echo off
rem ======================================================================
rem  demo.cmd - point d'entree unique de la demo LLM Gateway (Windows natif)
rem  Usage : demo ^<commande^>      ex. : demo acces
rem  Appelle les scripts PowerShell de scripts\ : rien a taper en .ps1.
rem ======================================================================
setlocal
cd /d "%~dp0"
set "RUN=powershell -NoProfile -ExecutionPolicy Bypass -File"

if "%~1"=="" goto aide
set "CMDS= setup start stop status logs bootstrap prepare acces sso chat politiques pii bascule budget couts tout aide "
echo %CMDS% | findstr /i /c:" %~1 " >nul || goto inconnue
goto cmd_%~1

:cmd_setup
%RUN% scripts\setup.ps1
goto fin

:cmd_start
docker compose up -d
goto fin

:cmd_stop
docker compose stop
goto fin

:cmd_status
docker compose ps
goto fin

:cmd_logs
docker compose logs -f --tail 50 litellm
goto fin

:cmd_bootstrap
%RUN% scripts\bootstrap.ps1
goto fin

:cmd_prepare
%RUN% scripts\prepare-demo.ps1
goto fin

:cmd_acces
%RUN% scripts\smoke-test.ps1 -Bloc Acces
goto fin

:cmd_sso
echo Demo 2 : connexion SSO. Utilisez une fenetre de navigation privee, compte alice.dev.
start "" "http://localhost:4000/ui"
goto fin

:cmd_chat
echo Assistant IA : connexion SSO avec alice.dev, bob.rh ou carla.finance (fenetre privee pour changer d'utilisateur).
docker compose up -d demo-chat >nul 2>&1
start "" "http://localhost:8501"
goto fin

:cmd_politiques
%RUN% scripts\smoke-test.ps1 -Bloc Politiques
goto fin

:cmd_pii
%RUN% scripts\pii-test.ps1
goto fin

:cmd_bascule
%RUN% scripts\smoke-test.ps1 -Bloc Bascule
goto fin

:cmd_budget
%RUN% scripts\smoke-test.ps1 -Bloc Budget
goto fin

:cmd_couts
%RUN% scripts\spend-report.ps1
goto fin

:cmd_tout
%RUN% scripts\smoke-test.ps1 -Bloc Tout
goto fin

:inconnue
echo Commande inconnue : %~1
echo.

:aide
:cmd_aide
echo.
echo  demo setup        installe et demarre la stack (premiere fois)
echo  demo start        demarre la stack          demo stop     arrete la stack
echo  demo status       etat des conteneurs       demo logs     journal de la gateway
echo  demo bootstrap    realigne equipes, cles et budgets
echo  demo prepare      remise en etat avant de monter sur scene
echo.
echo  demo acces        Demo 1 : une API, quatre modeles
echo  demo sso          Demo 2 : ouvre la console, connexion SSO
echo  demo chat         Assistant IA visuel : une personne, un modele, un message
echo  demo politiques   Demo 3 : refus 403 et 401
echo  demo pii          Demo 4 : masquage et blocage des donnees personnelles
echo  demo bascule      Demo 5 : bascule automatique (panne simulee)
echo  demo budget       Demo 6 : depassement de budget, 422
echo  demo couts        depense et budget par personne
echo  demo tout         toutes les demos d'un coup
echo.

:fin
endlocal
