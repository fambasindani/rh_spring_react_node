# ============================================================================
#  GS-RH - construction du paquet d'installation a livrer sur le serveur
#
#  Usage (PowerShell, depuis n'importe quel dossier) :
#     .\deploy\windows\build-package.ps1
#     .\deploy\windows\build-package.ps1 -NoZip
#     .\deploy\windows\build-package.ps1 -SkipUploads
#     .\deploy\windows\build-package.ps1 -JarPath "C:\chemin\app.jar"
#
#  Produit :
#     dist\GS-RH-Backend\             dossier pret a copier sur le serveur
#     dist\GS-RH-Backend-<date>.zip   la meme chose, en une archive
# ============================================================================
[CmdletBinding()]
param(
    [string]$JarPath  = '',
    [string]$OutputDir = '',
    [switch]$SkipUploads,
    [switch]$NoZip
)

$ErrorActionPreference = 'Stop'

$packageDir = Join-Path $PSScriptRoot 'package'
$repoRoot   = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if (-not $OutputDir) { $OutputDir = Join-Path $repoRoot 'dist' }

function Fail([string]$message) {
    Write-Host ""
    Write-Host "ECHEC : $message" -ForegroundColor Red
    exit 1
}
function Step([string]$text) {
    Write-Host ("  " + $text.PadRight(48, '.') + " ") -NoNewline
}
function Ok([string]$detail = 'OK') { Write-Host $detail -ForegroundColor Green }
function Warn([string]$text)        { Write-Host $text -ForegroundColor Yellow }

Write-Host ""
Write-Host "=== GS-RH : construction du paquet d'installation ===" -ForegroundColor Cyan
Write-Host ""

# ---------------------------------------------------------------------------
# 1. Controles
# ---------------------------------------------------------------------------
$required = @('installer.ps1', 'uninstall.ps1', 'Installer-GS-RH.cmd', 'Desinstaller-GS-RH.cmd', 'LISEZ-MOI.txt',
              'config\application-prod.properties')
foreach ($name in $required) {
    if (-not (Test-Path (Join-Path $packageDir $name))) { Fail "fichier absent du paquet source : $name" }
}

$nssmSource = Join-Path $packageDir 'tools\nssm\nssm.exe'
if (-not (Test-Path $nssmSource)) {
    $nssmSource = 'C:\apps\gs-rh\tools\nssm\nssm.exe'
    if (-not (Test-Path $nssmSource)) {
        Fail "nssm.exe introuvable (deploy\windows\package\tools\nssm\nssm.exe)."
    }
    Warn "nssm.exe recupere depuis $nssmSource"
}

if (-not $JarPath) {
    $candidates = @(Get-ChildItem (Join-Path $repoRoot 'backend\target') -Filter '*.jar' -File -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending)
    if ($candidates.Count -eq 0) { Fail "aucun jar dans backend\target. Lancer d'abord : mvnw.cmd -DskipTests clean package" }
    $JarPath = $candidates[0].FullName
}
if (-not (Test-Path $JarPath)) { Fail "jar introuvable : $JarPath" }

# Un jar est une archive ZIP : signature PK, sinon le fichier est tronque
$stream = [System.IO.File]::OpenRead($JarPath)
$signature = New-Object byte[] 2
try { $stream.Read($signature, 0, 2) | Out-Null } finally { $stream.Close() }
if (-not ($signature[0] -eq 0x50 -and $signature[1] -eq 0x4B)) { Fail "$JarPath n'est pas une archive jar valide." }

# Verification syntaxique des scripts livres
$parseErrors = 0
foreach ($script in @('installer.ps1', 'uninstall.ps1')) {
    $path = Join-Path $packageDir $script
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors -and $errors.Count -gt 0) {
        Warn "$script : $($errors.Count) erreur(s) de syntaxe"
        $errors | ForEach-Object { Write-Host "    ligne $($_.Extent.StartLineNumber): $($_.Message)" -ForegroundColor Red }
        $parseErrors++
    }
}
if ($parseErrors -gt 0) { Fail "corriger les erreurs de syntaxe avant de construire le paquet." }
Ok "scripts valides"

# ---------------------------------------------------------------------------
# 2. Dossier de sortie
# ---------------------------------------------------------------------------
$staging = Join-Path $OutputDir 'GS-RH-Backend'
if (Test-Path $staging) {
    Step "Nettoyage de dist\GS-RH-Backend"
    Remove-Item $staging -Recurse -Force
    Ok
}
foreach ($dir in @($staging, (Join-Path $staging 'tools\nssm'), (Join-Path $staging 'uploads\images'))) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
}

# ---------------------------------------------------------------------------
# 3. Copie des fichiers
# ---------------------------------------------------------------------------
function Copy-Utf8Bom([string]$source, [string]$destination) {
    $text = [System.IO.File]::ReadAllText($source)
    $text = $text.TrimStart([char]0xFEFF)
    [System.IO.File]::WriteAllText($destination, $text, (New-Object System.Text.UTF8Encoding($true)))
}

Step "app.jar"
Copy-Item $JarPath (Join-Path $staging 'app.jar') -Force
Ok ("{0:N1} Mo" -f ((Get-Item (Join-Path $staging 'app.jar')).Length / 1MB))

Step "Scripts PowerShell (UTF-8 avec BOM)"
foreach ($script in @('installer.ps1', 'uninstall.ps1')) {
    Copy-Utf8Bom (Join-Path $packageDir $script) (Join-Path $staging $script)
}
Ok

Step "Lanceurs .cmd et mode d'emploi"
foreach ($file in @('Installer-GS-RH.cmd', 'Desinstaller-GS-RH.cmd')) {
    Copy-Item (Join-Path $packageDir $file) (Join-Path $staging $file) -Force
}
Copy-Utf8Bom (Join-Path $packageDir 'LISEZ-MOI.txt') (Join-Path $staging 'LISEZ-MOI.txt')
Ok

Step "config\application-prod.properties (a remplir)"
New-Item -ItemType Directory -Force -Path (Join-Path $staging 'config') | Out-Null
Copy-Item (Join-Path $packageDir 'config\application-prod.properties') `
          (Join-Path $staging 'config\application-prod.properties') -Force
Ok

Step "tools\nssm\nssm.exe"
Copy-Item $nssmSource (Join-Path $staging 'tools\nssm\nssm.exe') -Force
Ok ("{0:N0} Ko" -f ((Get-Item (Join-Path $staging 'tools\nssm\nssm.exe')).Length / 1KB))

if ($SkipUploads) {
    Remove-Item (Join-Path $staging 'uploads') -Recurse -Force
    Warn "Photos exclues (-SkipUploads)."
} else {
    $photoSource = Join-Path $repoRoot 'backend\uploads'
    if (Test-Path $photoSource) {
        $photos = @(Get-ChildItem $photoSource -File -Recurse -ErrorAction SilentlyContinue)
        Step "uploads ($($photos.Count) fichier(s))"
        Copy-Item (Join-Path $photoSource '*') (Join-Path $staging 'uploads') -Recurse -Force
        $copied = @(Get-ChildItem (Join-Path $staging 'uploads') -File -Recurse)
        Ok ("{0} fichier(s), {1:N1} Mo" -f $copied.Count, (($copied | Measure-Object Length -Sum).Sum / 1MB))
    } else {
        Remove-Item (Join-Path $staging 'uploads') -Recurse -Force
        Warn "Aucun dossier backend\uploads : paquet sans photos."
    }
}

# ---------------------------------------------------------------------------
# 4. Archive ZIP
# ---------------------------------------------------------------------------
$zipPath = ''
if (-not $NoZip) {
    $zipPath = Join-Path $OutputDir ("GS-RH-Backend-{0}.zip" -f (Get-Date -Format 'yyyyMMdd-HHmm'))
    if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
    Step "Archive ZIP"
    try {
        Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $zipPath -CompressionLevel Optimal
        Ok ("{0:N1} Mo" -f ((Get-Item $zipPath).Length / 1MB))
    } catch {
        $zipPath = ''
        Warn "ZIP impossible ($($_.Exception.Message)). Le dossier reste utilisable."
    }
}

# ---------------------------------------------------------------------------
# 5. Resume
# ---------------------------------------------------------------------------
$totalSize = (Get-ChildItem $staging -Recurse -File | Measure-Object Length -Sum).Sum
Write-Host ""
Write-Host "=== Paquet pret ===" -ForegroundColor Green
Write-Host ("  Dossier : {0}  ({1:N0} Mo)" -f $staging, ($totalSize / 1MB))
if ($zipPath) {
    Write-Host ("  Archive : {0}  ({1:N1} Mo)" -f $zipPath, ((Get-Item $zipPath).Length / 1MB))
}
Write-Host ""
Write-Host "  Contenu :" -ForegroundColor Cyan
Get-ChildItem $staging | Sort-Object PSIsContainer -Descending | ForEach-Object {
    if ($_.PSIsContainer) {
        $count = @(Get-ChildItem $_.FullName -Recurse -File).Count
        Write-Host ("    {0}\  ({1} fichier(s))" -f $_.Name, $count)
    } else {
        Write-Host ("    {0}  ({1:N0} Ko)" -f $_.Name, ($_.Length / 1KB))
    }
}
Write-Host ""
Write-Host "  A copier sur le serveur puis double-cliquer sur Installer-GS-RH.cmd" -ForegroundColor Yellow
Write-Host ""
