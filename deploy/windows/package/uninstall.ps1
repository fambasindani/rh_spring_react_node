# ============================================================================
#  GS-RH - Desinstallation du backend (service Windows / NSSM)
#
#  Mode interactif :  .\Desinstaller-GS-RH.cmd        (double-clic)
#  Mode silencieux :  .\uninstall.ps1 -Silent [-RemoveFiles]
#
#  Le script :
#    1. arrete le service
#    2. supprime le service Windows
#    3. propose (jamais d'office) la suppression du dossier d'installation
#
#  L'application est un service : la desinstaller n'est pas la meme chose que
#  supprimer ses fichiers. Les photos (uploads) et la configuration (qui
#  contient le mot de passe SQL) ne sont supprimees que sur demande explicite.
# ============================================================================
[CmdletBinding()]
param(
    [string]$InstallPath = 'C:\apps\gs-rh\backend',
    [string]$ServiceName = 'GS-RH-Backend',
    [switch]$RemoveFiles,
    [switch]$Silent
)

$ErrorActionPreference = 'Stop'
$ScriptVersion = '1.0'

# ---------------------------------------------------------------------------
# 0. Elevation (UAC)
# ---------------------------------------------------------------------------
$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $relaunch = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        if ($entry.Value -is [System.Management.Automation.SwitchParameter]) {
            if ($entry.Value.IsPresent) { $relaunch += "-$($entry.Key)" }
        } else {
            $relaunch += "-$($entry.Key)"
            $relaunch += "`"$($entry.Value)`""
        }
    }
    Write-Host "Droits administrateur requis : acceptez l'invite UAC..." -ForegroundColor Yellow
    if (-not $Silent) {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $relaunch | Out-Null
        exit 0
    }
    $proc = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $relaunch -Wait -PassThru
    exit $proc.ExitCode
}

$transcript = Join-Path $env:TEMP 'GS-RH-uninstall.log'
try { Start-Transcript -Path $transcript -Append | Out-Null } catch { }

# ---------------------------------------------------------------------------
# Utilitaires
# ---------------------------------------------------------------------------
function Fail([string]$message) {
    Write-Host ""
    Write-Host "ECHEC : $message" -ForegroundColor Red
    try { Stop-Transcript | Out-Null } catch { }
    exit 1
}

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

function Write-Warn([string]$text) {
    Write-Host $text -ForegroundColor Yellow
}

function Ask-YesNo([string]$label, [bool]$default = $false) {
    $hint = if ($default) { 'O/n' } else { 'o/N' }
    while ($true) {
        $answer = Read-Host "$label ($hint)"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
        if ($answer -match '^(o|oui|y|yes)$') { return $true }
        if ($answer -match '^(n|non|no)$')  { return $false }
    }
}

# ---------------------------------------------------------------------------
# 1. Banniere et etat des lieux
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "==============================================================" -ForegroundColor Cyan
Write-Host "   GS-RH - Desinstallation du backend" -ForegroundColor Cyan
Write-Host "   DGRAD / DANTIC - desinstallateur v$ScriptVersion" -ForegroundColor Cyan
Write-Host "==============================================================" -ForegroundColor Cyan
Write-Host ""

$service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if (-not $service) {
    Write-Host "Le service $ServiceName n'est pas installe sur cette machine." -ForegroundColor Yellow
} else {
    Write-Host "Service    : $ServiceName (statut actuel : $($service.Status))"
}
Write-Host "Dossier    : $InstallPath"

$folderExists = Test-Path $InstallPath
if ($folderExists) {
    $fileCount = @(Get-ChildItem $InstallPath -Recurse -File -ErrorAction SilentlyContinue).Count
    Write-Host "Contenu    : $fileCount fichier(s)"
}
Write-Host ""

if (-not $service -and -not $folderExists) {
    Write-Host "Rien a desinstaller." -ForegroundColor Green
    try { Stop-Transcript | Out-Null } catch { }
    exit 0
}

if (-not $Silent) {
    if (-not (Ask-YesNo "Confirmer la desinstallation du service $ServiceName ?" $true)) {
        Write-Host "Operation annulee." -ForegroundColor Yellow
        try { Stop-Transcript | Out-Null } catch { }
        exit 0
    }
}

# ---------------------------------------------------------------------------
# 2. NSSM
# ---------------------------------------------------------------------------
$packageDir  = $PSScriptRoot
# NSSM est copie par l'installateur dans un dossier stable, a cote du dossier
# d'installation : c'est cette copie qui heberge le service Windows.
$stableNssm  = Join-Path (Split-Path $InstallPath -Parent) 'tools\nssm\nssm.exe'
$NssmExe = @(
    $stableNssm,
    (Join-Path $packageDir 'tools\nssm\nssm.exe'),
    'C:\nssm\nssm.exe'
) | Where-Object { Test-Path $_ } | Select-Object -First 1

# ---------------------------------------------------------------------------
# 3. Arret et suppression du service
# ---------------------------------------------------------------------------
if ($service) {
    if ($NssmExe) {
        $null = Run-Native -FilePath $NssmExe -Arguments @('stop', $ServiceName)
    }
    if (-not $Silent) { Write-Host "Arret du service..." -NoNewline }

    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Seconds 1
        $state = (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue).Status
        if (-not $state -or $state -eq 'Stopped') { break }
    }
    if (-not $Silent) { Write-Host " OK" -ForegroundColor Green }

    if ($NssmExe) {
        $result = Run-Native -FilePath $NssmExe -Arguments @('remove', $ServiceName, 'confirm')
        if ($result.ExitCode -ne 0) {
            # NSSM peut echouer sur un service bloque : on retombe sur sc.exe
            $sc = Run-Native -FilePath 'sc.exe' -Arguments @('delete', $ServiceName)
            if ($sc.ExitCode -ne 0) {
                Fail "Suppression du service impossible.`n$($result.Output)`n$($sc.Output)"
            }
        }
    } else {
        $sc = Run-Native -FilePath 'sc.exe' -Arguments @('delete', $ServiceName)
        if ($sc.ExitCode -ne 0) { Fail "Suppression du service impossible.`n$($sc.Output)" }
    }

    Start-Sleep -Seconds 2
    $stillThere = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($stillThere) {
        Fail "Le service $ServiceName existe encore. Redemarrer la machine puis relancer ce script."
    }

    # Le processus nssm qui hebergeait le service peut survivre quelques
    # secondes : il garde nssm.exe verrouille et empeche la suppression.
    for ($i = 0; $i -lt 10; $i++) {
        $stray = @(Get-Process nssm -ErrorAction SilentlyContinue | Where-Object {
            $p = $null; try { $p = $_.Path } catch { }
            $p -and ($p -eq $stableNssm -or $p -like '*\GS-RH-Backend\tools\nssm\nssm.exe')
        })
        if ($stray.Count -eq 0) { break }
        $stray | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 1
    }
    Write-Host "Service supprime : $ServiceName" -ForegroundColor Green
}

# ---------------------------------------------------------------------------
# 4. Suppression des fichiers (sur demande uniquement)
# ---------------------------------------------------------------------------
if ($folderExists) {
    if (-not $RemoveFiles -and -not $Silent) {
        Write-Host ""
        Write-Host "ATTENTION : le dossier contient l'application, la configuration (mot de passe SQL)" -ForegroundColor Yellow
        Write-Host "            et les photos uploadees. Ces fichiers ne sont pas dans la base de donnees." -ForegroundColor Yellow
        Write-Host "            Supprimez-les seulement si vous avez une sauvegarde." -ForegroundColor Yellow
        $RemoveFiles = Ask-YesNo "Supprimer definitivement $InstallPath ?" $false
    }

    if ($RemoveFiles) {
        $uploads = Join-Path $InstallPath 'uploads'
        $photoCount = @(Get-ChildItem $uploads -Recurse -File -ErrorAction SilentlyContinue).Count
        $deleted = $false
        for ($attempt = 1; $attempt -le 6; $attempt++) {
            try {
                Remove-Item $InstallPath -Recurse -Force -ErrorAction Stop
                $deleted = $true
                break
            } catch {
                # Un java ou un nssm residuel garde des fichiers ouverts
                Get-Process java, nssm -ErrorAction SilentlyContinue | ForEach-Object {
                    $p = $null; try { $p = $_.Path } catch { }
                    if ($p -and $p.StartsWith((Split-Path $InstallPath -Parent), 'OrdinalIgnoreCase')) {
                        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
                    }
                }
                Start-Sleep -Seconds 3
            }
        }
        if ($deleted) {
            Write-Host "Dossier supprime ($photoCount fichier(s) dans uploads)." -ForegroundColor Green
        } else {
            # Dernier recours : une ACL heritee d'une ancienne installation peut
            # bloquer la suppression. /reset restaure les droits herites.
            Write-Host "  ACL restrictive detectee, restauration des droits herites..." -ForegroundColor Yellow
            $null = Run-Native -FilePath 'icacls.exe' -Arguments @($InstallPath, '/reset', '/T', '/C')
            try {
                Remove-Item $InstallPath -Recurse -Force -ErrorAction Stop
                $deleted = $true
                Write-Host "Dossier supprime ($photoCount fichier(s) dans uploads)." -ForegroundColor Green
            } catch {
                Write-Warn "Suppression incomplete : $($_.Exception.Message)"
                Write-Host "  Arreter les processus java/nssm residuels puis supprimer manuellement :" -ForegroundColor Yellow
                Write-Host "  Remove-Item '$InstallPath' -Recurse -Force" -ForegroundColor Gray
            }
        }
    } else {
        Write-Host ""
        Write-Host "Fichiers conserves : $InstallPath" -ForegroundColor Green
        Write-Host "  - app.jar et config\ restent en place (reinstall possible sans copie)." -ForegroundColor Gray
        Write-Host "  - Pour les supprimer plus tard : Remove-Item '$InstallPath' -Recurse -Force" -ForegroundColor Gray
    }
}

# ---------------------------------------------------------------------------
# 5. Resume
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "==============================================================" -ForegroundColor Green
Write-Host "   Desinstallation terminee" -ForegroundColor Green
Write-Host "==============================================================" -ForegroundColor Green
$fwRules = @(Get-NetFirewallRule -DisplayName 'GS-RH Backend*' -ErrorAction SilentlyContinue)
if ($fwRules.Count -gt 0) {
    Write-Host "  Remarque : $($fwRules.Count) regle(s) de pare-feu 'GS-RH Backend' encore presente(s)." -ForegroundColor Yellow
    Write-Host "             Suppression : Remove-NetFirewallRule -DisplayName 'GS-RH Backend*'" -ForegroundColor Gray
}
Write-Host "  La base de donnees SQL Server n'a pas ete modifiee." -ForegroundColor Gray
Write-Host ""
try { Stop-Transcript | Out-Null } catch { }
exit 0
