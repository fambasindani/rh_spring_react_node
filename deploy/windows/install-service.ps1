# ============================================================================
# GS-RH — installation du backend Spring Boot comme service Windows (NSSM)
#
# Usage (PowerShell normal, l'élévation est demandée automatiquement) :
#   .\install-service.ps1
#   .\install-service.ps1 -JavaExe "C:\Program Files\Eclipse Adoptium\jdk-21.0.8.9-hotspot\bin\java.exe"
#   .\install-service.ps1 -OpenFirewall      # ouvre 8083 (backend joint directement)
#
# Prérequis :
#   - app.jar présent dans C:\apps\gs-rh\backend
#   - config\application-prod.properties présent dans C:\apps\gs-rh\backend
#   - nssm.exe (C:\apps\gs-rh\tools\nssm\nssm.exe ou -NssmExe)
# ============================================================================
[CmdletBinding()]
param(
    [string]$ServiceName = 'GS-RH-Backend',
    [string]$AppDir      = 'C:\apps\gs-rh\backend',
    [string]$JarName     = 'app.jar',
    [string]$JavaExe     = '',
    [string]$NssmExe     = '',
    [int]   $Port        = 8083,
    [switch]$OpenFirewall
)

$ErrorActionPreference = 'Stop'

# --------------------------------------------------------------------------
# 0. Élévation automatique (UAC)
# --------------------------------------------------------------------------
$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $relaunch = @('-NoProfile', '-NoExit', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        if ($entry.Value -is [System.Management.Automation.SwitchParameter]) {
            if ($entry.Value.IsPresent) { $relaunch += "-$($entry.Key)" }
        } else {
            $relaunch += "-$($entry.Key)"
            $relaunch += "`"$($entry.Value)`""
        }
    }
    Write-Host "Droits administrateur requis : ouverture de l'invite UAC..." -ForegroundColor Yellow
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $relaunch
    exit
}

$transcriptPath = Join-Path $env:TEMP 'gs-rh-install-service.log'
try { Start-Transcript -Path $transcriptPath -Append | Out-Null } catch { }

# --------------------------------------------------------------------------
# Utilitaires
# --------------------------------------------------------------------------
function Fail([string]$message) {
    Write-Host ""
    Write-Host "ERREUR : $message" -ForegroundColor Red
    try { Stop-Transcript | Out-Null } catch { }
    exit 1
}

# Les exécutables natifs (java, nssm) écrivent aussi sur stderr : avec
# ErrorActionPreference=Stop, PowerShell 5.1 en ferait une erreur fatale.
function Run-Native {
    param([string]$FilePath, [string[]]$Arguments = @())
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $code = 0
    try {
        $output = & $FilePath @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    [pscustomobject]@{
        ExitCode = $code
        Output   = (($output | ForEach-Object { "$_" }) -join "`n").Trim()
    }
}

function Invoke-Nssm {
    param([string[]]$Arguments, [string]$Action)
    $result = Run-Native -FilePath $NssmExe -Arguments $Arguments
    if ($result.ExitCode -ne 0) {
        Fail "$Action a échoué (code $($result.ExitCode)).$([Environment]::NewLine)$($result.Output)"
    }
}

Write-Host "=== GS-RH : installation du service $ServiceName ===" -ForegroundColor Cyan

# --------------------------------------------------------------------------
# 1. NSSM
# --------------------------------------------------------------------------
if (-not $NssmExe) {
    $NssmExe = @('C:\apps\gs-rh\tools\nssm\nssm.exe', 'C:\nssm\nssm.exe') |
               Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $NssmExe -or -not (Test-Path $NssmExe)) {
    Fail "nssm.exe introuvable. Télécharger sur https://nssm.cc/download (win64) puis passer -NssmExe `"chemin\nssm.exe`""
}
Write-Host "NSSM       : $NssmExe"

# --------------------------------------------------------------------------
# 2. Java 21
# --------------------------------------------------------------------------
if (-not $JavaExe) {
    $cmd = Get-Command java -ErrorAction SilentlyContinue
    if ($cmd) {
        $JavaExe = $cmd.Source
    } else {
        $candidate = Get-ChildItem 'C:\Program Files\Eclipse Adoptium' -Directory -ErrorAction SilentlyContinue |
                     Where-Object { Test-Path (Join-Path $_.FullName 'bin\java.exe') } |
                     Sort-Object Name -Descending | Select-Object -First 1
        if ($candidate) { $JavaExe = Join-Path $candidate.FullName 'bin\java.exe' }
    }
}
if (-not $JavaExe -or -not (Test-Path $JavaExe)) {
    Fail "java.exe introuvable. Installer un JDK 21 ou passer -JavaExe `"chemin\bin\java.exe`""
}

$javaVersion = Run-Native -FilePath $JavaExe -Arguments @('-version')
$versionLine = ($javaVersion.Output -split "`n" | Select-Object -First 1)
Write-Host "Java       : $JavaExe"
Write-Host "Version    : $versionLine"

if ($versionLine -notmatch 'version\s+"?(\d+)') {
    Fail "Impossible de déterminer la version de Java : $versionLine"
}
$major = [int]$Matches[1]
if ($major -ne 21) {
    Write-Warning "Le projet est compilé pour Java 21 ; Java $major peut provoquer UnsupportedClassVersionError."
}

# --------------------------------------------------------------------------
# 3. Arborescence et fichiers
# --------------------------------------------------------------------------
$jarPath  = Join-Path $AppDir $JarName
$propPath = Join-Path $AppDir 'config\application-prod.properties'
$logDir   = Join-Path $AppDir 'logs'

if (-not (Test-Path $jarPath))  { Fail "jar introuvable : $jarPath (copier le jar renommé $JarName)" }
if (-not (Test-Path $propPath)) { Fail "configuration introuvable : $propPath" }

try {
    foreach ($dir in @($logDir, (Join-Path $AppDir 'uploads\images'))) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
} catch {
    Fail "Impossible de créer les répertoires : $($_.Exception.Message)"
}
Write-Host "Répertoire : $AppDir"

# --------------------------------------------------------------------------
# 4. Déclaration du service
# --------------------------------------------------------------------------
$appParameters = "-Xms256m -Xmx1024m -Dfile.encoding=UTF-8 -Duser.timezone=Africa/Kinshasa " +
                 "-jar `"$jarPath`" --spring.profiles.active=prod"

$existing = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if ($existing) {
    Write-Host "Service existant : mise à jour de la configuration..." -ForegroundColor Yellow
    Invoke-Nssm -Arguments @('stop', $ServiceName) -Action 'Arrêt du service'
    Start-Sleep -Seconds 3
    Invoke-Nssm -Arguments @('set', $ServiceName, 'Application', $JavaExe) -Action 'Mise à jour du chemin Java'
} else {
    Write-Host "Création du service $ServiceName ..." -ForegroundColor Yellow
    Invoke-Nssm -Arguments @('install', $ServiceName, $JavaExe) -Action 'Création du service'
}

Invoke-Nssm -Arguments @('set', $ServiceName, 'AppParameters', $appParameters)                          -Action 'Paramètres'
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppDirectory', $AppDir)                                  -Action 'Répertoire de travail'
Invoke-Nssm -Arguments @('set', $ServiceName, 'DisplayName', 'GS-RH - Backend Spring Boot')             -Action 'Nom affiché'
Invoke-Nssm -Arguments @('set', $ServiceName, 'Description', 'API RH de la DGRAD (Spring Boot, port 8083)') -Action 'Description'
Invoke-Nssm -Arguments @('set', $ServiceName, 'Start', 'SERVICE_AUTO_START')                            -Action 'Démarrage automatique'
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppStdout', (Join-Path $logDir 'stdout.log'))            -Action 'Sortie standard'
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppStderr', (Join-Path $logDir 'stderr.log'))            -Action 'Sortie erreur'
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppRotateFiles', '1')                                    -Action 'Rotation des logs'
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppRotateOnline', '1')                                   -Action 'Rotation à chaud'
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppRotateBytes', '10485760')                             -Action 'Taille de rotation'
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppExit', 'Default', 'Restart')                          -Action 'Redémarrage sur crash'
Invoke-Nssm -Arguments @('set', $ServiceName, 'AppRestartDelay', '5000')                                -Action 'Délai de redémarrage'

# --------------------------------------------------------------------------
# 5. Démarrage et vérification
# --------------------------------------------------------------------------
Write-Host "Démarrage du service..." -ForegroundColor Yellow
Invoke-Nssm -Arguments @('start', $ServiceName) -Action 'Démarrage'

$listening = $false
for ($i = 1; $i -le 60; $i++) {
    Start-Sleep -Seconds 2
    if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) {
        $listening = $true
        break
    }
    $state = (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue).Status
    if ($state -ne 'Running') { break }
}

$service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
Write-Host ""
if ($service.Status -eq 'Running' -and $listening) {
    Write-Host "SUCCES : service $ServiceName en cours d'exécution, port $Port en écoute." -ForegroundColor Green
} else {
    Write-Host "ECHEC : statut=$($service.Status), port en écoute=$listening" -ForegroundColor Red
    foreach ($log in @('stderr.log', 'stdout.log')) {
        $path = Join-Path $logDir $log
        if (Test-Path $path) {
            Write-Host "--- $log (30 dernières lignes) ---" -ForegroundColor Yellow
            Get-Content $path -Tail 30
        }
    }
    Fail "Le service n'a pas démarré : corriger la configuration puis relancer le script."
}

# --------------------------------------------------------------------------
# 6. Pare-feu (optionnel)
# --------------------------------------------------------------------------
if ($OpenFirewall) {
    $ruleName = "GS-RH Backend (TCP $Port)"
    if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP `
            -LocalPort $Port -Action Allow -Profile Domain,Private | Out-Null
        Write-Host "Règle pare-feu ajoutée : $ruleName" -ForegroundColor Yellow
    } else {
        Write-Host "Règle pare-feu déjà présente : $ruleName"
    }
} else {
    Write-Host "Pare-feu : non modifié." -ForegroundColor Gray
}

# --------------------------------------------------------------------------
# 7. Test HTTP (400/401 attendu : il n'y a pas d'Actuator dans ce projet)
# --------------------------------------------------------------------------
Write-Host ""
Write-Host "Test HTTP sur /api/auth/login..." -ForegroundColor Cyan
try {
    $response = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/api/auth/login" -Method POST `
        -ContentType 'application/json' -Body '{"email":"x","password":"y"}' `
        -UseBasicParsing -TimeoutSec 15
    Write-Host "Réponse HTTP : $([int]$response.StatusCode)" -ForegroundColor Yellow
} catch {
    if ($_.Exception.Response) {
        Write-Host "Réponse HTTP : $([int]$_.Exception.Response.StatusCode) (400/401 attendu)" -ForegroundColor Green
    } else {
        Write-Warning "Aucune réponse HTTP : vérifier logs\backend.log et la connexion SQL Server."
    }
}

Write-Host ""
Write-Host "Terminé." -ForegroundColor Green
Write-Host "  Statut  : nssm status $ServiceName"
Write-Host "  Logs    : $logDir\backend.log"
Write-Host "  Erreurs : $logDir\stderr.log"
try { Stop-Transcript | Out-Null } catch { }
