#Requires -Version 5.1
<#
.SYNOPSIS
    Build-Exe.ps1 — Compilador de Win10UP2Win11advisor.exe
.DESCRIPTION
    Genera el ejecutable Win10UP2Win11advisor.exe a partir del script principal
    Win10UP2Win11advisor.ps1 usando ps2exe (se instala automáticamente si no está presente).
    
    Uso:
        .\Build-Exe.ps1
        .\Build-Exe.ps1 -ForzarReinstalarPs2exe
.NOTES
    Requiere conexión a Internet la primera vez (para instalar ps2exe desde PSGallery).
    Ejecutar como Administrador para garantizar permisos de escritura en el repositorio.
#>

param(
    [switch]$ForzarReinstalarPs2exe
)

$ErrorActionPreference = 'Stop'
$VerbosePreference     = 'Continue'

# ── Rutas ──────────────────────────────────────────────────────────────────────
$dirRepo    = $PSScriptRoot
$scriptPS1  = Join-Path $dirRepo 'Win10UP2Win11advisor.ps1'
$exeSalida  = Join-Path $dirRepo 'Win10UP2Win11advisor.exe'
$iconoPath  = Join-Path $dirRepo 'assets\icon.ico'   # opcional; se omite si no existe

Write-Host ""
Write-Host "══════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host "  Win10UP2Win11advisor — Compilador de ejecutable .exe" -ForegroundColor Cyan
Write-Host "══════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

# ── Verificar que existe el .ps1 fuente ───────────────────────────────────────
if (-not (Test-Path $scriptPS1)) {
    Write-Error "No se encontró el script fuente: $scriptPS1"
    exit 1
}
Write-Host "  [+] Script fuente encontrado: $scriptPS1" -ForegroundColor Green

# ── Instalar/verificar ps2exe ─────────────────────────────────────────────────
Write-Host "  [*] Verificando módulo ps2exe..." -ForegroundColor Cyan

$ps2exeDisponible = Get-Module -ListAvailable -Name ps2exe -ErrorAction SilentlyContinue
if (-not $ps2exeDisponible -or $ForzarReinstalarPs2exe) {
    Write-Host "  [*] Instalando ps2exe desde PSGallery..." -ForegroundColor Yellow
    try {
        Install-Module -Name ps2exe -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
        Write-Host "  [+] ps2exe instalado correctamente." -ForegroundColor Green
    } catch {
        Write-Error "No se pudo instalar ps2exe: $($_.Exception.Message)"
        Write-Host ""
        Write-Host "  Instálelo manualmente con:" -ForegroundColor Yellow
        Write-Host "    Install-Module -Name ps2exe -Scope CurrentUser -Force" -ForegroundColor White
        exit 1
    }
} else {
    Write-Host "  [+] ps2exe ya está instalado (versión: $($ps2exeDisponible[0].Version))." -ForegroundColor Green
}

Import-Module ps2exe -ErrorAction Stop

# ── Parámetros de compilación ─────────────────────────────────────────────────
$paramPs2exe = @{
    InputFile       = $scriptPS1
    OutputFile      = $exeSalida
    Title           = 'Win10UP2Win11advisor'
    Description     = 'Asistente de Diagnóstico de Actualización Windows 10 → Windows 11'
    Company         = ''
    Product         = 'Win10UP2Win11advisor'
    Copyright       = ''
    Version         = '1.0.1.0'
    RequireAdmin    = $true      # Solicitar UAC automáticamente al lanzar el .exe
    NoConsole       = $false     # Mantener consola disponible (necesaria para modo CLI)
    Sta             = $true      # Single Thread Apartment (requerido para WPF)
    Verbose         = $false
}

# Agregar icono si existe
if (Test-Path $iconoPath) {
    $paramPs2exe['IconFile'] = $iconoPath
    Write-Host "  [+] Usando icono: $iconoPath" -ForegroundColor Green
} else {
    Write-Host "  [!] Icono no encontrado ($iconoPath) — se usará icono por defecto." -ForegroundColor DarkYellow
}

# ── Compilar ──────────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "  [*] Compilando $exeSalida ..." -ForegroundColor Cyan

try {
    Invoke-ps2exe @paramPs2exe
    Write-Host ""
    Write-Host "  [+] Compilación exitosa:" -ForegroundColor Green
    Write-Host "      $exeSalida" -ForegroundColor Green

    $info = Get-Item $exeSalida
    Write-Host "      Tamaño: $([Math]::Round($info.Length / 1KB, 1)) KB" -ForegroundColor DarkGreen
} catch {
    Write-Error "Error durante la compilación: $($_.Exception.Message)"
    exit 1
}

Write-Host ""
Write-Host "══════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host "  Listo. Puede distribuir Win10UP2Win11advisor.exe directamente." -ForegroundColor Cyan
Write-Host "  Para recompilar tras cambios en el .ps1, vuelva a ejecutar:" -ForegroundColor DarkCyan
Write-Host "    .\Build-Exe.ps1" -ForegroundColor White
Write-Host "══════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""
