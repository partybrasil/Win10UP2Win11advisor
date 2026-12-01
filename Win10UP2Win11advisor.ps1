#Requires -Version 5.1
<#
.SYNOPSIS
    Win10UP2Win11advisor - Asistente de Diagnóstico de Actualización Windows 10 → Windows 11
.DESCRIPTION
    Herramienta de inspección, filtrado, correlación y diagnóstico de fallos de actualización
    y reversión automática (rollback) de Windows 10 (Pro/Home) a Windows 11 (Pro/Home).
    Solo lectura — no modifica ni elimina archivos del sistema.
.PARAMETER ModoUI
    Modo de ejecución: 'GUI', 'CLI' o 'Diagnostico'.
    Si se omite, se muestra el popup de selección al arrancar.
.PARAMETER CarpetaLogs
    Carpeta de logs copiados para analizar en modo Diagnostico.
.PARAMETER Medio
    Unidad o carpeta del medio de instalación para comparar con el sistema activo.
.PARAMETER InformeAnterior
    Archivo Evidencia_Actualizacion.json para comparar dos intentos.
.PARAMETER Destino
    Carpeta de salida del modo Diagnostico.
.PARAMETER Anonimizar
    Oculta nombres del equipo local y componentes de rutas de perfil reconocidos.
.NOTES
    Versión     : 1.0.1
    Fecha       : 2026-11-30
    Motor       : PowerShell 7 (pwsh.exe) con fallback automático a Windows PowerShell 5.1
    Uso remoto  : irm "https://raw.githubusercontent.com/.../Win10UP2Win11advisor.ps1" | iex
#>

# FIX 1: param() al inicio del script para permitir paso de parámetros en irm | iex y -File
param(
    [ValidateSet('GUI','CLI','Diagnostico','')]
    [string]$ModoUI = '',
    [string]$CarpetaLogs,
    [string]$Medio,
    [string]$InformeAnterior,
    [string]$Destino,
    [switch]$Anonimizar
)

# ============================================================
# REGIÓN: CONSTANTES Y CONFIGURACIÓN GLOBAL
# ============================================================
Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

$script:NOMBRE_APP    = 'Win10UP2Win11advisor'
$script:VERSION_APP   = '1.0.1'
$script:TITULO_APP    = 'Win10UP2Win11advisor - Asistente de Diagnóstico de Actualización'

# Rutas de logs de actualización (primarias y fallback)
$script:RUTAS_PANTHER = @(
    'C:\$Windows.~BT\Sources\Panther',
    'C:\Windows\Panther'
)
$script:RUTAS_ROLLBACK = @(
    'C:\$Windows.~BT\Sources\Rollback',
    'C:\Windows\Panther\Rollback'
)

# Patrones de diagnóstico de rollback
$script:PATRONES_ROLLBACK = @{
    'Driver/Controlador'      = @('0xC1900101', 'driver', 'DRIVER_', 'dxgkrnl', 'nvlddmkm', 'igdkmd', 'atikmpag', 'iusb3hub')
    'TPM/SecureBoot'          = @('TPM', 'SecureBoot', 'Secure Boot', 'tpm.sys')
    'Espacio en disco'        = @('0x80070070', '0xC190020E', 'disk space', 'espacio insuficiente', 'DiskSpaceError')
    'Compatibilidad hardware' = @('0xC1900200', 'MOSETUP_E_COMPAT_SYSREQ_BLOCK')
    'Compatibilidad de apps'  = @('0xC1900208', 'MOSETUP_E_COMPAT_INSTALLREQ_BLOCK')
    'Error OOBE/FirstBoot'    = @('OOBE_BOOT', 'FIRST_BOOT', 'oobeSystem', 'FirstBoot')
    'Error MoSetup'           = @('MoSetup', 'mosetup', 'MOSETUP_', 'CSetupManager')
    'Reversión general'       = @('Rollback', 'rollback', 'ROLLBACK_', 'RollbackComplete', 'RevertPending')
}

# Variables de estado globales
$script:DatosEventos      = [System.Collections.Generic.List[PSObject]]::new()
$script:DatosLineasLog    = [System.Collections.Generic.List[PSObject]]::new()
$script:DiagnosticoActual = $null
$script:RutaReporteActual = $null
$script:MotorPS           = $null
$script:EsFallback51      = $false

# ============================================================
# REGIÓN: DETECCIÓN DEL MOTOR DE POWERSHELL
# ============================================================
function Get-MotorPowerShell {
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        $script:MotorPS    = 'pwsh.exe'
        $script:EsFallback51 = $false
    } else {
        $script:MotorPS    = 'powershell.exe'
        $script:EsFallback51 = $true
    }
    return $script:MotorPS
}

# ============================================================
# REGIÓN: AUTO-ELEVACIÓN A ADMINISTRADOR
# ============================================================
function Test-EsAdministrador {
    $identidad  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal  = [Security.Principal.WindowsPrincipal]$identidad
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-AutoElevacion {
    param([string]$ModoUI = '', [System.Collections.IDictionary]$Opciones)

    if (Test-EsAdministrador) { return $true }

    # Construir el comando de re-lanzamiento
    $scriptPath = $MyInvocation.ScriptName
    if ([string]::IsNullOrEmpty($scriptPath)) {
        # Ejecución en memoria (irm | iex) — guardar temporalmente
        $scriptPath = Join-Path $env:TEMP 'Win10UP2Win11advisor_tmp.ps1'
        $scriptContent = $MyInvocation.MyCommand.ScriptBlock.ToString()
        Set-Content -Path $scriptPath -Value $scriptContent -Encoding UTF8
    }

    $argumento = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`""
    if ($ModoUI) { $argumento += " -ModoUI $ModoUI" }
    foreach ($clave in $Opciones.Keys) {
        $valor = $Opciones[$clave]
        if ($valor -is [switch]) {
            if ($valor) { $argumento += " -$clave" }
        } elseif ($valor) {
            # Las rutas de Windows no contienen comillas. Duplicar las barras al final antes del cierre.
            if ($valor.Contains('"')) { throw 'La ruta contiene comillas.' }
            $argumento += " -$clave `"$(($valor -replace '(\\+)$', '$1$1'))`""
        }
    }

    # Intentar con pwsh.exe primero — FIX 2: sin operador ?. (PS 5.1 compatible)
    $pwshCmd  = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
    $pwshPath = if ($pwshCmd) { $pwshCmd.Source } else { $null }
    if (-not $pwshPath) {
        $pwshPath = "${env:ProgramFiles}\PowerShell\7\pwsh.exe"
    }

    $lanzado = $false
    if (Test-Path $pwshPath) {
        try {
            Start-Process -FilePath $pwshPath -ArgumentList $argumento -Verb RunAs -ErrorAction Stop
            $lanzado = $true
        } catch {}
    }

    if (-not $lanzado) {
        # Fallback a powershell.exe 5.1
        try {
            Start-Process -FilePath 'powershell.exe' -ArgumentList $argumento -Verb RunAs -ErrorAction Stop
            $lanzado = $true
        } catch {
            [System.Windows.Forms.MessageBox]::Show(
                "No se pudo elevar privilegios de Administrador. Ejecute el script manualmente como Administrador.",
                "Error de elevación — $script:NOMBRE_APP",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            ) | Out-Null
        }
    }

    return $false  # La instancia actual debe cerrarse
}

# ============================================================
# REGIÓN: GENERACIÓN DE RUTA DE REPORTE
# ============================================================
function New-RutaReporte {
    $escritorio = [Environment]::GetFolderPath('Desktop')
    $ahora      = Get-Date
    $carpetaNombre = '{0}-{1}-{2}-Scan-{3}-{4}-{5}' -f (
        $ahora.ToString('dd'),
        $ahora.ToString('MM'),
        $ahora.ToString('yyyy'),
        $ahora.ToString('HH'),
        $ahora.ToString('mm'),
        $ahora.ToString('ss')
    )
    $rutaBase  = Join-Path $escritorio 'Win10UP2Win11advisor_Reports'
    $rutaFinal = Join-Path $rutaBase $carpetaNombre
    New-Item -ItemType Directory -Path $rutaFinal -Force | Out-Null
    $script:RutaReporteActual = $rutaFinal
    return $rutaFinal
}

function Get-RutaReporteRelativa {
    if ($script:RutaReporteActual) {
        $escritorio = [Environment]::GetFolderPath('Desktop')
        return 'Desktop\' + $script:RutaReporteActual.Replace($escritorio + '\', '')
    }
    $ahora = Get-Date
    return "Desktop\Win10UP2Win11advisor_Reports\{0}-{1}-{2}-Scan-{3}-{4}-{5}" -f (
        $ahora.ToString('dd'), $ahora.ToString('MM'), $ahora.ToString('yyyy'),
        $ahora.ToString('HH'), $ahora.ToString('mm'), $ahora.ToString('ss')
    )
}

# ============================================================
# REGIÓN: ESCANEO DE EVENTOS WindowsUpdateClient/Operational
# ============================================================
function Invoke-EscaneoEventos {
    param([int]$MaxEventos = 500)

    $script:DatosEventos.Clear()
    $resultados = [System.Collections.Generic.List[PSObject]]::new()

    try {
        $filtro = @{
            LogName      = 'Microsoft-Windows-WindowsUpdateClient/Operational'
            StartTime    = (Get-Date).AddDays(-90)
        }
        $eventos = Get-WinEvent -FilterHashtable $filtro -MaxEvents $MaxEventos -ErrorAction Stop

        foreach ($ev in $eventos) {
            $nivel = switch ($ev.Level) {
                1 { 'Crítico'      }
                2 { 'Error'        }
                3 { 'Advertencia'  }
                4 { 'Información'  }
                5 { 'Detallado'    }
                default { 'Desconocido' }
            }

            # Extraer código de error del mensaje si existe
            $codigoError = ''
            if ($ev.Message -match '\b(0x[0-9A-Fa-f]{4,8})\b') {
                $codigoError = $matches[1]
            }

            $obj = [PSCustomObject]@{
                Hora         = $ev.TimeCreated
                HoraStr      = $ev.TimeCreated.ToString('dd/MM/yyyy HH:mm:ss')
                IDEvento     = $ev.Id
                Nivel        = $nivel
                Proveedor    = $ev.ProviderName
                CodigoError  = $codigoError
                Mensaje      = $ev.Message -replace '\r?\n', ' '
                MensajeCompleto = $ev.Message
            }
            $resultados.Add($obj)
            $script:DatosEventos.Add($obj)
        }
    } catch [System.Exception] {
        if ($_.Exception.Message -notmatch 'No events were found') {
            $obj = [PSCustomObject]@{
                Hora         = Get-Date
                HoraStr      = (Get-Date).ToString('dd/MM/yyyy HH:mm:ss')
                IDEvento     = 0
                Nivel        = 'Advertencia'
                Proveedor    = 'Win10UP2Win11advisor'
                CodigoError  = ''
                Mensaje      = "No se pudieron leer eventos: $($_.Exception.Message)"
                MensajeCompleto = "No se pudieron leer eventos del canal WindowsUpdateClient/Operational: $($_.Exception.Message)"
            }
            $resultados.Add($obj)
            $script:DatosEventos.Add($obj)
        }
    }

    return $resultados
}

# ============================================================
# REGIÓN: LECTURA DE LOGS PANTHER Y ROLLBACK
# ============================================================
function Get-RutaLogActiva {
    param([string]$TipoRuta = 'Panther')

    $rutas = if ($TipoRuta -eq 'Panther') { $script:RUTAS_PANTHER } else { $script:RUTAS_ROLLBACK }

    foreach ($ruta in $rutas) {
        if (Test-Path $ruta) {
            $archivos = Get-ChildItem -Path $ruta -Filter '*.log' -ErrorAction SilentlyContinue
            if ($archivos) {
                return @{
                    Ruta     = $ruta
                    Fallback = ($ruta -notmatch '\$Windows\.~BT')
                }
            }
        }
    }
    return $null
}

function Read-LogPantherStreaming {
    param(
        [string]$RutaArchivo,
        [ValidateRange(1,100000)][int]$MaxLineas = 10000,
        [ValidateRange(0,100000)][int]$Ultimas = 0,
        [ValidateRange(0,100000)][int]$EvidenciaIntermedia = 0
    )

    $lineas = [System.Collections.Generic.List[PSObject]]::new()
    $lector = $null
    $flujo = $null

    try {
        $compartir = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $flujo = [IO.FileStream]::new($RutaArchivo, [IO.FileMode]::Open, [IO.FileAccess]::Read, $compartir, 65536, [IO.FileOptions]::SequentialScan)
        $lector = [IO.StreamReader]::new($flujo, [Text.Encoding]::UTF8, $true, 65536)
        $inicio = [Collections.Generic.List[object]]::new()
        $final = [Collections.Generic.Queue[object]]::new()
        $relevantes = [Collections.Generic.Queue[object]]::new()
        $numLinea = 0
        while (-not $lector.EndOfStream -and ($numLinea -lt $MaxLineas -or $Ultimas)) {
            $linea = $lector.ReadLine()
            $numLinea++
            if ($numLinea -le $MaxLineas) {
                $inicio.Add(@($numLinea, $linea))
            } else {
                if ($final.Count -eq $Ultimas) {
                    $intermedia = $final.Dequeue()
                    if ($EvidenciaIntermedia -and $intermedia[1] -match '(?i)\berror\b|\bfatal\b|0x[8c][0-9a-f]{7}\b|SetupHost::Initialize|SetupHost.*Command Line|SetupManager::Execute|(?:initiating|starting|entering).{0,30}rollback|ScanOnly|^\s*(?:!!!|>>>)') {
                        if ($relevantes.Count -eq $EvidenciaIntermedia) { [void]$relevantes.Dequeue() }
                        $relevantes.Enqueue($intermedia)
                    }
                }
                $final.Enqueue(@($numLinea, $linea))
            }
        }
        foreach ($fila in ($inicio.ToArray() + $relevantes.ToArray() + $final.ToArray())) {
            $numLinea = $fila[0]
            $linea = $fila[1]

            # Determinar severidad de la línea
            $severidad = 'Información'
            if ($linea -match '\[ERROR\]|\berror\b|Error:|SYSPRP.*fail|RollbackFailure|Fatal' -or
                $linea -match '\b0x(?:C[0-9A-Fa-f]{7}|80[0-9A-Fa-f]{6})\b') {
                $severidad = 'Error'
            } elseif ($linea -match '\[WARNING\]|\[WARN\]|warning|Warning:|Advertencia') {
                $severidad = 'Advertencia'
            } elseif ($linea -match 'Rollback|ROLLBACK|rollback') {
                $severidad = 'Crítico'
            }

            # Extraer código de error
            $codigoError = ''
            if ($linea -match '\b(0x[0-9A-Fa-f]{4,8})\b') {
                $codigoError = $matches[1]
            }

            $lineas.Add([PSCustomObject]@{
                Archivo     = [IO.Path]::GetFileName($RutaArchivo)
                NumLinea    = $numLinea
                Texto       = $linea
                Severidad   = $severidad
                CodigoError = $codigoError
            })
        }
    } catch {
        $lineas.Add([PSCustomObject]@{
            Archivo     = [IO.Path]::GetFileName($RutaArchivo)
            NumLinea    = 0
            Texto       = "ERROR al leer archivo: $($_.Exception.Message)"
            Severidad   = 'Error'
            CodigoError = ''
        })
    } finally {
        if ($lector) { $lector.Dispose() }
        elseif ($flujo) { $flujo.Dispose() }
    }

    return $lineas
}

function Invoke-AnalisisPantherRollback {
    $script:DatosLineasLog.Clear()
    $resultado = @{
        RutaPanther     = $null
        RutaRollback    = $null
        EsFallback      = $false
        LineasSetupErr  = [System.Collections.Generic.List[PSObject]]::new()
        LineasSetupAct  = [System.Collections.Generic.List[PSObject]]::new()
        LineasRollback  = [System.Collections.Generic.List[PSObject]]::new()
    }

    # Buscar Panther
    $infoPanther = Get-RutaLogActiva -TipoRuta 'Panther'
    if ($infoPanther) {
        $resultado.RutaPanther = $infoPanther.Ruta
        $resultado.EsFallback  = $infoPanther.Fallback

        $rutaSetupErr = Join-Path $infoPanther.Ruta 'setuperr.log'
        $rutaSetupAct = Join-Path $infoPanther.Ruta 'setupact.log'

        if (Test-Path $rutaSetupErr) {
            $lineas = Read-LogPantherStreaming -RutaArchivo $rutaSetupErr -MaxLineas 5000
            foreach ($l in $lineas) { $resultado.LineasSetupErr.Add($l) }
        }
        if (Test-Path $rutaSetupAct) {
            $lineas = Read-LogPantherStreaming -RutaArchivo $rutaSetupAct -MaxLineas 10000
            foreach ($l in $lineas) { $resultado.LineasSetupAct.Add($l) }
        }
    }

    # Buscar Rollback
    $infoRollback = Get-RutaLogActiva -TipoRuta 'Rollback'
    if ($infoRollback) {
        $resultado.RutaRollback = $infoRollback.Ruta
        $archivosRollback = Get-ChildItem -Path $infoRollback.Ruta -Filter '*.log' -ErrorAction SilentlyContinue
        foreach ($arch in $archivosRollback) {
            $lineas = Read-LogPantherStreaming -RutaArchivo $arch.FullName -MaxLineas 3000
            foreach ($l in $lineas) { $resultado.LineasRollback.Add($l) }
        }
    }

    return $resultado
}

# ============================================================
# REGIÓN: BIBLIOTECA DE CONTEXTO DE CÓDIGOS DE ERROR
# ============================================================
$script:CATALOGO_CODIGOS = @{
    '0xC1900101' = @('Reversión genérica durante la actualización', 'La incompatibilidad de un controlador es frecuente. Consulte el código extendido y los logs de Setup para identificar la fase y el componente implicado.')
    '0xC190010B' = @('Imagen de instalación no encontrada', 'Windows Setup no localizó la imagen de instalación. Compruebe el medio y la ruta de la imagen.')
    '0xC190011F' = @('El proceso de instalación se bloqueó', 'Windows Setup terminó por un fallo del proceso. Revise las últimas entradas de setupact.log y setuperr.log para localizar el componente implicado.')
    '0xC190020B' = @('Cancelación por requisitos de recuperación', 'Se canceló la actualización tras comprobar que el equipo no cumple los requisitos de recuperación. Revise el resultado de compatibilidad en los logs de Setup.')
    '0xC190020F' = @('Cancelación por falta de espacio', 'Se canceló la instalación porque el equipo no tiene suficiente espacio libre. Compruebe el espacio disponible en la unidad del sistema.')
    '0xC1900200' = @('Equipo no cumple requisitos mínimos', 'El hardware no cumple los requisitos de Windows 11 (RAM, TPM, Secure Boot, CPU). Revise con PC Health Check.')
    '0xC1900208' = @('Aplicación incompatible', 'Una aplicación instalada bloquea la actualización. Desinstale el software señalado en el informe de compatibilidad.')
    '0xC1900204' = @('Fallo de migración', 'El método de migración no es válido. Use el asistente de instalación o un ISO oficial.')
    '0xC1900209' = @('Software incompatible bloquea la actualización', 'Antivirus o utilidades antiguas impiden continuar. Desinstálelas temporalmente y reintente.')
    '0xC190010E' = @('Se requiere aceptar los términos de licencia (EULA)', 'La instalación necesita que se acepten los términos de licencia. En instalaciones automatizadas use la opción /EULA accept.')
    '0xC1900107' = @('Limpieza de instalación anterior pendiente', 'Quedó una operación pendiente. Reinicie y ejecute la limpieza de disco (archivos de instalación previos).')
    '0xC1900130' = @('Fallo de conexión con el servicio de actualización', 'Problema de red o de acceso a la carpeta de instalación. Reintente con conexión estable.')
    '0xC1900223' = @('No se pudo descargar el contenido', 'Problema de red, DNS o proxy que impide llegar a los servidores de Windows Update.')
    '0xC1900400' = @('No se pudo acceder al medio o archivos de instalación', 'Archivos de instalación corruptos o inaccesibles. Vuelva a descargar el ISO o el asistente.')
    '0x800F0922' = @('Fallo de la actualización (espacio o red)', 'Partición reservada del sistema llena o fallo de VPN/red. Libere espacio en la partición reservada del sistema.')
    '0x800F0923' = @('Controlador o aplicación incompatible', 'Un driver o programa incompatible impide la actualización. Revise los logs de compatibilidad.')
    '0x800F081F' = @('No se encuentran archivos de origen de componentes', 'Almacén de componentes dañado. Ejecute DISM /Online /Cleanup-Image /RestoreHealth y sfc /scannow.')
    '0x800F0831' = @('Falta paquete previo en el almacén de componentes', 'Falta una actualización acumulativa previa. Instale las actualizaciones pendientes anteriores.')
    '0x80070002' = @('Archivo no encontrado', 'Falta un archivo requerido o la caché de Windows Update está dañada. Reinicie los servicios wuauserv/bits y limpie SoftwareDistribution.')
    '0x80070003' = @('Ruta no encontrada', 'Ruta de archivos de actualización inexistente o dañada. Limpie la caché de Windows Update.')
    '0x80070005' = @('Acceso denegado', 'Permisos insuficientes o un antivirus bloquea archivos. Ejecute como administrador y revise el antivirus.')
    '0x8007000D' = @('Datos no válidos', 'Archivos de actualización corruptos. Limpie SoftwareDistribution y reintente.')
    '0x80070057' = @('Parámetro incorrecto', 'Configuración o datos de actualización inválidos. Suele resolverse reparando componentes con DISM.')
    '0x80070070' = @('Espacio en disco insuficiente', 'No hay espacio libre suficiente. Libere al menos 20 GB en la unidad del sistema.')
    '0x80070490' = @('Elemento no encontrado en el almacén de componentes', 'Almacén de servicio (CBS) dañado. Ejecute DISM /RestoreHealth y sfc /scannow.')
    '0x80070BC2' = @('Reinicio pendiente', 'Hay un reinicio pendiente que impide continuar. Reinicie el equipo y reintente.')
    '0x80072EE7' = @('No se puede resolver el nombre del servidor', 'Fallo de DNS o conectividad: no se alcanzaron los servidores de actualización. Revise red, DNS, proxy y firewall.')
    '0x80072EFE' = @('Conexión interrumpida', 'La conexión con el servidor se cortó durante la descarga. Revise red/proxy y reintente.')
    '0x80072EE2' = @('Tiempo de espera agotado', 'Los servidores de actualización no respondieron a tiempo. Revise red, VPN o proxy.')
    '0x80073712' = @('Archivo de componente dañado o ausente', 'Almacén de componentes dañado. Ejecute DISM /RestoreHealth y sfc /scannow.')
    '0x800705B4' = @('Tiempo de espera de la operación', 'El servicio tardó demasiado. Suele deberse a servicios de actualización bloqueados o disco lento.')
    '0x80240017' = @('Actualización no aplicable', 'La actualización no es aplicable a este equipo o faltan requisitos previos.')
    '0x8024402C' = @('Error de nombre o proxy en Windows Update', 'Configuración de proxy/DNS incorrecta que impide contactar con el servicio.')
    '0x80240034' = @('Fallo de descarga de la actualización', 'Descarga corrupta o interrumpida. Limpie SoftwareDistribution y reintente.')
    '0x8007001F' = @('Dispositivo no funciona correctamente', 'Un dispositivo o driver falló durante la instalación. Revise controladores recientes.')
    '0x80004005' = @('Error no especificado', 'Fallo genérico. Revise el contexto del log (permisos, antivirus, archivos bloqueados).')
    '0x8031004A' = @('Problema con BitLocker / cifrado de unidad', 'El cifrado de la unidad interfiere. Suspenda BitLocker antes de actualizar.')
    '0x0000007E' = @('Pantallazo azul: excepción no controlada (SYSTEM_THREAD_EXCEPTION_NOT_HANDLED)', 'Un driver del sistema provocó un BSOD durante la actualización. Identifique el driver en el log.')
    '0xC0000225' = @('Elemento no encontrado en el arranque', 'Problema de arranque/BCD. Revise el cargador de arranque y el modo UEFI.')
    '0x00000000' = @('Sin error (código nulo)', 'Operación correcta; no indica causa del fallo.')

    # --- Requisitos y compatibilidad (Setup / MOSETUP) ---
    '0xC1900106' = @('Instalación cancelada por el usuario', 'La instalación se cerró o canceló antes de terminar. Vuelva a lanzarla sin cerrar la ventana ni apagar el equipo.')
    '0xC190010D' = @('Línea de comandos de instalación no válida', 'Se pasó un parámetro de setup incorrecto. Revise los argumentos usados con setup.exe o el asistente.')
    '0xC1900201' = @('El equipo no cumple los requisitos mínimos', 'Revise requisitos de Windows 11: CPU compatible, 4 GB de RAM, TPM 2.0, Secure Boot y 64 GB de disco.')
    '0xC1900202' = @('Hardware no compatible con la versión de Windows', 'El equipo no cumple los requisitos de la versión destino. Compruébelo con PC Health Check.')
    '0xC1900210' = @('Sin datos de compatibilidad (appraiser)', 'No se pudo completar el análisis de compatibilidad. Reinicie, actualice Windows y vuelva a intentarlo.')
    '0xC190020E' = @('Espacio en disco insuficiente', 'No hay espacio suficiente en la unidad del sistema. Libere varios GB con Liberador de espacio y reintente.')

    # --- Sufijos de 0xC1900101 (fase y driver) ---
    '0x20004' = @('Fallo de arranque SafeOS (driver de almacenamiento/chipset)', 'Fallo en la fase SafeOS. Suele deberse a drivers de controladora de disco (p. ej. Intel RST/SST) o antivirus. Actualice o desinstale esos drivers.')
    '0x20017' = @('Fallo de arranque SafeOS por driver', 'Un driver incompatible provocó un error en la fase SafeOS. Actualice drivers, desconecte periféricos y desinstale software de seguridad de terceros.')
    '0x30018' = @('Fallo en la fase FIRST_BOOT por driver', 'Un driver falló en el primer arranque tras instalar. Actualice drivers (gráfica, red, chipset) y desconecte periféricos.')
    '0x3000D' = @('Fallo en FIRST_BOOT durante la migración de datos', 'Error al migrar datos y configuración en el primer arranque; suele ser un driver o un perfil de usuario dañado.')
    '0x4000D' = @('Fallo en SECOND_BOOT durante la migración de datos', 'Error de migración en el segundo arranque; suele ser un driver o aplicación incompatible.')
    '0x40017' = @('Fallo en SECOND_BOOT por driver', 'Un driver falló en el segundo arranque. Actualice o desinstale drivers recientes y desconecte periféricos USB.')

    # --- Errores de Windows (Win32 / HRESULT) ---
    '0x80070006' = @('Identificador no válido', 'Un proceso usó un manejador inválido; suele ser un fallo transitorio. Reinicie y reintente.')
    '0x80070008' = @('Memoria insuficiente', 'No hay memoria suficiente para completar la operación. Cierre aplicaciones o aumente el archivo de paginación.')
    '0x8007000E' = @('Memoria insuficiente (sin memoria)', 'Se agotó la memoria disponible. Cierre aplicaciones y reintente; revise la RAM si persiste.')
    '0x80070013' = @('Medio protegido contra escritura', 'La unidad o el soporte está protegido contra escritura. Compruebe el estado de solo lectura del disco.')
    '0x80070015' = @('El dispositivo no está listo', 'Una unidad o dispositivo no respondió. Revise conexiones y estado del disco.')
    '0x80070017' = @('Error de datos (CRC)', 'Lectura de datos dañada, posible disco con errores o ISO/archivo corrupto. Ejecute chkdsk y vuelva a descargar el archivo.')
    '0x80070020' = @('Violación de uso compartido', 'Otro proceso (antivirus, copia de seguridad) bloquea un archivo. Cierre esos programas y reintente.')
    '0x80070021' = @('Violación de bloqueo de archivo', 'Un archivo está bloqueado por otro proceso. Reinicie y reintente.')
    '0x80070032' = @('Solicitud no admitida', 'La operación no es compatible con el dispositivo o configuración actual.')
    '0x80070035' = @('No se encuentra la ruta de red', 'Falla el acceso a un recurso de red. Revise la conectividad y el nombre del recurso.')
    '0x8007003B' = @('Error de red inesperado', 'La conexión de red falló durante la operación. Revise cable, Wi-Fi y VPN.')
    '0x80070079' = @('Tiempo de espera de semáforo agotado', 'Operación de E/S demasiado lenta. Suele indicar disco o red lentos o con fallos.')
    '0x80070091' = @('El directorio no está vacío', 'No se pudo eliminar una carpeta porque contiene archivos. Elimine su contenido manualmente.')
    '0x800700B7' = @('El archivo ya existe', 'Se intentó crear un archivo o carpeta que ya existe. Elimine los restos de una instalación anterior.')
    '0x800700C1' = @('Programa o DLL no válido', 'Un ejecutable está dañado o no es de la arquitectura correcta. Ejecute sfc /scannow.')
    '0x800703E3' = @('Operación de E/S cancelada', 'La operación fue abortada por cierre del proceso o fallo del dispositivo. Revise el disco y reintente.')
    '0x80070422' = @('Servicio deshabilitado', 'Un servicio necesario (p. ej. Windows Update o BITS) está deshabilitado. Habilítelo en services.msc.')
    '0x80070424' = @('Servicio no instalado', 'El servicio requerido no existe en el sistema. Repare con sfc /scannow y DISM.')
    '0x80070426' = @('El servicio no está iniciado', 'Inicie el servicio requerido (Windows Update, BITS, Servicios criptográficos) en services.msc.')
    '0x8007042B' = @('El proceso terminó inesperadamente', 'Consulte el código extendido para identificar la operación. Con 0x4000D, revise qué archivo, aplicación o controlador impidió la migración de datos.')
    '0x8007045D' = @('Error de dispositivo de E/S', 'No se pudo leer o escribir en el disco o medio. Revise el estado del disco y los cables, y ejecute chkdsk.')
    '0x800704C7' = @('Operación cancelada por el usuario', 'La operación se canceló manualmente o por cierre de la ventana.')
    '0x800704CF' = @('Red no accesible', 'No hay conexión de red alcanzable. Revise adaptador, DNS y puerta de enlace.')
    '0x80070520' = @('Sesión de inicio de sesión inexistente', 'Problema con la sesión del usuario. Cierre sesión, reinicie e inténtelo de nuevo.')
    '0x80070522' = @('Falta un privilegio requerido', 'El proceso no se ejecuta con privilegios suficientes. Ejecute como administrador.')
    '0x80070570' = @('Archivo o directorio dañado', 'Sistema de archivos o archivos de origen corruptos. Ejecute chkdsk /f, sfc /scannow y vuelva a descargar el ISO.')
    '0x80070571' = @('Disco dañado', 'El volumen presenta corrupción. Ejecute chkdsk /f y revise el estado SMART del disco.')
    '0x800705AA' = @('Recursos del sistema insuficientes', 'No hay recursos de sistema suficientes. Cierre aplicaciones y reinicie.')
    '0x800706BA' = @('El servidor RPC no está disponible', 'Servicios RPC o firewall bloquean la comunicación. Verifique que RPC y DCOM estén en ejecución.')
    '0x800706BE' = @('Falló la llamada a procedimiento remoto', 'Fallo de RPC con un servicio. Reinicie el servicio o el equipo y revise el firewall.')
    '0x80070643' = @('Error grave durante la instalación (MSI)', 'Un instalador MSI falló. Repare el instalador de Windows, reinicie y reintente.')
    '0x80070652' = @('Hay otra instalación en curso', 'Otro instalador está en ejecución. Espere a que termine o reinicie el equipo.')
    '0x80070659' = @('Directiva del sistema impide la instalación', 'Una directiva (AppLocker, Directiva de grupo) bloquea la instalación. Revise las restricciones del administrador.')
    '0x80070666' = @('Ya hay otra versión instalada', 'Existe otra versión del producto instalada. Desinstálela antes de continuar.')
    '0x80070BC9' = @('Se requiere reinicio para completar', 'Debe reiniciar para finalizar la operación pendiente y volver a intentarlo.')
    '0x800707E7' = @('Fallo en la migración de datos (fase de actualización)', 'Error de migración al actualizar; suele estar asociado a drivers o software incompatible. Revise setupact.log.')

    '0x80004001' = @('No implementado', 'Un componente llamó a una función no implementada. Actualice o repare el componente afectado.')
    '0x80004002' = @('Interfaz no admitida', 'Un componente COM no está registrado o está dañado. Ejecute sfc /scannow.')
    '0x80004003' = @('Puntero no válido', 'Error de programación en un componente. Actualice el software implicado.')
    '0x80004004' = @('Operación anulada', 'Un componente abortó la operación. Reintente tras reiniciar.')
    '0x8000FFFF' = @('Error catastrófico', 'Fallo grave de un componente. Reinicie y repare con sfc /scannow y DISM.')
    '0x80040154' = @('Clase no registrada', 'Falta un registro COM. Repare o reinstale el componente indicado y ejecute sfc /scannow.')
    '0x800401F0' = @('CoInitialize no se ha llamado', 'Un componente COM se usó sin inicializar. Actualice el software que lo llama.')
    '0x80010108' = @('El objeto invocado se desconectó de sus clientes', 'Fallo de comunicación COM; reinicie el servicio implicado.')
    '0x80020009' = @('Excepción en el componente', 'Un componente lanzó una excepción. Revise el log del programa indicado.')
    '0x80041001' = @('Error genérico de WMI', 'Fallo de WMI. Reconstruya el repositorio con winmgmt /verifyrepository y /salvagerepository.')
    '0x80041002' = @('Objeto WMI no encontrado', 'Falta una clase o instancia WMI. Repare el repositorio WMI.')
    '0x80041003' = @('Acceso denegado en WMI', 'Permisos insuficientes en WMI. Ejecute como administrador.')
    '0x8004100E' = @('Espacio de nombres WMI no válido', 'El espacio de nombres WMI no existe. Repare el repositorio WMI.')
    '0x80041010' = @('Clase WMI no válida', 'La clase WMI no existe o está dañada. Repare WMI.')
    '0x80080005' = @('Falló la ejecución del servidor COM', 'Un servidor COM no pudo ejecutarse. Revise permisos y que el servicio esté disponible.')
    '0x80090008' = @('Parámetro incorrecto (criptografía)', 'Problema con servicios criptográficos. Revise el servicio CryptSvc y reinícielo.')
    '0x800B0100' = @('Sin firma digital', 'El archivo no tiene firma válida; podría estar corrupto o alterado. Descárguelo de nuevo.')
    '0x800B0101' = @('Certificado caducado', 'Un certificado ha caducado o la fecha del sistema es incorrecta. Revise fecha y hora.')
    '0x800B0109' = @('Certificado raíz no confiable', 'La cadena de certificados llega a una raíz no confiable. Actualice los certificados raíz de Windows.')
    '0x800B010A' = @('No se pudo construir la cadena de certificados', 'Falta un certificado intermedio o raíz. Actualice los certificados y compruebe la conexión.')
    '0x80096004' = @('Firma de certificado no válida', 'La firma del certificado no se verifica. El archivo puede estar dañado; descárguelo de nuevo.')

    # --- Red y conectividad ---
    '0x80072AF9' = @('No se reconoce el host', 'Fallo de DNS o red al resolver el servidor. Revise DNS, proxy y conexión.')
    '0x80072746' = @('Conexión restablecida por el host remoto', 'El servidor cerró la conexión. Revise red, VPN y firewall.')
    '0x8007274C' = @('Tiempo de conexión agotado', 'El servidor no respondió. Revise red, firewall o proxy.')
    '0x8007274D' = @('Conexión rechazada', 'El servidor rechazó la conexión. Revise firewall, proxy y que el servicio esté disponible.')
    '0x80072751' = @('Host inaccesible', 'No hay ruta al servidor. Revise puerta de enlace, VPN y red.')
    '0x80072EE6' = @('URL no válida', 'La dirección del servidor de actualización no es válida. Revise la configuración de WSUS/proxy.')
    '0x80072EFD' = @('No se puede conectar con el servidor', 'No se alcanzó el servidor de actualización. Revise red, proxy y firewall.')
    '0x80072EFF' = @('Conexión restablecida', 'La conexión se restableció durante la transferencia. Reintente con conexión estable.')
    '0x80072F05' = @('Fecha de certificado no válida', 'La fecha/hora del sistema es incorrecta o el certificado del servidor ha caducado. Corrija la fecha y hora.')
    '0x80072F06' = @('Nombre del certificado no coincide', 'El certificado del servidor no coincide con el nombre; posible proxy o inspección TLS. Revise proxy/antivirus.')
    '0x80072F0D' = @('Certificado de seguridad no válido', 'Fallo de validación del certificado del servidor. Revise fecha/hora, proxy y certificados raíz.')
    '0x80072F78' = @('Respuesta no válida del servidor', 'El servidor devolvió una respuesta inesperada, a menudo por proxy o filtro. Revise proxy/antivirus.')
    '0x80072F7D' = @('Error de canal seguro (TLS)', 'Fallo TLS/SSL con el servidor. Habilite TLS 1.2 y revise fecha/hora y proxy.')
    '0x80072F8F' = @('Error de seguridad TLS/SSL', 'Falló la negociación TLS; suele deberse a fecha y hora incorrectas o a TLS 1.2 deshabilitado.')

    # --- Windows Update (WU_E_*) ---
    '0x80240001' = @('Windows Update no está disponible', 'El servicio de Windows Update no está en ejecución. Inicie wuauserv.')
    '0x80240002' = @('Capacidad máxima alcanzada', 'Se alcanzó el límite de capacidad de Windows Update. Reintente en otro momento.')
    '0x80240003' = @('Identificador de actualización desconocido', 'La actualización solicitada no existe. Actualice el catálogo y reintente.')
    '0x80240009' = @('Operación en curso', 'Ya hay una operación de Windows Update en curso. Espere o reinicie.')
    '0x8024000B' = @('Operación cancelada', 'La operación de actualización se canceló. Reintente.')
    '0x8024000C' = @('Sin actualizaciones que procesar', 'No hay actualizaciones aplicables en la búsqueda.')
    '0x8024000E' = @('Datos de actualización con formato XML no válido', 'Datos de actualización mal formados o caché dañada. Limpie SoftwareDistribution.')
    '0x80240016' = @('Instalación no permitida ahora', 'Hay otra instalación en curso o un reinicio pendiente. Reinicie y reintente.')
    '0x80240019' = @('Conflicto de instalación exclusiva', 'Otra actualización exclusiva está instalándose. Espere a que termine.')
    '0x8024001E' = @('El servicio se está deteniendo', 'La operación se canceló porque el servicio se detuvo. Reinicie el servicio o el equipo.')
    '0x8024002C' = @('Origen necesario para una actualización diferencial', 'El paquete diferencial requiere archivos de origen. Compruebe la disponibilidad del origen o del paquete completo.')
    '0x8024002E' = @('Acceso a Windows Update deshabilitado', 'Revise el estado del servicio y la directiva de Windows Update. En equipos administrados, compruebe el origen de actualizaciones configurado.')
    '0x8024001F' = @('Sin conexión', 'Windows Update no tiene conexión. Revise la red.')
    '0x80240020' = @('Sin usuario interactivo', 'La operación requiere un usuario con sesión iniciada. Inicie sesión.')
    '0x80240022' = @('Todas las actualizaciones fallaron', 'Ninguna actualización se instaló correctamente. Revise los registros de Windows Update y ejecute DISM.')
    '0x80240031' = @('Archivo de actualización no válido', 'El archivo de actualización está dañado. Limpie SoftwareDistribution y reintente.')
    '0x80240033' = @('Licencia (EULA) no disponible', 'No se pudo obtener el contrato de licencia. Revise la conexión.')
    '0x80240035' = @('Actualización no procesada', 'La actualización no se pudo procesar. Reintente tras limpiar la caché de Windows Update.')
    '0x80240FFF' = @('Error inesperado de Windows Update', 'Error inesperado del agente de actualización. Ejecute el solucionador de problemas y limpie SoftwareDistribution.')
    '0x8024200B' = @('Falló el instalador de la actualización', 'El instalador de la actualización devolvió error. Revise CBS.log y ejecute DISM /RestoreHealth.')
    '0x8024200D' = @('La actualización requiere otra descarga', 'Falta contenido; descárguelo de nuevo. Limpie SoftwareDistribution.')
    '0x80242014' = @('Reinicio posterior pendiente', 'Hay un reinicio pendiente tras instalar. Reinicie el equipo.')
    '0x80242016' = @('Estado inesperado tras el reinicio', 'La actualización quedó en un estado inesperado tras reiniciar. Reintente o repare con DISM.')
    '0x80244010' = @('Se superó el máximo de viajes al servidor', 'Fallo de comunicación con el servidor de actualización; reintente o limpie la caché de Windows Update.')
    '0x80244016' = @('HTTP 400: solicitud incorrecta', 'El servidor rechazó la solicitud, a menudo por proxy. Revise proxy y red.')
    '0x80244017' = @('HTTP 401: no autorizado', 'Acceso denegado al servidor de actualización. Revise credenciales de proxy/WSUS.')
    '0x80244018' = @('HTTP 403: prohibido', 'El servidor prohíbe el acceso. Revise proxy, WSUS y firewall.')
    '0x80244019' = @('HTTP 404: no encontrado', 'No se encuentra el recurso en el servidor de actualización. Revise la configuración de WSUS.')
    '0x8024401B' = @('HTTP 407: autenticación de proxy requerida', 'El proxy exige autenticación. Revise la configuración y credenciales del proxy.')
    '0x8024401C' = @('HTTP 408: tiempo de espera de la solicitud', 'El servidor tardó demasiado en responder. Revise red y proxy.')
    '0x80244022' = @('HTTP 503: servicio no disponible', 'El servidor de actualización no está disponible temporalmente. Reintente más tarde.')
    '0x8024400D' = @('Servidor de actualizaciones no configurado', 'No hay servidor de actualización definido. Revise la directiva de grupo de WSUS.')
    '0x8024402F' = @('Procesamiento de CAB externo con errores', 'Falló el procesamiento externo de archivos CAB. Revise la conectividad y reintente.')
    '0x80245003' = @('Redirector de Windows Update dañado', 'El redirector no es válido o está corrupto. Limpie SoftwareDistribution y reinicie servicios de actualización.')
    '0x80246001' = @('URL de descarga no disponible', 'Windows Update no pudo obtener la URL de descarga. Revise la red y reintente.')
    '0x80246002' = @('Hash del archivo descargado no coincide', 'El archivo descargado está corrupto. Limpie SoftwareDistribution y vuelva a descargar.')
    '0x80246007' = @('Actualización no descargada', 'La actualización aún no se descargó. Reintente la descarga.')
    '0x80246008' = @('Falló la conexión con BITS', 'No se pudo comunicar con el Servicio de transferencia inteligente en segundo plano. Inicie el servicio BITS.')
    '0x80246017' = @('Usuario local no autorizado', 'El usuario no tiene permisos para descargar. Ejecute como administrador.')
    '0x80248007' = @('Faltan datos del almacén de Windows Update', 'Almacén de datos de actualización dañado. Elimine el contenido de SoftwareDistribution y reinicie servicios.')
    '0x8024A005' = @('Actualizaciones automáticas en pausa', 'Las actualizaciones automáticas están pausadas por directiva. Reanúdelas o revise la directiva.')

    # --- Almacén de componentes / servicing (CBS, DISM) ---
    '0x80073701' = @('Falta un ensamblado del almacén de componentes', 'Almacén de componentes dañado. Ejecute DISM /RestoreHealth y sfc /scannow.')
    '0x80073715' = @('Hash de archivo del almacén de componentes no coincide', 'Archivo de componente corrupto. Ejecute DISM /RestoreHealth y sfc /scannow.')
    '0x8007371B' = @('Transacción de componentes incompleta', 'Operación de servicing interrumpida. Reinicie y ejecute DISM /RestoreHealth.')
    '0x80073D02' = @('Paquete de aplicación en uso', 'La aplicación está en uso y no se puede actualizar. Ciérrela y reintente.')
    '0x800F0805' = @('Paquete no válido', 'El paquete de actualización no es válido. Vuelva a descargarlo.')
    '0x800F081E' = @('Paquete no aplicable', 'La actualización no se aplica a esta edición/versión. Compruebe que corresponde al sistema.')
    '0x800F0821' = @('Operación de servicing abortada', 'La operación de servicing se canceló. Reinicie y reintente.')
    '0x800F0825' = @('No se puede desinstalar el paquete', 'El paquete no se puede desinstalar por dependencias. Revise el estado con DISM.')
    '0x800F082F' = @('Reinicio pendiente en servicing', 'Hay una operación de servicing pendiente de reinicio. Reinicie el equipo.')
    '0x800F0900' = @('Error de análisis XML en servicing', 'Datos de servicing dañados. Ejecute DISM /RestoreHealth.')
    '0x800F0906' = @('No se pudo descargar el origen de DISM', 'DISM no encontró el origen. Use /Source con un ISO de la misma versión.')
    '0x800F0907' = @('La directiva de grupo bloquea el origen de DISM', 'Una directiva impide descargar archivos de origen. Revise la directiva de grupo de componentes opcionales.')
    '0x800F0954' = @('Directiva (WSUS) bloquea componentes opcionales', 'El equipo usa WSUS y no puede descargar componentes opcionales. Revise la directiva o use un origen local.')
    '0x800F0984' = @('Falta binario coincidente (PSFX)', 'El payload de la actualización es inconsistente. Ejecute DISM /RestoreHealth.')
    '0x800F0986' = @('Error al aplicar delta (PSFX)', 'Falló la aplicación de la actualización diferencial. Ejecute DISM /RestoreHealth y reintente.')
    '0x800F0988' = @('Combinación de deltas no válida (PSFX)', 'Combinación de actualizaciones inválida; repare con DISM /RestoreHealth y reintente.')

    # --- Estados NTSTATUS y pantallazos azules (bugchecks) ---
    '0xC0000001' = @('Operación fallida', 'Fallo genérico. Revise el log asociado para más contexto.')
    '0xC0000005' = @('Infracción de acceso', 'Un programa o driver accedió a memoria no válida. Actualice o desinstale el software o driver implicado.')
    '0xC000000F' = @('El archivo no existe', 'Falta un archivo necesario. Repare con sfc /scannow y DISM.')
    '0xC0000022' = @('Acceso denegado', 'Permisos insuficientes. Ejecute como administrador y revise antivirus.')
    '0xC0000034' = @('Nombre de objeto no encontrado', 'No se encuentra un archivo o clave requerida. Repare con sfc /scannow.')
    '0xC000007B' = @('Imagen incorrecta (arquitectura)', 'Un programa o DLL es de arquitectura distinta. Reinstale los componentes de Visual C++.')
    '0xC000009A' = @('Recursos insuficientes', 'No hay recursos suficientes del sistema. Cierre programas y reinicie.')
    '0xC0000135' = @('No se encuentra una DLL', 'Falta una DLL. Instale los redistribuibles necesarios o repare con sfc.')
    '0xC0000142' = @('Falló la inicialización de una DLL', 'Una DLL no pudo inicializarse. Reinstale el programa o repare con sfc.')
    '0xC0000185' = @('Error de E/S del dispositivo', 'Error de lectura/escritura del disco. Revise cables y estado del disco.')
    '0xC000021A' = @('Proceso crítico del sistema finalizado', 'Un proceso crítico (winlogon/csrss) terminó. Suele indicar archivos o drivers dañados. Use la recuperación del sistema y sfc.')
    '0xC0000221' = @('Imagen dañada (checksum)', 'Un archivo del sistema está dañado. Ejecute sfc /scannow y DISM.')
    '0xC0000428' = @('Firma digital de un controlador no verificable', 'Un driver o archivo de arranque no está firmado correctamente. Actualice o elimine el driver.')
    '0x0000000A' = @('Pantallazo IRQL_NOT_LESS_OR_EQUAL', 'Un driver accedió a memoria con un IRQL incorrecto. Actualice o desinstale drivers recientes.')
    '0x0000001A' = @('Pantallazo MEMORY_MANAGEMENT', 'Error grave de memoria. Ejecute el diagnóstico de memoria y revise la RAM.')
    '0x0000001E' = @('Pantallazo KMODE_EXCEPTION_NOT_HANDLED', 'Excepción no controlada en modo kernel, por driver o software. Actualice o desinstale drivers.')
    '0x00000024' = @('Pantallazo NTFS_FILE_SYSTEM', 'Error del sistema de archivos NTFS. Ejecute chkdsk /f y revise el disco.')
    '0x0000003B' = @('Pantallazo SYSTEM_SERVICE_EXCEPTION', 'Excepción en un servicio del sistema; normalmente un driver. Actualice drivers.')
    '0x00000050' = @('Pantallazo PAGE_FAULT_IN_NONPAGED_AREA', 'Se accedió a memoria no válida. Revise RAM, drivers y antivirus.')
    '0x0000007A' = @('Pantallazo KERNEL_DATA_INPAGE_ERROR', 'Error al leer datos del disco a memoria. Revise el disco, cables y RAM.')
    '0x0000007B' = @('Pantallazo INACCESSIBLE_BOOT_DEVICE', 'Windows no accede al disco de arranque. Revise el driver de almacenamiento y el modo SATA/AHCI/RAID en BIOS.')
    '0x0000007F' = @('Pantallazo UNEXPECTED_KERNEL_MODE_TRAP', 'Excepción de CPU no controlada; suele ser hardware, overclock o RAM. Revise hardware.')
    '0x0000009F' = @('Pantallazo DRIVER_POWER_STATE_FAILURE', 'Un driver falló en un cambio de estado de energía. Actualice drivers y revise ajustes de energía.')
    '0x000000BE' = @('Pantallazo ATTEMPTED_WRITE_TO_READONLY_MEMORY', 'Un driver intentó escribir en memoria de solo lectura. Actualice o desinstale el driver.')
    '0x000000C2' = @('Pantallazo BAD_POOL_CALLER', 'Un driver usó el pool de memoria incorrectamente. Actualice drivers.')
    '0x000000C5' = @('Pantallazo DRIVER_CORRUPTED_EXPOOL', 'Un driver corrompió memoria del sistema. Actualice o desinstale drivers recientes.')
    '0x000000D1' = @('Pantallazo DRIVER_IRQL_NOT_LESS_OR_EQUAL', 'Un driver accedió a memoria no válida. Identifique y actualice el driver (red, gráficos).')
    '0x000000EA' = @('Pantallazo THREAD_STUCK_IN_DEVICE_DRIVER', 'Un driver gráfico se quedó bloqueado. Actualice el driver de la tarjeta gráfica.')
    '0x000000ED' = @('Pantallazo UNMOUNTABLE_BOOT_VOLUME', 'No se puede montar el volumen de arranque. Ejecute chkdsk y repare el arranque.')
    '0x000000EF' = @('Pantallazo CRITICAL_PROCESS_DIED', 'Un proceso crítico del sistema terminó. Suele ser un driver o disco con problemas; ejecute sfc y DISM.')
    '0x000000F4' = @('Pantallazo CRITICAL_OBJECT_TERMINATION', 'Un proceso o hilo crítico terminó. Revise el disco, la RAM y los drivers.')
    '0x000000FC' = @('Pantallazo ATTEMPTED_EXECUTE_OF_NOEXECUTE_MEMORY', 'Se intentó ejecutar memoria no ejecutable; driver o RAM. Actualice drivers.')
    '0x000000FE' = @('Pantallazo BUGCODE_USB_DRIVER', 'Problema con un driver o dispositivo USB. Desconecte periféricos USB y actualice drivers.')
    '0x00000109' = @('Pantallazo CRITICAL_STRUCTURE_CORRUPTION', 'Se detectó corrupción de estructuras críticas del kernel. Actualice drivers y revise la RAM.')
    '0x00000116' = @('Pantallazo VIDEO_TDR_FAILURE', 'El driver gráfico no respondió. Actualice o reinstale el driver gráfico (use DDU).')
    '0x00000117' = @('Pantallazo VIDEO_TDR_TIMEOUT_DETECTED', 'El driver gráfico tardó demasiado en responder. Actualice el driver de gráficos.')
    '0x00000124' = @('Pantallazo WHEA_UNCORRECTABLE_ERROR', 'Error de hardware no corregible (CPU, RAM, disco). Revise temperaturas, overclock y hardware.')
    '0x00000133' = @('Pantallazo DPC_WATCHDOG_VIOLATION', 'Un driver tardó demasiado en una rutina diferida; suele ser SSD o firmware antiguo. Actualice firmware y drivers de almacenamiento.')
    '0x00000139' = @('Pantallazo KERNEL_SECURITY_CHECK_FAILURE', 'Se detectó corrupción de memoria; suele ser un driver. Actualice drivers y revise RAM.')
    '0x0000013A' = @('Pantallazo KERNEL_MODE_HEAP_CORRUPTION', 'Corrupción del montón del kernel por un driver. Actualice o desinstale drivers.')
    '0x00000154' = @('Pantallazo UNEXPECTED_STORE_EXCEPTION', 'Excepción en el almacén de memoria; suele ser disco o antivirus. Revise el disco y el software de seguridad.')
}

$script:INDICE_CODIGOS = $null

function ConvertTo-ValorCodigo {
    param([string]$Codigo)
    $h = ($Codigo.Trim() -replace '^0[xX]', '')
    if ($h -notmatch '^[0-9A-Fa-f]{1,8}$') { return $null }
    [Convert]::ToUInt32($h, 16)
}

function Get-ContextoCodigoError {
    param([string]$Codigo)
    if ([string]::IsNullOrWhiteSpace($Codigo)) { return $null }
    $norm = $Codigo.Trim()
    $val = ConvertTo-ValorCodigo $norm
    if ($null -eq $val) {
        return [pscustomobject]@{ Codigo = $norm; Nombre = 'Formato de código no válido'; Motivo = 'Introduzca de uno a ocho dígitos hexadecimales, con prefijo 0x opcional.'; Conocido = $false }
    }
    $norm = '0x{0:X8}' -f $val
    if (-not $script:INDICE_CODIGOS) {
        $script:INDICE_CODIGOS = @{}
        foreach ($k in $script:CATALOGO_CODIGOS.Keys) {
            $n = ConvertTo-ValorCodigo $k
            if ($null -ne $n) { $script:INDICE_CODIGOS[[uint32]$n] = $script:CATALOGO_CODIGOS[$k] }
        }
    }
    if ($script:INDICE_CODIGOS.ContainsKey([uint32]$val)) {
        $v = $script:INDICE_CODIGOS[[uint32]$val]
        return [pscustomobject]@{ Codigo = $norm; Nombre = $v[0]; Motivo = $v[1]; Conocido = $true }
    }
    [pscustomobject]@{ Codigo = $norm; Nombre = 'Código sin descripción en la biblioteca'; Motivo = 'Busque el código en el log (setuperr.log / setupact.log) y en la documentación de Microsoft para más contexto.'; Conocido = $false }
}

# ============================================================
# REGIÓN: MOTOR DE DIAGNÓSTICO AUTOMÁTICO
# ============================================================
function Invoke-DiagnosticoRollback {
    param(
        [System.Collections.Generic.List[PSObject]]$Eventos,
        [System.Collections.Generic.List[PSObject]]$LineasSetupErr,
        [System.Collections.Generic.List[PSObject]]$LineasSetupAct,
        [System.Collections.Generic.List[PSObject]]$LineasRollback,
        $Evidencia
    )

    $puntuaciones = @{}
    $codigosEncontrados = [System.Collections.Generic.List[string]]::new()
    $detalles = [System.Collections.Generic.List[string]]::new()

    # Función auxiliar para buscar patrones en texto
    $buscarEnTexto = {
        param($texto, $patrones)
        foreach ($p in $patrones) {
            if ($texto -match [regex]::Escape($p)) { return $true }
        }
        return $false
    }

    # Analizar eventos
    foreach ($ev in $Eventos) {
        if ($Evidencia -and $Evidencia.Inicio -and ($ev.Hora -lt $Evidencia.Inicio -or $ev.Hora -gt $Evidencia.Fin.AddHours(2))) { continue }
        if ($ev.CodigoError) { $codigosEncontrados.Add($ev.CodigoError) }
        foreach ($categoria in $script:PATRONES_ROLLBACK.Keys) {
            if (& $buscarEnTexto $ev.Mensaje $script:PATRONES_ROLLBACK[$categoria]) {
                if (-not $puntuaciones.ContainsKey($categoria)) { $puntuaciones[$categoria] = 0 }
                $puntuaciones[$categoria] += if ($ev.Nivel -in 'Error','Crítico') { 3 } else { 1 }
            }
        }
    }

    # Analizar líneas de logs
    $todasLineas = @()
    if ($LineasSetupErr) { $todasLineas += $LineasSetupErr }
    if ($LineasSetupAct) { $todasLineas += $LineasSetupAct }
    if ($LineasRollback) { $todasLineas += $LineasRollback }

    foreach ($linea in $todasLineas) {
        if ($Evidencia -and $Evidencia.Inicio -and $linea.Texto -match '^\s*(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})') {
            $fechaLinea = "$($Matches[1]) $($Matches[2])"
            if ($fechaLinea -lt $Evidencia.Inicio.ToString('yyyy-MM-dd HH:mm:ss') -or
                $fechaLinea -gt $Evidencia.Fin.AddHours(2).ToString('yyyy-MM-dd HH:mm:ss')) { continue }
        }
        if ($linea.CodigoError) { $codigosEncontrados.Add($linea.CodigoError) }
        foreach ($categoria in $script:PATRONES_ROLLBACK.Keys) {
            if (& $buscarEnTexto $linea.Texto $script:PATRONES_ROLLBACK[$categoria]) {
                if (-not $puntuaciones.ContainsKey($categoria)) { $puntuaciones[$categoria] = 0 }
                $puntuaciones[$categoria] += if ($linea.Severidad -in 'Error','Crítico') { 2 } else { 1 }
            }
        }
    }

    # Determinar causa principal
    $causaPrincipal = 'No determinada'
    $confianza = 0
    $codigoPrincipal = ''

    if ($puntuaciones.Count -gt 0) {
        $maxCategoria = $puntuaciones.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1
        $causaPrincipal = $maxCategoria.Key
        $totalPuntos = ($puntuaciones.Values | Measure-Object -Sum).Sum
        $confianza = [Math]::Min(97, [Math]::Round(($maxCategoria.Value / $totalPuntos) * 100))
    }

    # Unificar las variantes de escritura antes de contar las apariciones.
    $codigosOrdenados = @($codigosEncontrados | ForEach-Object {
        $valor = ConvertTo-ValorCodigo $_
        if ($null -ne $valor) { '0x{0:X8}' -f $valor }
    } | Group-Object | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, Name)
    if ($codigosOrdenados.Count) { $codigoPrincipal = $codigosOrdenados[0].Name }
    if ($Evidencia) {
        $codigoConEvidencia = $Evidencia.Hallazgos | Where-Object { $_.Peso -ge 65 -and $_.Codigo } | Select-Object -First 1
        if ($codigoConEvidencia) { $codigoPrincipal = $codigoConEvidencia.Codigo }
    }

    # Descripción detallada
    $descripcion = switch ($causaPrincipal) {
        'Driver/Controlador'      { "Fallo en driver o controlador de hardware durante la actualización. El sistema revertió a Windows 10 debido a un controlador incompatible o que causó inestabilidad." }
        'TPM/SecureBoot'          { "Se encontraron indicios relacionados con TPM o Secure Boot. Compruebe los requisitos en el informe de compatibilidad de Setup." }
        'Espacio en disco'        { "Se encontraron indicios de espacio insuficiente. Identifique la unidad o partición indicada por Setup." }
        'Compatibilidad hardware'  { "Bloqueo de compatibilidad de hardware. El equipo no cumple uno o más requisitos de Windows 11." }
        'Compatibilidad de apps' { "Setup registró indicios de incompatibilidad de software. Vea los archivos de compatibilidad para identificar la aplicación." }
        'Error OOBE/FirstBoot'    { "Fallo durante la fase de configuración inicial (OOBE) o primer arranque de Windows 11, forzando la reversión." }
        'Error MoSetup'           { "Error en el motor de configuración (MoSetup). Puede indicar archivos de actualización corruptos o incompletos." }
        'Reversión general'       { "Proceso de reversión (rollback) detectado en los logs. La causa exacta requiere análisis adicional de los registros." }
        default                   { "No se detectó una causa clara de rollback. Es posible que los logs de actualización no estén disponibles o hayan sido eliminados." }
    }

    $nivelConfianza = if ($confianza -ge 80) { "Alta" }
                      elseif ($confianza -ge 50) { "Media" }
                      elseif ($confianza -gt 0)  { "Baja" }
                      else                       { "Sin datos" }

    $diagnostico = [PSCustomObject]@{
        CausaPrincipal   = $causaPrincipal
        Descripcion      = $descripcion
        CodigoError      = $codigoPrincipal
        NivelConfianza   = $nivelConfianza
        PorcentajeConf   = $confianza
        CodigosDetectados = ($codigosOrdenados | Select-Object -ExpandProperty Name) -join ', '
        CategoriasDetectadas = $puntuaciones
        FechaAnalisis    = Get-Date
        Evidencia        = $Evidencia
    }

    $script:DiagnosticoActual = $diagnostico
    return $diagnostico
}

# ============================================================
# REGIÓN: GENERACIÓN DE REPORTES
# ============================================================
function Get-ComprobacionesEquipo {
    param([string]$Medio, [System.Collections.IDictionary]$Comprobaciones)

    $comprobaciones['TPM'] = try {
        $tpm = @(Get-CimInstance -Namespace root\CIMV2\Security\MicrosoftTpm -ClassName Win32_Tpm -ErrorAction Stop)
        if (-not $tpm.Count) { 'TPM no detectado por Windows' }
        elseif ($tpm[0].SpecVersion -match '^2\.0(?:\s*,|$)') { "TPM 2.0 detectado · $($tpm[0].SpecVersion)" }
        else { "Versión detectada: $($tpm[0].SpecVersion) · comprobar requisito de TPM 2.0" }
    } catch { 'Consulta no disponible' }
    $comprobaciones['Secure Boot'] = try { if (Confirm-SecureBootUEFI -ErrorAction Stop) { 'Activado' } else { 'Desactivado' } } catch { 'Consulta no disponible' }
    $comprobaciones['Firmware'] = try {
        $firmware = (Get-ComputerInfo -Property BiosFirmwareType -ErrorAction Stop).BiosFirmwareType
        if ($firmware) { [string]$firmware } else { 'Consulta no disponible' }
    } catch { 'Consulta no disponible' }
    $comprobaciones['CPU'] = try {
        $cpu = @(Get-CimInstance Win32_Processor -ErrorAction Stop)
        if ($cpu.Count) { (($cpu | ForEach-Object Name) -join ', ') + ' · compatibilidad según el análisis de Setup' }
        else { 'CPU no detectada por la consulta' }
    } catch { 'Consulta no disponible' }
    $comprobaciones['Particiones'] = try {
        (Get-Partition -ErrorAction Stop | Where-Object { $_.IsSystem -or $_.IsBoot } | ForEach-Object {
            $particion = $_
            $volumen = Get-Volume -Partition $_ -ErrorAction SilentlyContinue
            $espacio = if ($volumen) { '{0:N1} MiB libres' -f ($volumen.SizeRemaining / 1MB) } else { 'espacio libre no disponible' }
            "Disco $($particion.DiskNumber), partición $($particion.PartitionNumber) · $espacio"
        }) -join ' | '
    } catch { 'Consulta no disponible' }
    if ($Medio) {
        try {
            $imagen = @('install.wim','install.esd' | ForEach-Object { Join-Path $Medio "sources\$_" } |
                Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
            if (-not $imagen.Count) { throw 'El medio no contiene sources\install.wim ni sources\install.esd.' }
            Import-Module Dism -ErrorAction Stop
            $edicion = Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name EditionID -ErrorAction Stop
            $idiomaHex = Get-ItemPropertyValue -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language' -Name InstallLanguage -ErrorAction Stop
            $idioma = [Globalization.CultureInfo]::GetCultureInfo([Convert]::ToInt32($idiomaHex,16)).Name
            $arquitectura = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITEW6432')
            if (-not $arquitectura) { $arquitectura = $env:PROCESSOR_ARCHITECTURE }
            $indices = @(Get-WindowsImage -ImagePath $imagen[0] -ErrorAction Stop | ForEach-Object {
                Get-WindowsImage -ImagePath $imagen[0] -Index $_.ImageIndex -ErrorAction Stop
            })
            $destinos = @($indices | Where-Object { $_.EditionId -eq $edicion -and ([version]$_.Version).Build -ge 22000 })
            $arquitecturas = @($arquitectura, @{ AMD64 = '9'; ARM64 = '12'; X86 = '0' }[$arquitectura])
            $compatibles = @($destinos | Where-Object { [string]$_.Architecture -in $arquitecturas })
            $comprobaciones['Edición'] = "Origen: $edicion · índices coincidentes: $($destinos.Count)"
            $comprobaciones['Arquitectura'] = "Origen: $arquitectura · destino: $(($destinos | ForEach-Object Architecture) -join ', ')"
            $comprobaciones['Idioma base'] = "Origen: $idioma · destino: $(($destinos | ForEach-Object DefaultLanguage) -join ', ')"
            $validacionMedio = if (-not $destinos.Count) { "El medio no ofrece Windows 11 para la edición instalada ($edicion)." }
                elseif (-not $compatibles.Count) { 'La arquitectura de la imagen no coincide con la del sistema.' }
                elseif (-not @($compatibles | Where-Object DefaultLanguage -eq $idioma).Count) { 'El idioma base de la imagen no coincide con el del sistema.' }
                else { 'Coinciden edición, arquitectura e idioma base. Confirme la opción de conservación en Setup.' }
            $comprobaciones['Medio de instalación'] = $validacionMedio
        } catch { $comprobaciones['Medio de instalación'] = "Consulta no disponible: $($_.Exception.Message)" }
    }
}

function Get-EvidenciaActualizacion {
    param([string]$Carpeta, [string]$Medio, [string]$InformeAnterior, [switch]$Anonimizar, $Eventos)

    $fuentes = [Collections.Generic.List[object]]::new()
    $hallazgos = [Collections.Generic.List[object]]::new()
    $comprobaciones = [ordered]@{}
    $patronHora = '^\s*(?<hora>\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2})'
    $registrar = {
        param($tipo, $detalle, $ruta, $linea, $hora, $codigo, $extendido, $fase, [int]$peso, $componente)
        $hallazgos.Add([pscustomobject]@{
            Tipo = $tipo; Detalle = $detalle; Archivo = $ruta; Linea = $linea; Hora = $hora
            Codigo = $codigo; Extendido = $extendido; Fase = $fase; Peso = $peso; Componente = $componente
        })
    }

    $raices = if ($Carpeta) {
        $Carpeta
        foreach ($subcarpeta in 'Panther', 'Rollback', 'SetupDiag') {
            $ruta = Join-Path $Carpeta $subcarpeta
            if (Test-Path -LiteralPath $ruta -PathType Container) { $ruta }
        }
    } else {
        @(
            (Join-Path $env:SystemDrive '$Windows.~BT\Sources\Panther')
            (Join-Path $env:SystemDrive '$Windows.~BT\Sources\Rollback')
            (Join-Path $env:windir 'Panther')
            (Join-Path $env:windir 'Panther\Rollback')
            (Join-Path $env:windir 'Logs\SetupDiag')
        )
    }
    $archivos = foreach ($raiz in $raices) {
        try {
            Get-ChildItem -LiteralPath $raiz -File -ErrorAction Stop
            $fuentes.Add([pscustomobject]@{ Ruta = $raiz; Estado = 'Accesible' })
        } catch {
            $estado = if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { 'Ausente' } else { 'Inaccesible' }
            $fuentes.Add([pscustomobject]@{ Ruta = $raiz; Estado = $estado })
        }
    }

    if (-not $Carpeta) {
        $archivos = @($archivos | Where-Object { $_ })
        foreach ($relativa in 'Logs\MoSetup\BlueBox.log', 'INF\setupapi.dev.log', 'Logs\CBS\CBS.log') {
            $ruta = Join-Path $env:windir $relativa
            try { $archivos += Get-Item -LiteralPath $ruta -ErrorAction Stop } catch {
                $fuentes.Add([pscustomobject]@{ Ruta = $ruta; Estado = [string]$_.CategoryInfo.Category })
            }
        }
        try {
            $resultado = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\Setup\SetupDiag\Results' -ErrorAction Stop
            $texto = ($resultado.PSObject.Properties | Where-Object { $_.Name -match 'Rule|Failure|Phase|Operation|Error' } |
                ForEach-Object { '{0} = {1}' -f $_.Name, $_.Value }) -join ' · '
            if ($texto) { & $registrar 'SetupDiag (Registro, fecha sin confirmar)' $texto $resultado.PSPath 0 '' '' '' '' 40 }
        } catch {
            $fuentes.Add([pscustomobject]@{ Ruta = 'HKLM:\SYSTEM\Setup\SetupDiag\Results'; Estado = [string]$_.CategoryInfo.Category })
        }
    }

    # Anclar el intento en los registros de Setup, antes de consultar fuentes auxiliares.
    $logs = @($archivos | Where-Object {
        $_.Name -match '^(setupact|setuperr)\.log$' -or ($_.Directory.Name -eq 'Rollback' -and $_.Extension -eq '.log')
    })
    $inicio = $null
    $fin = $null
    $datosLog = @{}
    $arranques = [Collections.Generic.List[datetime]]::new()
    foreach ($archivo in $logs) {
        $lectura = @(Read-LogPantherStreaming -RutaArchivo $archivo.FullName -MaxLineas 200 -Ultimas 1500 -EvidenciaIntermedia 2000)
        $datosLog[$archivo.FullName] = $lectura
        foreach ($fila in $lectura) {
            if ($fila.NumLinea -eq 0 -or $fila.Texto -notmatch $patronHora) { continue }
            $fecha = [datetime]::MinValue
            if (-not [datetime]::TryParseExact(($Matches.hora -replace 'T',' '), 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$fecha)) { continue }
            if (-not $fin -or $fecha -gt $fin) { $fin = $fecha }
            if ($archivo.Directory.Name -ne 'Rollback' -and $fila.Texto -match 'SetupHost::Initialize|SetupHost.*Command Line|SetupManager::Execute') {
                $arranques.Add($fecha)
            }
        }
    }
    if ($fin) {
        $inicio = $fin.AddDays(-2)
        $arranque = $arranques | Where-Object { $_ -ge $inicio } | Sort-Object -Descending | Select-Object -First 1
        if ($arranque) { $inicio = $arranque }
    }
    $contexto = @{}
    $modoInicio = 'Origen del inicio sin determinar'
    $resultadoScan = ''
    $momentoReinicio = $null
    $operaciones = @{
        '02' = 'DOWNLOAD_UPDATES'; '03' = 'INSTALL_UPDATES'; '07' = 'INSTALL_DRIVERS'; '0C' = 'APPLY_IMAGE'
        '0D' = 'MIGRATE_DATA'; '10' = 'ADD_DRIVER'; '17' = 'BOOT'; '18' = 'SYSPREP'
        '19' = 'OOBE'; '1E' = 'PRE_OOBE'; '1F' = 'POST_OOBE'
    }
    $candidatos = @($archivos | Where-Object {
        $_.Name -match '^(setupact|setuperr|BlueBox|setupapi\.dev|CBS)\.log$' -or
        $_.Name -match '^(CompatData.*\.xml|SetupDiagResults\.xml|.*_APPRAISER_HumanReadable\.xml|miglog\.xml|setupmem\.dmp)$' -or
        ($_.Directory.Name -eq 'Rollback' -and $_.Extension -eq '.log')
    } | Sort-Object @{ Expression = {
        if ($_.Name -in 'setuperr.log','setupact.log') { 0 }
        elseif ($_.Name -in 'setupapi.dev.log','CBS.log') { 2 }
        else { 1 }
    } }, LastWriteTime)
    foreach ($archivo in $candidatos) {
        $ruta = $archivo.FullName
        if ($archivo.Name -eq 'setupmem.dmp') {
            $fuentes.Add([pscustomobject]@{ Ruta = $ruta; Estado = 'Volcado localizado' })
            & $registrar 'Volcado de Setup' 'Se encontró un volcado. Consulte el resultado de SetupDiag para ver si fue interpretado.' $ruta 0 '' '' '' '' 10
            continue
        }
        if (($archivo.Name -eq 'CBS.log' -and (-not $inicio -or -not @($hallazgos | Where-Object { $_.Codigo -match '^0x800F' }).Count)) -or
            ($archivo.Name -eq 'setupapi.dev.log' -and -not @($hallazgos | Where-Object { $_.Codigo -eq '0xC1900101' -or $_.Tipo -eq 'Controlador' }).Count)) {
            $fuentes.Add([pscustomobject]@{ Ruta = $ruta; Estado = 'Omitido: sin indicios relacionados' })
            continue
        }
        if ($archivo.Extension -eq '.xml') {
            $lectorXml = $null
            try {
                $opciones = [Xml.XmlReaderSettings]::new()
                $opciones.DtdProcessing = [Xml.DtdProcessing]::Prohibit
                $opciones.XmlResolver = $null
                $opciones.MaxCharactersInDocument = 32MB
                $lectorXml = [Xml.XmlReader]::Create($ruta, $opciones)
                $doc = [Xml.XmlDocument]::new()
                $doc.XmlResolver = $null
                $doc.Load($lectorXml)
                $fechaXml = [datetime]::MinValue
                $fechaInterna = $doc.SelectSingleNode("//*[local-name()='UpgradeStartTime' or local-name()='ScanTime' or local-name()='ReportTime']")
                if ($fechaInterna) {
                    [void][datetime]::TryParse($fechaInterna.InnerText, [Globalization.CultureInfo]::InvariantCulture, 'AllowWhiteSpaces', [ref]$fechaXml)
                }
                if ($fechaXml -eq [datetime]::MinValue -and $archivo.Name -match '(?<fecha>\d{4}_\d{2}_\d{2}_\d{2}_\d{2}_\d{2})') {
                    [void][datetime]::TryParseExact($Matches.fecha, 'yyyy_MM_dd_HH_mm_ss', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$fechaXml)
                }
                $fechaConocida = $fechaXml -ne [datetime]::MinValue
                if (-not $fechaConocida -and -not $Carpeta) { $fechaXml = $archivo.LastWriteTime }
                if ($inicio -and $fechaXml -ne [datetime]::MinValue -and
                    ($fechaXml -lt $inicio.AddHours(-2) -or $fechaXml -gt $fin.AddHours(12))) {
                    $fuentes.Add([pscustomobject]@{ Ruta = $ruta; Estado = 'Fuera de la ventana del intento' })
                    continue
                }
                $estadoXml = if ($Carpeta -and -not $fechaConocida) { 'Leído: fecha del intento sin confirmar' } else { 'Leído' }
                if ($archivo.Name -eq 'SetupDiagResults.xml') {
                    $nodos = $doc.SelectNodes("//*[local-name()='ProfileName' or local-name()='FailureData' or local-name()='FailureDetails' or local-name()='LastPhase' or local-name()='LastOperation' or local-name()='Error' or local-name()='LogErrorLine' or local-name()='DeviceDriverInfo']")
                    $detalle = ($nodos | ForEach-Object { '{0}: {1}' -f $_.LocalName, $_.InnerText }) -join ' · '
                    if ($detalle) {
                        $codigoDiag = ''
                        $faseDiag = ''
                        if ($detalle -match '(?i)\b0x([0-9a-f]{8})\b') { $codigoDiag = '0x' + $Matches[1].ToUpperInvariant() }
                        if ($detalle -match '(?i)(?:LastPhase|Last Setup Phase)\s*[:=]\s*([\w ]+)') { $faseDiag = $Matches[1].Trim() }
                        & $registrar 'SetupDiag' $detalle $ruta 0 '' $codigoDiag '' $faseDiag 100
                    }
                } elseif ($archivo.Name -like 'CompatData*') {
                    foreach ($nodo in $doc.SelectNodes('//*[@BlockingType or @BlockMigration]')) {
                        $bloqueo = $nodo.GetAttribute('BlockingType')
                        if ($bloqueo -notin 'Hard','Soft' -and $nodo.GetAttribute('BlockMigration') -ne 'True') { continue }
                        $objeto = $nodo.SelectSingleNode("ancestor-or-self::*[local-name()='Program' or local-name()='DriverPackage' or local-name()='HardwareItem'][1]")
                        if (-not $objeto) { $objeto = $nodo.ParentNode }
                        $tipo = switch ($objeto.LocalName) {
                            'DriverPackage' { 'Controlador' }
                            'HardwareItem' { 'Compatibilidad de hardware' }
                            default { 'Compatibilidad' }
                        }
                        $detalle = ($objeto.Attributes | ForEach-Object { '{0}={1}' -f $_.Name, $_.Value }) -join ' · '
                        $peso = if ($bloqueo -eq 'Hard') { 95 } elseif ($nodo.GetAttribute('BlockMigration') -eq 'True') { 70 } else { 35 }
                        & $registrar -Tipo $tipo -Detalle "$bloqueo $detalle $($nodo.GetAttribute('Message'))" -Ruta $ruta -Fase 'DOWNLEVEL' -Peso $peso -Componente $detalle
                    }
                } elseif ($archivo.Name -like '*_APPRAISER_HumanReadable.xml') {
                    foreach ($marca in $doc.SelectNodes("//*[@Name='DT_ANY_FMC_BlockingApplication' and @Value='TRUE']")) {
                        $rutaApp = $marca.SelectSingleNode("ancestor::*[.//*[@Name='LowerCaseLongPathUnexpanded']][1]//*[@Name='LowerCaseLongPathUnexpanded']")
                        if ($rutaApp) {
                            $aplicacion = $rutaApp.GetAttribute('Value')
                            & $registrar -Tipo 'Aplicación bloqueante' -Detalle $aplicacion -Ruta $ruta -Fase 'DOWNLEVEL' -Peso 95 -Componente $aplicacion
                        }
                    }
                } else {
                    $entradas = $doc.SelectNodes("//*[local-name()='Error' or local-name()='Failure' or local-name()='FailedObject' or @ErrorCode or @Error or @Status='Failed' or @Result='Failed']")
                    foreach ($entrada in ($entradas | Select-Object -First 50)) {
                        $atributos = ($entrada.Attributes | ForEach-Object { '{0}={1}' -f $_.Name, $_.Value }) -join ' · '
                        $texto = $entrada.InnerText.Trim()
                        if ($texto.Length -gt 1000) { $texto = $texto.Substring(0,1000) + '…' }
                        $detalle = ("$atributos $texto").Trim()
                        if (-not $detalle) { continue }
                        $codigo = if ($detalle -match '(?i)\b0x([0-9a-f]{8})\b') { '0x' + $Matches[1].ToUpperInvariant() } else { '' }
                        $objeto = @('Path','File','Object','Key','Name' | ForEach-Object { $entrada.GetAttribute($_) } | Where-Object { $_ } | Select-Object -First 1)
                        & $registrar -Tipo 'Migración (XML)' -Detalle $detalle -Ruta $ruta -Codigo $codigo -Fase 'MIGRATE_DATA' -Peso 55 -Componente ($objeto -join '')
                    }
                }
                $fuentes.Add([pscustomobject]@{ Ruta = $ruta; Estado = $estadoXml })
            } catch {
                $fuentes.Add([pscustomobject]@{ Ruta = $ruta; Estado = "XML ilegible: $($_.Exception.Message)" })
            } finally { if ($lectorXml) { $lectorXml.Dispose() } }
            continue
        }

        $filas = @(if ($datosLog.ContainsKey($ruta)) { $datosLog[$ruta] } else {
            Read-LogPantherStreaming -RutaArchivo $ruta -MaxLineas 100 -Ultimas 800 -EvidenciaIntermedia 1000
        })
        $estado = if (@($filas | Where-Object NumLinea -eq 0).Count) { 'Inaccesible' }
                  elseif ($filas.Count -gt 1 -and $filas[-1].NumLinea -gt $filas.Count) { 'Extracto: inicio, final y líneas intermedias relevantes' }
                  else { 'Leído' }
        $fuentes.Add([pscustomobject]@{ Ruta = $ruta; Estado = $estado })
        $enReversion = $archivo.Directory.Name -eq 'Rollback'
        $faseIntento = ''
        $seccionInf = ''
        $horaInf = ''
        $esScanOnly = $false
        foreach ($fila in $filas) {
            $texto = $fila.Texto
            $hora = ''
            if ($texto -match $patronHora) {
                $hora = $Matches.hora -replace 'T',' '
                $fecha = [datetime]::MinValue
                if (-not [datetime]::TryParseExact($hora, 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$fecha)) { continue }
                if ($inicio -and ($fecha -lt $inicio -or $fecha -gt $fin.AddHours(2))) { continue }
            } elseif ($inicio -and $archivo.Name -eq 'CBS.log') { continue }
            if ($texto -match '^(?:<<<|>>>).*Section (?:end|start)') { $seccionInf = '' }
            if ($texto -match '^[>]{3}.*\.inf') { $seccionInf = $texto.Trim() }
            if ($archivo.Name -eq 'setupapi.dev.log' -and $texto -match '^>>>\s+Section start\s+(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2})') {
                $horaInf = $Matches[1] -replace '/', '-'
            }
            if ($archivo.Name -eq 'setupapi.dev.log' -and $inicio -and $horaInf) {
                if ($horaInf -lt $inicio.ToString('yyyy-MM-dd HH:mm:ss') -or $horaInf -gt $fin.AddHours(2).ToString('yyyy-MM-dd HH:mm:ss')) { continue }
                $hora = $horaInf
            }
            if ($texto -match '(?i)\b(DOWNLEVEL|SAFE_OS|FIRST_BOOT|SECOND_BOOT|PRE_OOBE|MIGRATE_DATA)\b') { $faseIntento = $Matches[1].ToUpperInvariant() }
            if ($hora -and $archivo.Name -eq 'setupact.log' -and $texto -match '(?i)\b(?:requesting|initiating|starting|triggering)\s+(?:a\s+)?reboot\b') {
                if (-not $momentoReinicio -or $fecha -gt $momentoReinicio) { $momentoReinicio = $fecha }
            }
            if ($texto -match '(?i)\b(initiating|starting|entering)\b.{0,30}\brollback\b') {
                $enReversion = $true
                continue
            }
            if ($texto -match '(?i)\bDownlevel\b.*(?:SetupHost|setup\.exe)|(?:SetupHost|setup\.exe).*\bDownlevel\b') { $modoInicio = 'Inicio desde Windows indicado por Setup' }
            if ($archivo.Name -eq 'setupact.log' -and $hora) {
                if (-not $contexto.ContainsKey($hora)) { $contexto[$hora] = [Collections.Generic.List[object]]::new() }
                if ($contexto[$hora].Count -lt 5) { $contexto[$hora].Add([pscustomobject]@{ Ruta = $ruta; Fila = $fila }) }
            }
            $codigo = ''
            $extendido = ''
            if ($texto -match '(?i)\b(0x[8C][0-9A-F]{7})\s*[-–,/ ]+\s*(0x[1-6][0-9A-F]{4})\b') {
                $codigo = '0x' + $Matches[1].Substring(2).ToUpperInvariant()
                $extendido = '0x' + $Matches[2].Substring(2).ToUpperInvariant()
            } elseif ($fila.CodigoError -match '(?i)^0x[8C][0-9A-F]{7}$') { $codigo = '0x' + $fila.CodigoError.Substring(2).ToUpperInvariant() }
            if ($texto -match '(?i)/compat\s+scanonly|\bScanOnly\b') { $esScanOnly = $true }
            $scan = $fila.CodigoError -eq '0xC1900210' -or
                (($fila.CodigoError -in '0xC1900204','0xC1900208','0xC1900200','0xC190020E') -and
                ($esScanOnly -or $texto -match 'compatibility scan'))
            if ($scan) {
                $resultadoScan = "$hora · $($fila.CodigoError)"
                if ($texto -match '(?i)[a-z]:\\[^"<>|\r\n]*?setup\.exe\b') { $resultadoScan += " · $($Matches[0])" }
            }
            if ($fila.NumLinea -eq 0 -or (-not $scan -and -not $codigo -and
                $texto -notmatch '(?i)^(?:\s*\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?[, ]*)?\s*(?:Error\b|\[ERROR\]|Fatal\b|!!!)')) { continue }
            $tipo = if ($scan) { 'Análisis de compatibilidad' } elseif ($enReversion) { 'Durante la reversión' }
                    elseif ($archivo.Name -eq 'setupapi.dev.log') { 'Controlador' } elseif ($texto -match '\bMIG\b|MIGRATE_DATA') { 'Migración' }
                    else { 'Error de instalación' }
            $peso = if ($enReversion) { 20 } elseif ($scan -and $codigo -eq '0xC1900210') { 10 }
                    elseif ($extendido -and $archivo.Name -eq 'setuperr.log') { 80 }
                    elseif ($extendido) { 75 } elseif ($archivo.Name -eq 'setuperr.log') { 65 } else { 45 }
            $fase = $faseIntento
            if ($extendido) {
                $fase = switch ($extendido[2]) { '1' {'DOWNLEVEL'} '2' {'SAFE_OS'} '3' {'FIRST_BOOT'} '4' {'SECOND_BOOT'} '5' {'UNINSTALL'} default {$fase} }
                $operacion = $operaciones[$extendido.Substring($extendido.Length - 2)]
                if ($operacion) { $fase += " / $operacion" }
            }
            $componente = $null
            if ($seccionInf) { $texto = "$seccionInf · $texto" }
            if ($tipo -eq 'Controlador' -and $texto -match '(?i)\b[\w.-]+\.inf\b') { $componente = $Matches[0] }
            if ($tipo -eq 'Migración' -and $texto -match '(?i)\b(?:[a-z]:\\|HK(?:LM|CU|U)\\|HKEY_[A-Z_]+\\)[^\r\n"<>|]+?(?=\s+0x|[";\]]|$)') {
                $componente = $Matches[0].Trim()
            }
            if ($archivo.Name -eq 'CBS.log' -and $texto -match '(?i)\b(?:Package_for_[\w.~%-]+|[\w.-]+\.manifest)\b') { $componente = $Matches[0] }
            & $registrar $tipo $texto $ruta $fila.NumLinea $hora $codigo $extendido $fase $peso $componente
        }
    }

    if ($fin) {
        foreach ($evento in $Eventos) {
            if ($evento.Hora -lt $inicio -or $evento.Hora -gt $fin.AddHours(2) -or $evento.Nivel -notin 'Error','Crítico') { continue }
            & $registrar 'Windows Update' $evento.MensajeCompleto 'WindowsUpdateClient/Operational' $evento.IDEvento ($evento.Hora.ToString('yyyy-MM-dd HH:mm:ss')) $evento.CodigoError '' '' 25
        }
    }
    if (-not $Carpeta -and $fin) {
        try {
            $centro = if ($momentoReinicio) { $momentoReinicio } else { $fin }
            $eventos = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1,2,3; StartTime = $centro.AddMinutes(-30); EndTime = $centro.AddMinutes(30) } -MaxEvents 150 -ErrorAction Stop
            $fuentes.Add([pscustomobject]@{ Ruta = 'Eventos System'; Estado = "Leído alrededor de $centro" })
            foreach ($evento in ($eventos | Where-Object ProviderName -match 'Disk|Ntfs|stor|WHEA|Kernel-Power|BugCheck|WER-SystemErrorReporting')) {
                & $registrar 'Evento de sistema' $evento.Message ("System / {0}" -f $evento.ProviderName) $evento.RecordId ($evento.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')) ([string]$evento.Id) '' '' 30
            }
        } catch { $fuentes.Add([pscustomobject]@{ Ruta = 'Eventos System'; Estado = [string]$_.CategoryInfo.Category }) }
    }

    $comprobaciones['Inicio de Setup'] = $modoInicio
    if ($resultadoScan) { $comprobaciones['Análisis de compatibilidad previo'] = $resultadoScan }
    $resultados = @($hallazgos | Group-Object -Property {
        if ($_.Codigo) { '{0}|{1}|{2}|{3}|{4}|{5}' -f $_.Tipo, $_.Codigo, $_.Extendido, $_.Fase, [IO.Path]::GetFileName($_.Archivo), $_.Componente }
        else { '{0}|{1}' -f $_.Tipo, $_.Detalle }
    } | ForEach-Object {
        $primero = $_.Group | Sort-Object Peso, Hora -Descending | Select-Object -First 1
        $relacionada = if ($primero.Archivo -like '*setuperr.log' -and $primero.Hora -and $contexto.ContainsKey($primero.Hora)) {
            ($contexto[$primero.Hora] | ForEach-Object { "$($_.Ruta):$($_.Fila.NumLinea) · $($_.Fila.Texto)" }) -join "`n"
        } else { '' }
        $primero | Add-Member -NotePropertyName NotaRelacionada -NotePropertyValue $relacionada
        $primero | Add-Member -NotePropertyName Apariciones -NotePropertyValue $_.Count
        $primero
    } | Sort-Object Peso, Hora -Descending | Select-Object -First 100)
    $conservar = if (@($hallazgos | Where-Object { $_.Codigo -eq '0xC1900204' -and $_.Tipo -in 'Error de instalación','Análisis de compatibilidad' -and $_.Peso -gt 20 }).Count) { 'Windows Setup rechazó la opción de migración solicitada (0xC1900204).' }
                 else { 'Pendiente de confirmación en Windows Setup.' }

    if (-not $Carpeta) { Get-ComprobacionesEquipo -Medio $Medio -Comprobaciones $comprobaciones }
    $nivel = if (@($resultados | Where-Object Peso -ge 95).Count) { 'Hallazgo explícito de Setup' }
             elseif (@($resultados | Where-Object Peso -ge 65).Count) { 'Causa probable' }
             else { 'Datos insuficientes para atribuir un bloqueo' }
    $informe = [ordered]@{
        Version = 1; Inicio = $inicio; Fin = $fin; Nivel = $nivel; Conservar = $conservar
        Comprobaciones = $comprobaciones; Fuentes = @($fuentes.ToArray()); Hallazgos = $resultados; Comparacion = @()
    }
    $ocultar = {
        param([string]$Texto)
        $Texto = $Texto -replace '(?i)([a-z]:\\Users\\)[^\\\r\n"<>|]+?(?=\\|["\r\n]|$)', '$1[oculto]'
        foreach ($identidad in @($env:USERNAME, $env:COMPUTERNAME)) {
            if ($identidad) { $Texto = $Texto -replace ('(?<![\w-])' + [regex]::Escape($identidad) + '(?![\w-])'), '[oculto]' }
        }
        $Texto
    }
    if ($Anonimizar) {
        foreach ($item in $informe.Hallazgos) {
            foreach ($clave in 'Detalle','Archivo','NotaRelacionada','Componente') { $item.$clave = & $ocultar $item.$clave }
        }
        foreach ($item in $informe.Fuentes) {
            $item.Ruta = & $ocultar $item.Ruta
            $item.Estado = & $ocultar $item.Estado
        }
        foreach ($clave in @($comprobaciones.Keys)) { $comprobaciones[$clave] = & $ocultar $comprobaciones[$clave] }
    }
    if ($InformeAnterior) {
        try {
            $previo = Get-Content -LiteralPath $InformeAnterior -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($previo.Version -ne 1) { throw 'Formato de informe no admitido.' }
            $claveHallazgo = {
                $detalle = if (-not $_.Codigo) { $_.Detalle }
                           elseif ($_.PSObject.Properties['Componente'] -and $_.Componente) { "$($_.Fase) | $($_.Componente)" }
                           else { $_.Fase }
                $clave = "$($_.Tipo) | $($_.Codigo) | $($_.Extendido) | $detalle"
                if ($Anonimizar) { & $ocultar $clave } else { $clave }
            }
            $anterior = @($previo.Hallazgos | Where-Object Peso -ge 65 | ForEach-Object $claveHallazgo | Select-Object -Unique)
            $actual = @($resultados | Where-Object Peso -ge 65 | ForEach-Object $claveHallazgo | Select-Object -Unique)
            $informe.Comparacion = @(
                foreach ($item in $anterior) { if ($item -notin $actual) { "Sin coincidencia en la evidencia actual: $item" } }
                foreach ($item in $actual) { if ($item -notin $anterior) { "Hallazgo nuevo: $item" } }
            )
        } catch {
            $mensaje = "No se pudo comparar el informe: $($_.Exception.Message)"
            $informe.Comparacion = @(if ($Anonimizar) { & $ocultar $mensaje } else { $mensaje })
        }
    }
    [pscustomobject]$informe
}

function Format-EvidenciaActualizacion {
    param($Evidencia)
    if (-not $Evidencia) { return }
    'EVIDENCIA DE WINDOWS SETUP'
    $Evidencia.Nivel
    "Conservar archivos y aplicaciones: $($Evidencia.Conservar)"
    if ($Evidencia.Fin) { "Ventana del intento: $($Evidencia.Inicio) a $($Evidencia.Fin)" }
    foreach ($clave in $Evidencia.Comprobaciones.Keys) { "${clave}: $($Evidencia.Comprobaciones[$clave])" }
    ''
    'HALLAZGOS'
    foreach ($hallazgo in $Evidencia.Hallazgos) {
        "[$($hallazgo.Tipo)] $($hallazgo.Codigo) $($hallazgo.Extendido) $($hallazgo.Fase) · $($hallazgo.Apariciones) apariciones"
        "  $($hallazgo.Hora) $($hallazgo.Archivo):$($hallazgo.Linea)"
        if ($hallazgo.Componente) { "  Componente: $($hallazgo.Componente)" }
        "  $($hallazgo.Detalle)"
        if ($hallazgo.NotaRelacionada) { "  Contexto: $($hallazgo.NotaRelacionada)" }
    }
    if ($Evidencia.Comparacion.Count) {
        ''
        'COMPARACIÓN'
        $Evidencia.Comparacion
    }
    ''
    'COBERTURA'
    foreach ($fuente in $Evidencia.Fuentes) { "$($fuente.Estado) · $($fuente.Ruta)" }
}

function ConvertTo-JsonTexto {
    param($Valor)
    if ($null -eq $Valor) { return 'null' }
    $s = ([string]$Valor).Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t').Replace('<', '\u003c')
    $s = $s.Replace([string][char]0x2028, '\u2028').Replace([string][char]0x2029, '\u2029')
    if ($s -match '[\x00-\x1f]') {
        $s = [regex]::Replace($s, '[\x00-\x1f]', { param($m) '\u{0:x4}' -f [int][char]$m.Value.Chars(0) })
    }
    '"' + $s + '"'
}

function New-ReporteHtml {
    param(
        [string]$RutaDestino,
        [datetime]$Fecha,
        $InfoLog,
        [string[]]$ArchivosTxt = @(),
        $Evidencia,
        [switch]$OcultarRutaDestino
    )

    $canon = @{}
    $normalizar = {
        param([string]$c)
        if (-not $c) { return '' }
        if (-not $canon.ContainsKey($c)) {
            $v = ConvertTo-ValorCodigo $c
            $canon[$c] = if ($null -ne $v) { '0x{0:X8}' -f $v } else { $c.ToUpper() }
        }
        $canon[$c]
    }
    $conteoEv = @{}; $conteoLog = @{}

    # Eventos: [hora, id, nivel, proveedor, codigo, mensaje]
    $bEv = [System.Text.StringBuilder]::new(); $sep = ''
    foreach ($ev in $script:DatosEventos) {
        $c = & $normalizar ([string]$ev.CodigoError)
        if ($c) { $conteoEv[$c] = 1 + [int]$conteoEv[$c] }
        $msg = [string]$ev.MensajeCompleto
        [void]$bEv.Append($sep).Append('[').Append((ConvertTo-JsonTexto $ev.HoraStr)).Append(',').Append([int]$ev.IDEvento).Append(',')
        [void]$bEv.Append((ConvertTo-JsonTexto $ev.Nivel)).Append(',').Append((ConvertTo-JsonTexto $ev.Proveedor)).Append(',')
        [void]$bEv.Append((ConvertTo-JsonTexto $c)).Append(',').Append((ConvertTo-JsonTexto $msg)).Append(']')
        $sep = ','
    }

    # Líneas de log: [indiceArchivo, nLinea, severidad, codigo, texto]
    $grupos = @(
        @{ N = 'setuperr.log'; L = $InfoLog.LineasSetupErr }
        @{ N = 'setupact.log'; L = $InfoLog.LineasSetupAct }
        foreach ($archivo in ($InfoLog.LineasRollback | Group-Object -Property Archivo | Sort-Object Name)) {
            @{ N = if ($archivo.Name) { 'Rollback/' + $archivo.Name } else { 'Rollback' }; L = $archivo.Group }
        }
    )
    $bLog = [System.Text.StringBuilder]::new(); $sep = ''
    $nombresLog = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $grupos.Count; $i++) {
        $nombresLog.Add((ConvertTo-JsonTexto $grupos[$i].N))
        foreach ($l in $grupos[$i].L) {
            $c = & $normalizar ([string]$l.CodigoError)
            if ($c) { $conteoLog[$c] = 1 + [int]$conteoLog[$c] }
            $t = [string]$l.Texto
            [void]$bLog.Append($sep).Append('[').Append($i).Append(',').Append([int]$l.NumLinea).Append(',').Append((ConvertTo-JsonTexto $l.Severidad)).Append(',')
            [void]$bLog.Append((ConvertTo-JsonTexto $c)).Append(',').Append((ConvertTo-JsonTexto $t)).Append(']')
            $sep = ','
        }
    }

    # Códigos: [codigo, nombre, motivo, conocido, nEventos, nLogs]
    $todos = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($k in $conteoEv.Keys)  { [void]$todos.Add($k) }
    foreach ($k in $conteoLog.Keys) { [void]$todos.Add($k) }
    $diag = $script:DiagnosticoActual
    if ($diag) {
        foreach ($m in [regex]::Matches(([string]$diag.CodigosDetectados + ' ' + [string]$diag.CodigoError), '\b0x[0-9A-Fa-f]{4,8}\b', 'IgnoreCase')) {
            [void]$todos.Add((& $normalizar $m.Value))
        }
    }
    $numDetectados = $todos.Count
    foreach ($k in $script:CATALOGO_CODIGOS.Keys) { [void]$todos.Add((& $normalizar $k)) }
    $filasCod = foreach ($c in $todos) {
        $ctx = Get-ContextoCodigoError $c
        [pscustomobject]@{ C = $c; Ctx = $ctx; E = [int]$conteoEv[$c]; L = [int]$conteoLog[$c] }
    }
    $bCod = [System.Text.StringBuilder]::new(); $sep = ''
    foreach ($f in ($filasCod | Sort-Object { $_.E + $_.L } -Descending)) {
        [void]$bCod.Append($sep).Append('[').Append((ConvertTo-JsonTexto $f.C)).Append(',').Append((ConvertTo-JsonTexto $f.Ctx.Nombre)).Append(',')
        [void]$bCod.Append((ConvertTo-JsonTexto $f.Ctx.Motivo)).Append(',').Append($(if ($f.Ctx.Conocido) { 1 } else { 0 })).Append(',').Append($f.E).Append(',').Append($f.L).Append(']')
        $sep = ','
    }

    # Diagnóstico y categorías
    $jDiag = 'null'; $bCat = [System.Text.StringBuilder]::new(); $sep = ''
    if ($diag) {
        $jDiag = '{"causa":' + (ConvertTo-JsonTexto $diag.CausaPrincipal) + ',"desc":' + (ConvertTo-JsonTexto $diag.Descripcion) +
                 ',"codigo":' + (ConvertTo-JsonTexto $diag.CodigoError) + ',"conf":' + (ConvertTo-JsonTexto $diag.NivelConfianza) +
                 ',"pct":' + [int]$diag.PorcentajeConf + ',"fecha":' + (ConvertTo-JsonTexto $diag.FechaAnalisis.ToString('dd/MM/yyyy HH:mm:ss')) + '}'
        if ($diag.CategoriasDetectadas) {
            foreach ($cat in ($diag.CategoriasDetectadas.GetEnumerator() | Sort-Object Value -Descending)) {
                [void]$bCat.Append($sep).Append('[').Append((ConvertTo-JsonTexto $cat.Key)).Append(',').Append([int]$cat.Value).Append(']')
                $sep = ','
            }
        }
    }

    $bArch = ($ArchivosTxt | ForEach-Object { ConvertTo-JsonTexto $_ }) -join ','
    $rutaPanther = if ($InfoLog.RutaPanther) { [string]$InfoLog.RutaPanther } else { '' }
    $rutaRollback = if ($InfoLog -is [System.Collections.IDictionary]) {
        [string]$InfoLog['RutaRollback']
    } elseif ($InfoLog.PSObject.Properties['RutaRollback']) {
        [string]$InfoLog.RutaRollback
    } else { '' }
    $rutaVisible = if ($OcultarRutaDestino) { '[oculto]' } else { $RutaDestino }
    $meta = '{"app":' + (ConvertTo-JsonTexto $script:NOMBRE_APP) + ',"version":' + (ConvertTo-JsonTexto $script:VERSION_APP) +
            ',"motor":' + (ConvertTo-JsonTexto ($script:MotorPS + $(if ($script:EsFallback51) { ' (fallback 5.1)' } else { '' }))) +
            ',"fecha":' + (ConvertTo-JsonTexto $Fecha.ToString('dd/MM/yyyy HH:mm:ss')) + ',"ruta":' + (ConvertTo-JsonTexto $rutaVisible) +
            ',"rollback":' + (ConvertTo-JsonTexto $rutaRollback) + ',"panther":' + (ConvertTo-JsonTexto $rutaPanther) + ',"fallback":' + $(if ($InfoLog.EsFallback) { 'true' } else { 'false' }) + '}'

    $evidenciaJson = if ($Evidencia) { ConvertTo-JsonTexto ($Evidencia | ConvertTo-Json -Depth 10 -Compress) } else { 'null' }
    $json = '{"meta":' + $meta + ',"evidencia":' + $evidenciaJson + ',"diag":' + $jDiag + ',"cats":[' + $bCat.ToString() + '],"archivos":[' + $bArch + '],"logFiles":[' + ($nombresLog -join ',') +
            '],"detectados":' + $numDetectados + ',"codigos":[' + $bCod.ToString() + '],"eventos":[' + $bEv.ToString() + '],"logs":[' + $bLog.ToString() + ']}'

    $plantilla = @'
<!DOCTYPE html>
<html lang="es"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>__TITULO__</title>
<style>
.evidencia{overflow-wrap:anywhere}.evidencia details{border-top:1px solid var(--bd);padding:10px 0}
.evidencia details p{white-space:pre-wrap;margin:6px 0}.evidencia summary{cursor:pointer;font-weight:600}
:root{--bg:#f3f4f6;--card:#fff;--tx:#1f2937;--mut:#6b7280;--bd:#e5e7eb;--ac:#2563eb;--hd:#111827;--row:#f9fafb}
@media(prefers-color-scheme:dark){:root{--bg:#11111b;--card:#1e1e2e;--tx:#cdd6f4;--mut:#9399b2;--bd:#313244;--ac:#89b4fa;--hd:#181825;--row:#252536}}
*{box-sizing:border-box}body{margin:0;font:14px/1.45 Segoe UI,system-ui,sans-serif;background:var(--bg);color:var(--tx)}
header{background:var(--hd);color:#fff;padding:16px 24px}header h1{margin:0;font-size:20px}header p{margin:4px 0 0;color:#cbd5e1;font-size:12px}
nav{display:flex;gap:4px;padding:0 24px;background:var(--hd);position:sticky;top:0;z-index:5;flex-wrap:wrap}
nav button{background:none;border:0;color:#cbd5e1;padding:10px 16px;cursor:pointer;font:inherit;border-bottom:3px solid transparent}
nav button.on{color:#fff;border-color:var(--ac)}nav button:hover{color:#fff}
main{padding:20px 24px;max-width:1500px;margin:auto}section{display:none}section.on{display:block}
.card{background:var(--card);border:1px solid var(--bd);border-radius:10px;padding:16px;margin-bottom:16px}
.card h2{margin:0 0 12px;font-size:15px}.grid{display:grid;gap:16px}.g4{grid-template-columns:repeat(auto-fit,minmax(min(100%,200px),1fr))}.g2{grid-template-columns:repeat(auto-fit,minmax(min(100%,380px),1fr))}
.kpi .v{font-size:30px;font-weight:700}.kpi .t{color:var(--mut);font-size:11px;letter-spacing:.05em;text-transform:uppercase}.kpi .s{color:var(--mut);font-size:12px}
.kpi.clic{cursor:pointer}.kpi.clic:hover{border-color:var(--ac)}
.banner{border-left:6px solid #e11d48}.banner h2{font-size:20px;margin:0 0 6px}.mut{color:var(--mut)}
.barra{display:flex;align-items:center;gap:8px;margin:5px 0;font-size:12px}.barra .n{width:170px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.barra .b{flex:1;background:var(--row);border-radius:4px;height:16px;overflow:hidden}.barra .b i{display:block;height:100%;background:var(--ac)}
.barra .x{width:44px;text-align:right}.barra.clic{cursor:pointer}.barra.clic:hover .n{color:var(--ac)}
.apilada{display:flex;height:20px;border-radius:4px;overflow:hidden;background:var(--row)}.apilada i{display:block;height:100%}
.leyenda{display:flex;flex-wrap:wrap;gap:10px;font-size:12px;margin:6px 0 12px}.leyenda b{display:inline-block;width:10px;height:10px;border-radius:2px;margin-right:4px}
.cols{display:flex;align-items:flex-end;gap:2px;height:120px;border-bottom:1px solid var(--bd)}.cols i{flex:1;background:var(--ac);min-width:2px;border-radius:2px 2px 0 0}
.cols i.err{background:#f97316}.ejes{display:flex;justify-content:space-between;font-size:11px;color:var(--mut)}
.filtros{display:flex;gap:8px;flex-wrap:wrap;margin-bottom:12px;align-items:center}
input,select{background:var(--card);color:var(--tx);border:1px solid var(--bd);border-radius:6px;padding:6px 8px;font:inherit}input[type=search]{min-width:260px}
button.btn{background:var(--ac);color:#fff;border:0;border-radius:6px;padding:7px 12px;cursor:pointer;font:inherit}button.btn.sec{background:var(--row);color:var(--tx);border:1px solid var(--bd)}
table{width:100%;border-collapse:collapse;font-size:12.5px}th{text-align:left;color:var(--mut);font-weight:600;padding:6px 8px;border-bottom:2px solid var(--bd);position:sticky;top:42px;background:var(--card)}
td{padding:5px 8px;border-bottom:1px solid var(--bd);vertical-align:top}tr:nth-child(even) td{background:var(--row)}
td.msg{max-width:760px}button.msg-toggle{display:block;width:100%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;text-align:left;background:none;border:0;padding:0;color:inherit;font:inherit;cursor:pointer}button.msg-toggle.open{white-space:pre-wrap;word-break:break-word}button.msg-toggle:focus-visible{outline:2px solid var(--ac);outline-offset:2px}
.tabla{overflow-x:auto}.tabla table{min-width:560px}.tabla th{position:static}#orig{overflow-wrap:anywhere}td.mono{font-family:Consolas,monospace;white-space:pre-wrap;overflow-wrap:anywhere}
.badge{color:#fff;border-radius:10px;padding:1px 8px;font-size:11px;white-space:nowrap}
.chip{background:var(--row);border:1px solid var(--bd);border-radius:4px;padding:0 6px;font-family:Consolas,monospace;color:var(--ac);text-decoration:none;white-space:nowrap}
a{color:var(--ac)}.cnt{color:var(--mut);font-size:12px;margin-left:auto}
.mas{text-align:center;margin:12px}.vacio{color:var(--mut);padding:16px;text-align:center}
@media print{body{background:#fff;color:#111;--card:#fff;--row:#fff;--mut:#444;--bd:#ccc;--ac:#174ea6}nav,.filtros,.mas{display:none}.tabla{overflow:visible}.tabla table{min-width:0}th{position:static}thead{display:table-header-group}tr{break-inside:avoid}header p{color:#444}section{display:block!important}header{background:none;color:#000}button.msg-toggle{white-space:pre-wrap;word-break:break-word}}
</style></head><body>
<header><h1 id="tit"></h1><p id="sub"></p></header>
<nav id="nav"></nav>
<main>
<section id="s-resumen"></section>
<section id="s-eventos"><div class="card">
<div class="filtros"><input id="evq" type="search" placeholder="Buscar en eventos...">
<select id="evn"><option value="">Nivel: todos</option></select><select id="evc"><option value="">Código: todos</option></select>
<select id="evid"><option value="">ID evento: todos</option></select>
<button class="btn sec" id="evx">Limpiar</button><button class="btn" id="evcsv">Descargar CSV</button><span class="cnt" id="evcount"></span></div>
<div class="tabla"><table><thead><tr><th>Hora</th><th>ID</th><th>Nivel</th><th>Código</th><th>Mensaje (activar para expandir)</th></tr></thead><tbody id="evb"></tbody></table></div>
<div class="mas"><button class="btn sec" id="evmas">Mostrar más</button></div></div></section>
<section id="s-logs"><div class="card">
<div class="filtros"><input id="lq" type="search" placeholder="Buscar en logs...">
<select id="lf"><option value="">Archivo: todos</option></select><select id="ls"><option value="">Severidad: todas</option></select>
<select id="lc"><option value="">Código: todos</option></select>
<button class="btn sec" id="lx">Limpiar</button><button class="btn" id="lcsv">Descargar CSV</button><span class="cnt" id="lcount"></span></div>
<div class="tabla"><table><thead><tr><th>Archivo</th><th>Línea</th><th>Severidad</th><th>Código</th><th>Texto</th></tr></thead><tbody id="lb"></tbody></table></div>
<div class="mas"><button class="btn sec" id="lmas">Mostrar más</button></div></div></section>
<section id="s-codigos"><div class="card">
<div class="filtros"><input id="cq" type="search" placeholder="Buscar código, nombre o motivo..."><label><input type="checkbox" id="csolo"> Solo códigos presentes en los logs/eventos</label><button class="btn sec" id="cx">Limpiar</button><span class="cnt" id="ccount"></span></div>
<div class="tabla"><table><thead><tr><th>Código</th><th>Nombre</th><th>Motivo / contexto</th><th>Eventos</th><th>Logs</th><th>Más info</th></tr></thead><tbody id="cb"></tbody></table></div></div></section>
<section id="s-archivos"><div class="card"><h2>Archivos del reporte</h2><ul id="arch"></ul><h2>Origen de los datos</h2><ul id="orig"></ul><p>Límite por archivo: primeras 5.000 líneas de setuperr.log, 10.000 de setupact.log y 3.000 de cada log de Rollback.</p></div></section>
</main>
<script type="application/json" id="datos">__DATOS__</script>
<script>
(function(){
var D=JSON.parse(document.getElementById('datos').textContent),ev=D.eventos,lg=D.logs,cods={};
D.codigos.forEach(function(c){cods[c[0]]=c;});
var SEV=['Crítico','Error','Advertencia','Información','Detallado'];
var COL={'Crítico':'#be123c','Error':'#9a3412','Advertencia':'#854d0e','Información':'#1d4ed8','Detallado':'#475569'};
function $(i){return document.getElementById(i);}
function el(t,c,x){var e=document.createElement(t);if(c)e.className=c;if(x!=null)e.textContent=x;return e;}
function cuenta(a,i){var o={};a.forEach(function(r){o[r[i]]=(o[r[i]]||0)+1;});return o;}
function opciones(id,vals){var s=$(id);vals.forEach(function(v){var o=el('option',null,v);o.value=v;s.appendChild(o);});}
function badge(n){var s=el('span','badge',n);s.style.background=COL[n]||'#475569';return s;}
function chip(c){if(!c)return document.createTextNode('');var a=el('a','chip',c);a.href='#';if(cods[c])a.title=cods[c][1];a.onclick=function(e){e.preventDefault();irCodigo(c);};return a;}
function barras(cont,items){var max=1;items.forEach(function(i){if(i[1]>max)max=i[1];});
 items.forEach(function(i){var d=el('div','barra'+(i[3]?' clic':''));d.appendChild(el('span','n',i[0])).title=i[0];var b=el('span','b'),f=el('i');f.style.width=(100*i[1]/max)+'%';if(i[2])f.style.background=i[2];b.appendChild(f);d.appendChild(b);d.appendChild(el('span','x',i[1]));if(i[3])d.onclick=i[3];cont.appendChild(d);});
 if(!items.length)cont.appendChild(el('div','vacio','Sin datos'));}
function apilada(cont,titulo,cu){var t=0;SEV.forEach(function(s){t+=cu[s]||0;});cont.appendChild(el('div','mut',titulo+' ('+t+')'));var a=el('div','apilada');
 SEV.forEach(function(s){if(cu[s]){var i=el('i');i.style.width=(100*cu[s]/t)+'%';i.style.background=COL[s];i.title=s+': '+cu[s];a.appendChild(i);}});cont.appendChild(a);}
function csv(nombre,cab,filas){var q=function(v){return '"'+String(v).replace(/"/g,'""')+'"';};
 var s='\ufeff'+cab.map(q).join(',')+'\r\n'+filas.map(function(r){return r.map(q).join(',');}).join('\r\n');
 var a=document.createElement('a');a.href=URL.createObjectURL(new Blob([s],{type:'text/csv;charset=utf-8'}));a.download=nombre;a.click();}

var tabs=[['resumen','Resumen'],['eventos','Eventos ('+ev.length+')'],['logs','Logs ('+lg.length+')'],['codigos','Códigos ('+D.codigos.length+')'],['archivos','Archivos']];
function irA(t){tabs.forEach(function(x){$('s-'+x[0]).className=x[0]===t?'on':'';});[].forEach.call($('nav').children,function(b){b.className=b.dataset.t===t?'on':'';});window.scrollTo(0,0);}
tabs.forEach(function(x){var b=el('button',null,x[1]);b.dataset.t=x[0];b.onclick=function(){irA(x[0]);};$('nav').appendChild(b);});
$('tit').textContent=D.meta.app+' — Informe unificado de diagnóstico';
$('sub').textContent='Generado: '+D.meta.fecha+'  |  Motor: '+D.meta.motor+'  |  v'+D.meta.version+'  |  '+D.meta.ruta;
document.title=$('tit').textContent;

var cEv=cuenta(ev,2),cLg=cuenta(lg,2);
var errEv=(cEv['Error']||0)+(cEv['Crítico']||0),errLg=(cLg['Error']||0)+(cLg['Crítico']||0);

function irCodigo(c){$('cq').value=c;$('csolo').checked=false;irA('codigos');pintaCod();}
function verEv(c){limpiaEv();$('evc').value=c;irA('eventos');pintaEv(true);}
function verLog(c){limpiaLg();$('lc').value=c;irA('logs');pintaLg(true);}

function resumen(){var r=$('s-resumen'),d=D.diag,c;
 if(D.evidencia){
  var evidencia=JSON.parse(D.evidencia), panel=el('div','card evidencia');
  panel.appendChild(el('h2',null,'Evidencia de Windows Setup'));
  panel.appendChild(el('p',null,evidencia.Nivel));
  panel.appendChild(el('p',null,'Conservar archivos y aplicaciones: '+evidencia.Conservar));
  if(evidencia.Fin)panel.appendChild(el('p','mut','Ventana del intento: '+evidencia.Inicio+' — '+evidencia.Fin));
  var comprobaciones=el('ul');Object.keys(evidencia.Comprobaciones).forEach(function(k){comprobaciones.appendChild(el('li',null,k+': '+evidencia.Comprobaciones[k]));});panel.appendChild(comprobaciones);
  evidencia.Hallazgos.forEach(function(h,i){
   var ficha=el('details'),titulo=[h.Tipo,h.Codigo,h.Extendido,h.Fase].filter(Boolean).join(' · ');
   ficha.id='hallazgo-'+(i+1);ficha.open=i===0;
   ficha.appendChild(el('summary',null,titulo+' ('+h.Apariciones+')'));
   var ref=el('a',null,'Enlace a este extracto');ref.href='#'+ficha.id;ficha.appendChild(ref);
   ficha.appendChild(el('p','mut',[h.Hora,h.Archivo,h.Linea||''].filter(Boolean).join(' · ')));
   if(h.Componente)ficha.appendChild(el('p',null,'Componente: '+h.Componente));
   ficha.appendChild(el('p',null,h.Detalle));if(h.NotaRelacionada)ficha.appendChild(el('p',null,h.NotaRelacionada));
   panel.appendChild(ficha);
  });
  var cobertura=el('details');cobertura.appendChild(el('summary',null,'Cobertura y comparación'));
  evidencia.Fuentes.forEach(function(f){cobertura.appendChild(el('p',null,f.Estado+' · '+f.Ruta));});
  evidencia.Comparacion.forEach(function(x){cobertura.appendChild(el('p',null,x));});panel.appendChild(cobertura);
  r.appendChild(panel);
  if(!d&&!ev.length&&!lg.length)return;
 }
 c=el('div','card banner');
 if(d){c.appendChild(el('h2',null,d.causa));c.appendChild(el('p',null,d.desc));
  var p=el('p','mut','Código principal: '+d.codigo+'  |  Análisis: '+d.fecha);c.appendChild(p);}
 else{c.appendChild(el('h2',null,'Sin diagnóstico'));c.appendChild(el('p','mut','Ejecute el ciclo automático completo para obtener un diagnóstico.'));}
 r.appendChild(c);
 var g=el('div','grid g4');
 [['Eventos WU',ev.length,'WindowsUpdateClient/Operational','eventos'],['Eventos error/crítico',errEv,'de '+ev.length+' eventos','eventos'],
  ['Líneas de log con error',errLg,'de '+lg.length+' líneas analizadas','logs'],['Códigos distintos',D.detectados,'detectados','codigos']].forEach(function(k){
  var d2=el('div','card kpi clic');d2.appendChild(el('div','t',k[0]));d2.appendChild(el('div','v',k[1]));d2.appendChild(el('div','s',k[2]));d2.onclick=function(){irA(k[3]);};g.appendChild(d2);});
 r.appendChild(g);
 var g2=el('div','grid g2');
 var a=el('div','card');a.appendChild(el('h2',null,'Puntuación por categoría de causa'));barras(a,D.cats.map(function(x){return [x[0],x[1]];}));g2.appendChild(a);
 a=el('div','card');a.appendChild(el('h2',null,'Severidad'));
 var lg2=el('div','leyenda');SEV.forEach(function(s){var l=el('span');var b=el('b');b.style.background=COL[s];l.appendChild(b);l.appendChild(document.createTextNode(s));lg2.appendChild(l);});a.appendChild(lg2);
 apilada(a,'Eventos',cEv);a.appendChild(el('div',null,' '));apilada(a,'Líneas de log',cLg);g2.appendChild(a);
 a=el('div','card');a.appendChild(el('h2',null,'Eventos en el tiempo (naranja = error/crítico)'));
 var dia=ev.length&&(function(){var h={};ev.forEach(function(e){h[e[0].substr(0,13)]=1;});return Object.keys(h).length>60;})();
 var cubos={};ev.forEach(function(e){var k=e[0].substr(6,4)+e[0].substr(3,2)+e[0].substr(0,2)+(dia?'':e[0].substr(11,2));var o=cubos[k]||(cubos[k]={n:0,e:0,t:dia?e[0].substr(0,10):e[0].substr(0,13)+'h'});o.n++;if(e[2]==='Error'||e[2]==='Crítico')o.e++;});
 var ks=Object.keys(cubos).sort(),mx=1;ks.forEach(function(k){if(cubos[k].n>mx)mx=cubos[k].n;});
 var cl=el('div','cols');ks.forEach(function(k){var o=cubos[k],i=el('i',o.e?'err':'');i.style.height=(100*o.n/mx)+'%';i.title=o.t+': '+o.n+' eventos ('+o.e+' error/crítico)';cl.appendChild(i);});
 a.appendChild(ks.length?cl:el('div','vacio','Sin eventos'));if(ks.length){var ej=el('div','ejes');ej.appendChild(el('span',null,cubos[ks[0]].t));ej.appendChild(el('span',null,cubos[ks[ks.length-1]].t));a.appendChild(ej);}g2.appendChild(a);
 a=el('div','card');a.appendChild(el('h2',null,'Códigos más frecuentes (clic para ver contexto)'));
 var top=D.codigos.filter(function(x){return x[4]+x[5]>0;}).slice(0,10);barras(a,top.map(function(x){return [x[0]+' · '+x[1],x[4]+x[5],null,function(){irCodigo(x[0]);}];}));g2.appendChild(a);
 r.appendChild(g2);
 a=el('div','card');a.appendChild(el('h2',null,'Qué significan los códigos principales'));
 top.slice(0,6).forEach(function(x){var p=el('p');p.appendChild(chip(x[0]));p.appendChild(document.createTextNode(' '));p.appendChild(el('b',null,x[1]));p.appendChild(el('br'));p.appendChild(el('span','mut',x[2]));a.appendChild(p);});
 if(!top.length)a.appendChild(el('div','vacio','No se detectaron códigos de error.'));r.appendChild(a);}

var evN=300,lgN=300,imprimiendo=false;
function filtEv(){var q=$('evq').value.toLowerCase(),n=$('evn').value,c=$('evc').value,i=$('evid').value;
 return ev.filter(function(r){return(!n||r[2]===n)&&(!c||r[4]===c)&&(!i||String(r[1])===i)&&(!q||(r[5]+' '+r[3]+' '+r[4]).toLowerCase().indexOf(q)>-1);});}
function pintaEv(reset){if(reset)evN=300;var f=filtEv(),tb=$('evb');tb.innerHTML='';
 f.slice(0,imprimiendo?f.length:evN).forEach(function(r){var tr=el('tr');tr.appendChild(el('td',null,r[0]));tr.appendChild(el('td',null,r[1]));var t=el('td');t.appendChild(badge(r[2]));tr.appendChild(t);
  t=el('td');t.appendChild(chip(r[4]));tr.appendChild(t);t=el('td','msg');var b=el('button','msg-toggle',r[5]);b.type='button';b.setAttribute('aria-expanded','false');b.onclick=function(){var abierto=b.classList.toggle('open');b.setAttribute('aria-expanded',String(abierto));};t.appendChild(b);tr.appendChild(t);tb.appendChild(tr);});
 $('evcount').textContent=f.length+' de '+ev.length;$('evmas').parentNode.style.display=f.length>evN?'':'none';return f;}
function limpiaEv(){$('evq').value='';$('evn').value='';$('evc').value='';$('evid').value='';}
function filtLg(){var q=$('lq').value.toLowerCase(),f=$('lf').value,s=$('ls').value,c=$('lc').value;
 return lg.filter(function(r){return(f===''||String(r[0])===f)&&(!s||r[2]===s)&&(!c||r[3]===c)&&(!q||r[4].toLowerCase().indexOf(q)>-1);});}
function pintaLg(reset){if(reset)lgN=300;var f=filtLg(),tb=$('lb');tb.innerHTML='';
 f.slice(0,imprimiendo?f.length:lgN).forEach(function(r){var tr=el('tr');tr.appendChild(el('td',null,D.logFiles[r[0]]));tr.appendChild(el('td',null,r[1]));var t=el('td');t.appendChild(badge(r[2]));tr.appendChild(t);
  t=el('td');t.appendChild(chip(r[3]));tr.appendChild(t);tr.appendChild(el('td','mono',r[4]));tb.appendChild(tr);});
 $('lcount').textContent=f.length+' de '+lg.length;$('lmas').parentNode.style.display=f.length>lgN?'':'none';return f;}
function limpiaLg(){$('lq').value='';$('lf').value='';$('ls').value='';$('lc').value='';}
function pintaCod(){var q=$('cq').value.toLowerCase(),solo=$('csolo').checked,tb=$('cb');tb.innerHTML='';var n=0;
 D.codigos.forEach(function(x){if(solo&&x[4]+x[5]===0)return;if(q&&(x[0]+' '+x[1]+' '+x[2]).toLowerCase().indexOf(q)<0)return;n++;
  var tr=el('tr'),t=el('td');t.appendChild(el('span','chip',x[0]));tr.appendChild(t);t=el('td');t.appendChild(el('b',null,x[1]));if(!x[3])t.appendChild(el('div','mut','sin descripción'));tr.appendChild(t);
  tr.appendChild(el('td',null,x[2]));t=el('td');if(x[4]){var a=el('a',null,x[4]);a.href='#';a.onclick=function(e){e.preventDefault();verEv(x[0]);};t.appendChild(a);}else t.textContent='0';tr.appendChild(t);
  t=el('td');if(x[5]){var b=el('a',null,x[5]);b.href='#';b.onclick=function(e){e.preventDefault();verLog(x[0]);};t.appendChild(b);}else t.textContent='0';tr.appendChild(t);
  t=el('td');var m=el('a',null,'Microsoft Learn');m.href='https://learn.microsoft.com/search/?terms='+encodeURIComponent(x[0]);m.target='_blank';m.rel='noopener';t.appendChild(m);tr.appendChild(t);tb.appendChild(tr);});
 $('ccount').textContent=n+' de '+D.codigos.length;}

opciones('evn',SEV.filter(function(s){return cEv[s];}));
opciones('evc',D.codigos.filter(function(x){return x[4];}).map(function(x){return x[0];}));
var ids={};ev.forEach(function(e){ids[e[1]]=1;});opciones('evid',Object.keys(ids).sort(function(a,b){return a-b;}));
D.logFiles.forEach(function(n,i){var o=el('option',null,n);o.value=String(i);$('lf').appendChild(o);});
opciones('ls',SEV.filter(function(s){return cLg[s];}));
opciones('lc',D.codigos.filter(function(x){return x[5];}).map(function(x){return x[0];}));
['evq','evn','evc','evid'].forEach(function(i){$(i).addEventListener(i==='evq'?'input':'change',function(){pintaEv(true);});});
['lq','lf','ls','lc'].forEach(function(i){$(i).addEventListener(i==='lq'?'input':'change',function(){pintaLg(true);});});
$('cq').addEventListener('input',pintaCod);$('csolo').addEventListener('change',pintaCod);$('cx').onclick=function(){$('cq').value='';$('csolo').checked=false;pintaCod();};
$('evx').onclick=function(){limpiaEv();pintaEv(true);};$('lx').onclick=function(){limpiaLg();pintaLg(true);};
$('evmas').onclick=function(){evN+=500;pintaEv();};$('lmas').onclick=function(){lgN+=500;pintaLg();};
window.addEventListener('beforeprint',function(){imprimiendo=true;pintaEv();pintaLg();});
window.addEventListener('afterprint',function(){imprimiendo=false;pintaEv();pintaLg();});
$('evcsv').onclick=function(){csv('eventos.csv',['Hora','ID','Nivel','Proveedor','Codigo','Mensaje'],filtEv().map(function(r){return [r[0],r[1],r[2],r[3],r[4],r[5]];}));};
$('lcsv').onclick=function(){csv('logs.csv',['Archivo','Linea','Severidad','Codigo','Texto'],filtLg().map(function(r){return [D.logFiles[r[0]],r[1],r[2],r[3],r[4]];}));};
var ul=$('arch');D.archivos.forEach(function(n){var li=el('li'),a=el('a',null,n);a.href=encodeURI(n);li.appendChild(a);ul.appendChild(li);});
if(!D.archivos.length)ul.appendChild(el('li','mut','Sin archivos de texto adicionales.'));
['Carpeta del informe: '+D.meta.ruta,
 'Panther: '+(D.meta.panther||'carpeta no localizada')+(D.meta.fallback?' (ruta de respaldo)':''),
 'Rollback: '+(D.meta.rollback||'carpeta no localizada')].forEach(function(x){$('orig').appendChild(el('li',null,x));});
resumen();pintaEv(true);pintaLg(true);pintaCod();irA('resumen');
var ancla=location.hash.slice(1),hallazgo=/^hallazgo-\d+$/.test(ancla)&&$(ancla);
if(hallazgo){hallazgo.open=true;hallazgo.scrollIntoView();}
})();
</script></body></html>
'@

    $titulo = [System.Net.WebUtility]::HtmlEncode("$($script:NOMBRE_APP) — Informe unificado")
    $html = $plantilla.Replace('__TITULO__', $titulo).Replace('__DATOS__', $json)
    $ruta = Join-Path $RutaDestino 'Informe_Unificado.html'
    Set-Content -LiteralPath $ruta -Value $html -Encoding UTF8 -ErrorAction Stop
    $ruta
}

function Export-Reportes {
    param([string]$RutaDestino, $InfoLog, $Evidencia)

    if (-not $RutaDestino) { $RutaDestino = New-RutaReporte }
    New-Item -ItemType Directory -Path $RutaDestino -Force | Out-Null

    $archivosGenerados = [System.Collections.Generic.List[string]]::new()
    $ahora = Get-Date

    # --- Reporte 1: Resumen de diagnóstico ---
    $rutaResumen = Join-Path $RutaDestino 'Resumen_Diagnostico.txt'

    if (-not $InfoLog) { $InfoLog = Invoke-AnalisisPantherRollback }
    if (-not $Evidencia -and $script:DiagnosticoActual -and $script:DiagnosticoActual.PSObject.Properties['Evidencia']) {
        $Evidencia = $script:DiagnosticoActual.Evidencia
    }
    $diagCausa    = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.CausaPrincipal } else { 'No analizado' }
    $diagDesc     = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.Descripcion }    else { 'Ejecute el ciclo de análisis primero.' }
    $diagCodigo   = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.CodigoError }    else { 'N/A' }
    $diagConf     = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.NivelConfianza } else { 'N/A' }
    $diagCodigos  = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.CodigosDetectados } else { 'Ninguno' }
    $diagFecha    = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.FechaAnalisis.ToString('dd/MM/yyyy HH:mm:ss') } else { 'N/A' }

    $contenidoResumen = @"
================================================================================
  WIN10UP2WIN11ADVISOR — RESUMEN DE DIAGNÓSTICO
  Generado           : $($ahora.ToString('dd/MM/yyyy HH:mm:ss'))
  Motor PowerShell   : $script:MotorPS$(if($script:EsFallback51){' (fallback 5.1)'})
  Ruta de reporte    : $RutaDestino
================================================================================

RESULTADO DEL DIAGNÓSTICO
--------------------------
Causa principal detectada : $diagCausa
Descripción               : $diagDesc
Código de error principal : $diagCodigo
Fuerza de coincidencias   : $diagConf
Códigos detectados        : $diagCodigos
Fecha del análisis        : $diagFecha

COBERTURA DE LOS DATOS
----------------------
Eventos WindowsUpdateClient : $($script:DatosEventos.Count)
Panther                     : $(if ($infoLog.RutaPanther) { $infoLog.RutaPanther } else { 'Carpeta no localizada' })$(if ($infoLog.EsFallback) { ' (ruta de respaldo)' })
  setuperr.log              : $($infoLog.LineasSetupErr.Count) registros (límite: primeras 5.000 líneas)
  setupact.log              : $($infoLog.LineasSetupAct.Count) registros (límite: primeras 10.000 líneas)
Rollback                    : $(if ($infoLog.RutaRollback) { $infoLog.RutaRollback } else { 'Carpeta no localizada' })
  Logs de Rollback          : $($infoLog.LineasRollback.Count) registros (límite: primeras 3.000 líneas por archivo)

DISTRIBUCIÓN DE CATEGORÍAS DETECTADAS
--------------------------------------
"@
    if ($script:DiagnosticoActual -and $script:DiagnosticoActual.CategoriasDetectadas) {
        foreach ($cat in $script:DiagnosticoActual.CategoriasDetectadas.GetEnumerator() | Sort-Object Value -Descending) {
            $contenidoResumen += "  $($cat.Key.PadRight(30)) : $($cat.Value) puntos`n"
        }
    } else {
        $contenidoResumen += "  (Sin datos de categorías)`n"
    }
    $contenidoResumen += "`n================================================================================`n"
    if ($Evidencia) {
        $contenidoResumen += (Format-EvidenciaActualizacion $Evidencia) -join "`r`n"
        $rutaEvidencia = Join-Path $RutaDestino 'Evidencia_Actualizacion.json'
        $Evidencia | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $rutaEvidencia -Encoding UTF8 -ErrorAction Stop
        $archivosGenerados.Add($rutaEvidencia)
    }
    Set-Content -LiteralPath $rutaResumen -Value $contenidoResumen -Encoding UTF8 -NoNewline -ErrorAction Stop
    $archivosGenerados.Add($rutaResumen)

    # --- Reporte 2: Eventos WindowsUpdateClient ---
    if ($script:DatosEventos.Count -gt 0) {
        $rutaEventos = Join-Path $RutaDestino 'Eventos_WindowsUpdateClient_Operational.txt'
        $sb = [System.Text.StringBuilder]::new()
        $sb.AppendLine("================================================================================") | Out-Null
        $sb.AppendLine("  WIN10UP2WIN11ADVISOR — EVENTOS WindowsUpdateClient/Operational") | Out-Null
        $sb.AppendLine("  Total de eventos: $($script:DatosEventos.Count)") | Out-Null
        $sb.AppendLine("  Generado: $($ahora.ToString('dd/MM/yyyy HH:mm:ss'))") | Out-Null
        $sb.AppendLine("================================================================================") | Out-Null
        $sb.AppendLine() | Out-Null

        $indice = 0
        foreach ($ev in $script:DatosEventos) {
            $indice++
            $sb.AppendLine("--- EVENTO $indice de $($script:DatosEventos.Count) ---") | Out-Null
            $sb.AppendLine("Hora         : $($ev.HoraStr)") | Out-Null
            $sb.AppendLine("ID de Evento : $($ev.IDEvento)") | Out-Null
            $sb.AppendLine("Severidad    : $($ev.Nivel)") | Out-Null
            $sb.AppendLine("Proveedor    : $($ev.Proveedor)") | Out-Null
            $sb.AppendLine("Código Error : $($ev.CodigoError)") | Out-Null
            $sb.AppendLine("Mensaje      :") | Out-Null
            $sb.AppendLine($ev.MensajeCompleto) | Out-Null
            $sb.AppendLine() | Out-Null
        }

        Set-Content -LiteralPath $rutaEventos -Value $sb.ToString() -Encoding UTF8 -NoNewline -ErrorAction Stop
        $archivosGenerados.Add($rutaEventos)
    }

    # --- Extractos de logs Panther/Rollback ---
    $extractos = @(
        @{ Nombre = 'Panther_setuperr.txt'; Lineas = $infoLog.LineasSetupErr; Ruta = $infoLog.RutaPanther; Limite = '5.000'; Respaldo = $infoLog.EsFallback },
        @{ Nombre = 'Panther_setupact.txt'; Lineas = $infoLog.LineasSetupAct; Ruta = $infoLog.RutaPanther; Limite = '10.000'; Respaldo = $infoLog.EsFallback },
        @{ Nombre = 'Rollback_Logs.txt'; Lineas = $infoLog.LineasRollback; Ruta = $infoLog.RutaRollback; Limite = '3.000'; Respaldo = $false }
    )
    foreach ($extracto in $extractos) {
        if (-not $extracto.Lineas.Count) { continue }

        $rutaExtracto = Join-Path $RutaDestino $extracto.Nombre
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.AppendLine("EXTRACTO DE LOGS · $($extracto.Nombre)")
        [void]$sb.AppendLine("Generado  : $($ahora.ToString('dd/MM/yyyy HH:mm:ss'))")
        [void]$sb.AppendLine("Origen    : $($extracto.Ruta)$(if ($extracto.Respaldo) { ' (ruta de respaldo)' })")
        [void]$sb.AppendLine("Registros : $($extracto.Lineas.Count) (primeras $($extracto.Limite) líneas por archivo)")
        $archivoAnterior = $null
        foreach ($l in $extracto.Lineas) {
            if ($l.Archivo -ne $archivoAnterior) {
                [void]$sb.AppendLine().AppendLine("--- $($l.Archivo) ---")
                $archivoAnterior = $l.Archivo
            }
            $numero = if ($l.NumLinea -gt 0) { $l.NumLinea } else { 'Lectura' }
            $codigo = if ($l.CodigoError) { $l.CodigoError } else { '-' }
            [void]$sb.AppendLine(('[{0,7}] [{1,-12}] [{2,-10}] {3}' -f $numero, $l.Severidad, $codigo, $l.Texto))
        }
        Set-Content -LiteralPath $rutaExtracto -Value $sb.ToString() -Encoding UTF8 -NoNewline -ErrorAction Stop
        $archivosGenerados.Add($rutaExtracto)
    }

    $nombresTxt = @($archivosGenerados | ForEach-Object { Split-Path $_ -Leaf })
    $rutaHtml = New-ReporteHtml -RutaDestino $RutaDestino -Fecha $ahora -InfoLog $infoLog -ArchivosTxt $nombresTxt -Evidencia $Evidencia
    $archivosGenerados.Add($rutaHtml)

    return $archivosGenerados
}

# ============================================================
# REGIÓN: INTERFAZ DE LÍNEA DE COMANDOS (CLI)
# ============================================================
function Show-EncabezadoCLI {
    Clear-Host
    $rutaRel = Get-RutaReporteRelativa
    Write-Host ""
    Write-Host "  ╔══════════════════════════════════════════════════════════════════════╗" -ForegroundColor Cyan
    Write-Host "  ║      Win10UP2Win11advisor [CLI] - Administrador                     ║" -ForegroundColor Cyan
    Write-Host "  ║      Motor: $($script:MotorPS.PadRight(15)) Versión: $script:VERSION_APP                   ║" -ForegroundColor Cyan
    Write-Host "  ╠══════════════════════════════════════════════════════════════════════╣" -ForegroundColor Cyan
    Write-Host "  ║  Destino: $($rutaRel.PadRight(60))║" -ForegroundColor DarkCyan
    Write-Host "  ╚══════════════════════════════════════════════════════════════════════╝" -ForegroundColor Cyan
    Write-Host ""
}

function Show-MenuPrincipal {
    Write-Host "  ┌─────────────────────────────────────────────────────────────────────┐" -ForegroundColor White
    Write-Host "  │                        MENÚ PRINCIPAL                               │" -ForegroundColor White
    Write-Host "  ├─────────────────────────────────────────────────────────────────────┤" -ForegroundColor White
    Write-Host "  │  1. Escanear WindowsUpdateClient Operational                        │" -ForegroundColor White
    Write-Host "  │  2. Analizar Panther / Rollback (fallback C:\Windows\Panther)       │" -ForegroundColor White
    Write-Host "  │  3. Ciclo automático completo (Escanear + Analizar + Reportes)      │" -ForegroundColor White
    Write-Host "  │  4. Filtrar por código (ej. 0xC1900101) o driver                   │" -ForegroundColor White
    Write-Host "  │  5. Generar reportes en carpeta de salida                           │" -ForegroundColor White
    Write-Host "  │  0. Salir                                                           │" -ForegroundColor White
    Write-Host "  └─────────────────────────────────────────────────────────────────────┘" -ForegroundColor White
    Write-Host ""
    Write-Host "  Seleccione una opción: " -ForegroundColor Yellow -NoNewline
}

function Show-DiagnosticoCLI {
    param([PSObject]$Diagnostico)
    if ($Diagnostico.Evidencia) {
        Write-Host "  $($Diagnostico.Evidencia.Nivel)" -ForegroundColor Cyan
        Write-Host "  Conservar archivos y aplicaciones: $($Diagnostico.Evidencia.Conservar)"
        foreach ($hallazgo in ($Diagnostico.Evidencia.Hallazgos | Select-Object -First 3)) {
            Write-Host "  $($hallazgo.Tipo) · $($hallazgo.Codigo) $($hallazgo.Extendido) · $($hallazgo.Archivo):$($hallazgo.Linea)"
        }
    }

    Write-Host ""
    Write-Host "  ╔══════════════════════════════════════════════════════════════════════╗" -ForegroundColor Yellow
    Write-Host "  ║            RESULTADO DEL ANÁLISIS DE ROLLBACK                       ║" -ForegroundColor Yellow
    Write-Host "  ╠══════════════════════════════════════════════════════════════════════╣" -ForegroundColor Yellow
    Write-Host "  ║  Categoría sugerida: $($Diagnostico.CausaPrincipal.PadRight(46))║" -ForegroundColor Yellow
    Write-Host "  ║  Código de error   : $($Diagnostico.CodigoError.PadRight(47))║" -ForegroundColor Red
    if (-not $Diagnostico.Evidencia) {
        Write-Host "  ║  Coincidencias    : $($Diagnostico.NivelConfianza.PadRight(47))║" -ForegroundColor Green
    }

    # Dividir descripción en líneas de máx. 47 caracteres
    $palabras = $Diagnostico.Descripcion -split ' '
    $lineaActual = ''
    $lineasDesc = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $palabras) {
        if (($lineaActual + ' ' + $p).Trim().Length -le 47) {
            $lineaActual = ($lineaActual + ' ' + $p).Trim()
        } else {
            if ($lineaActual) { $lineasDesc.Add($lineaActual) }
            $lineaActual = $p
        }
    }
    if ($lineaActual) { $lineasDesc.Add($lineaActual) }

    Write-Host "  ║  Origen probable   : $($lineasDesc[0].PadRight(47))║" -ForegroundColor DarkYellow
    for ($i = 1; $i -lt $lineasDesc.Count; $i++) {
        Write-Host "  ║                     $($lineasDesc[$i].PadRight(47))║" -ForegroundColor DarkYellow
    }
    Write-Host "  ╚══════════════════════════════════════════════════════════════════════╝" -ForegroundColor Yellow
    Write-Host ""
}

function Invoke-FiltroCLI {
    Write-Host ""
    Write-Host "  Ingrese código de error (ej. 0xC1900101) o nombre de driver: " -ForegroundColor Yellow -NoNewline
    $filtro = Read-Host

    if ([string]::IsNullOrWhiteSpace($filtro)) {
        Write-Host "  No se ingresó ningún filtro." -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "  Buscando '$filtro' en eventos..." -ForegroundColor Cyan

    $encontrados = $script:DatosEventos | Where-Object {
        $_.Mensaje -match [regex]::Escape($filtro) -or $_.CodigoError -match [regex]::Escape($filtro)
    }

    if ($encontrados) {
        Write-Host "  Eventos encontrados: $($encontrados.Count)" -ForegroundColor Green
        foreach ($ev in $encontrados | Select-Object -First 20) {
            Write-Host "  [$($ev.HoraStr)] [ID:$($ev.IDEvento)] [$($ev.Nivel)] $($ev.Mensaje.Substring(0, [Math]::Min(80, $ev.Mensaje.Length)))" -ForegroundColor $(
                if ($ev.Nivel -in 'Error','Crítico') { 'Red' }
                elseif ($ev.Nivel -eq 'Advertencia') { 'Yellow' }
                else { 'Gray' }
            )
        }
    } else {
        Write-Host "  No se encontraron eventos con el filtro '$filtro'." -ForegroundColor DarkYellow
    }

    Write-Host ""
    Write-Host "  Buscando '$filtro' en logs Panther/Rollback..." -ForegroundColor Cyan
    $encontradosLog = $script:DatosLineasLog | Where-Object {
        $_.Texto -match [regex]::Escape($filtro) -or $_.CodigoError -match [regex]::Escape($filtro)
    }

    if ($encontradosLog) {
        Write-Host "  Líneas encontradas: $($encontradosLog.Count)" -ForegroundColor Green
        foreach ($l in $encontradosLog | Select-Object -First 20) {
            $color = if ($l.Severidad -eq 'Error') { 'Red' } elseif ($l.Severidad -eq 'Advertencia') { 'Yellow' } else { 'Gray' }
            Write-Host "  [Línea $($l.NumLinea)] $($l.Texto.Substring(0, [Math]::Min(100, $l.Texto.Length)))" -ForegroundColor $color
        }
    } else {
        Write-Host "  No se encontraron líneas en logs Panther/Rollback con el filtro '$filtro'." -ForegroundColor DarkYellow
    }
}

function Start-ModoCLI {
    New-RutaReporte | Out-Null

    do {
        Show-EncabezadoCLI
        Show-MenuPrincipal
        $opcion = Read-Host

        switch ($opcion.Trim()) {
            '1' {
                Write-Host ""
                Write-Host "  [*] Escaneando canal WindowsUpdateClient/Operational..." -ForegroundColor Cyan
                $eventos = Invoke-EscaneoEventos
                Write-Host "  [+] Eventos obtenidos: $($eventos.Count)" -ForegroundColor Green

                if ($eventos.Count -gt 0) {
                    $errores = $eventos | Where-Object { $_.Nivel -in 'Error','Crítico' }
                    Write-Host "  [!] Errores/Críticos: $($errores.Count)" -ForegroundColor Red

                    Write-Host ""
                    Write-Host "  Últimos 10 eventos relevantes:" -ForegroundColor White
                    foreach ($ev in ($eventos | Where-Object { $_.Nivel -in 'Error','Crítico','Advertencia' } | Select-Object -First 10)) {
                        $color = if ($ev.Nivel -in 'Error','Crítico') { 'Red' } elseif ($ev.Nivel -eq 'Advertencia') { 'Yellow' } else { 'Gray' }
                        Write-Host "  [$($ev.HoraStr)] [ID:$($ev.IDEvento)] [$($ev.Nivel)] $($ev.Mensaje.Substring(0, [Math]::Min(60, $ev.Mensaje.Length)))" -ForegroundColor $color
                    }
                }
                Write-Host ""
                Write-Host "  Presione ENTER para continuar..." -ForegroundColor DarkGray
                Read-Host | Out-Null
            }
            '2' {
                Write-Host ""
                Write-Host "  [*] Analizando Panther / Rollback..." -ForegroundColor Cyan

                $infoLog = Invoke-AnalisisPantherRollback
                if ($infoLog.RutaPanther) {
                    $indicadorFallback = if ($infoLog.EsFallback) { ' [FALLBACK ACTIVADO]' } else { '' }
                    Write-Host "  [+] Panther encontrado: $($infoLog.RutaPanther)$indicadorFallback" -ForegroundColor Green
                    Write-Host "      setuperr.log: $($infoLog.LineasSetupErr.Count) líneas" -ForegroundColor DarkGreen
                    Write-Host "      setupact.log: $($infoLog.LineasSetupAct.Count) líneas" -ForegroundColor DarkGreen
                } else {
                    Write-Host "  [!] No se encontraron logs Panther en ninguna ruta." -ForegroundColor Red
                }

                if ($infoLog.RutaRollback) {
                    Write-Host "  [+] Rollback encontrado: $($infoLog.RutaRollback)" -ForegroundColor Green
                    Write-Host "      Líneas de rollback: $($infoLog.LineasRollback.Count)" -ForegroundColor DarkGreen
                } else {
                    Write-Host "  [!] No se encontraron logs de Rollback." -ForegroundColor DarkYellow
                }

                # Almacenar líneas para filtrado
                $script:DatosLineasLog.Clear()
                foreach ($l in $infoLog.LineasSetupErr) { $script:DatosLineasLog.Add($l) }
                foreach ($l in $infoLog.LineasSetupAct) { $script:DatosLineasLog.Add($l) }
                foreach ($l in $infoLog.LineasRollback)  { $script:DatosLineasLog.Add($l) }

                # Ejecutar diagnóstico
                $diag = Invoke-DiagnosticoRollback `
                    -Eventos $script:DatosEventos `
                    -LineasSetupErr $infoLog.LineasSetupErr `
                    -LineasSetupAct $infoLog.LineasSetupAct `
                    -LineasRollback $infoLog.LineasRollback `
                    -Evidencia (Get-EvidenciaActualizacion -Eventos $script:DatosEventos)

                Show-DiagnosticoCLI -Diagnostico $diag

                Write-Host "  Presione ENTER para continuar..." -ForegroundColor DarkGray
                Read-Host | Out-Null
            }
            '3' {
                Write-Host ""
                Write-Host "  ══════════════════════════════════════════════════════════════" -ForegroundColor Cyan
                Write-Host "  CICLO AUTOMÁTICO COMPLETO" -ForegroundColor Cyan
                Write-Host "  ══════════════════════════════════════════════════════════════" -ForegroundColor Cyan
                Write-Host ""

                # Paso 1
                Write-Host "  [1/4] Escaneando WindowsUpdateClient/Operational..." -ForegroundColor Cyan
                $eventos = Invoke-EscaneoEventos
                Write-Host "        Eventos obtenidos: $($eventos.Count)" -ForegroundColor Green

                # Paso 2
                Write-Host "  [2/4] Analizando Panther / Rollback..." -ForegroundColor Cyan
                $infoLog = Invoke-AnalisisPantherRollback
                if ($infoLog.RutaPanther) {
                    $indicadorFallback = if ($infoLog.EsFallback) { ' [FALLBACK]' } else { '' }
                    Write-Host "        Panther: $($infoLog.RutaPanther)$indicadorFallback" -ForegroundColor Green
                }
                $script:DatosLineasLog.Clear()
                foreach ($l in $infoLog.LineasSetupErr) { $script:DatosLineasLog.Add($l) }
                foreach ($l in $infoLog.LineasSetupAct) { $script:DatosLineasLog.Add($l) }
                foreach ($l in $infoLog.LineasRollback)  { $script:DatosLineasLog.Add($l) }

                # Paso 3
                Write-Host "  [3/4] Ejecutando diagnóstico de rollback..." -ForegroundColor Cyan
                $diag = Invoke-DiagnosticoRollback `
                    -Eventos $script:DatosEventos `
                    -LineasSetupErr $infoLog.LineasSetupErr `
                    -LineasSetupAct $infoLog.LineasSetupAct `
                    -LineasRollback $infoLog.LineasRollback `
                    -Evidencia (Get-EvidenciaActualizacion -Eventos $script:DatosEventos)
                Write-Host "        Diagnóstico completado." -ForegroundColor Green

                # Mostrar resultado
                Show-DiagnosticoCLI -Diagnostico $diag

                # Paso 4
                Write-Host "  [4/4] Generando reportes en carpeta de salida..." -ForegroundColor Cyan
                try {
                    $archivos = Export-Reportes -RutaDestino $script:RutaReporteActual -InfoLog $infoLog
                } catch {
                    Write-Host "  No se completó la exportación: $($_.Exception.Message)" -ForegroundColor Red
                    Read-Host 'Presione ENTER para continuar' | Out-Null
                    break
                }
                Write-Host ""
                Write-Host "  ╔══════════════════════════════════════════════════════════════╗" -ForegroundColor Green
                Write-Host "  ║           ARCHIVOS DE REPORTE GENERADOS                      ║" -ForegroundColor Green
                Write-Host "  ╠══════════════════════════════════════════════════════════════╣" -ForegroundColor Green
                foreach ($arch in $archivos) {
                    $nombre = Split-Path $arch -Leaf
                    Write-Host "  ║  ✓ $($nombre.PadRight(58))║" -ForegroundColor Green
                }
                Write-Host "  ╠══════════════════════════════════════════════════════════════╣" -ForegroundColor Green
                Write-Host "  ║  Carpeta: $($script:RutaReporteActual.Substring(0,[Math]::Min(52,$script:RutaReporteActual.Length)).PadRight(52))║" -ForegroundColor DarkGreen
                Write-Host "  ╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Green
                Write-Host ""
                Write-Host "  Presione ENTER para continuar..." -ForegroundColor DarkGray
                Read-Host | Out-Null
            }
            '4' {
                Invoke-FiltroCLI
                Write-Host "  Presione ENTER para continuar..." -ForegroundColor DarkGray
                Read-Host | Out-Null
            }
            '5' {
                Write-Host ""
                Write-Host "  [*] Generando reportes..." -ForegroundColor Cyan
                try {
                    $archivos = @(Export-Reportes -RutaDestino $script:RutaReporteActual)
                } catch {
                    Write-Host "  No se completó la exportación: $($_.Exception.Message)" -ForegroundColor Red
                    Read-Host 'Presione ENTER para continuar' | Out-Null
                    break
                }
                Write-Host "  [+] Archivos generados: $($archivos.Count)" -ForegroundColor Green
                foreach ($arch in $archivos) {
                    Write-Host "      - $(Split-Path $arch -Leaf)" -ForegroundColor DarkGreen
                }
                Write-Host "  [+] Carpeta: $script:RutaReporteActual" -ForegroundColor Green
                Write-Host ""
                Write-Host "  Presione ENTER para continuar..." -ForegroundColor DarkGray
                Read-Host | Out-Null
            }
            '0' {
                Write-Host ""
                Write-Host "  Saliendo de Win10UP2Win11advisor. ¡Hasta pronto!" -ForegroundColor Cyan
                Write-Host ""
                return
            }
            default {
                Write-Host "  Opción no válida. Seleccione una opción del menú." -ForegroundColor Red
                Start-Sleep -Seconds 1
            }
        }
    } while ($true)
}

# ============================================================
# REGIÓN: INTERFAZ GRÁFICA (GUI — WPF, tema oscuro moderno)
# ============================================================
function Import-XamlVentana {
    param([string]$Xaml)
    if ([string]::IsNullOrWhiteSpace($Xaml)) {
        throw 'El XAML de la interfaz está vacío o no se pudo leer (¿script/.exe desactualizado?).'
    }
    $sr = New-Object System.IO.StringReader($Xaml)
    $xr = [System.Xml.XmlReader]::Create($sr)
    try { return [System.Windows.Markup.XamlReader]::Load($xr) }
    finally { $xr.Close(); $sr.Close() }
}

function Invoke-TareaConProgreso {
    # Ejecuta $Script en un runspace en segundo plano y muestra un diálogo modal con barra de
    # progreso que bloquea la ventana propietaria hasta terminar. La UI no se congela.
    # $Script recibe $Progreso (hashtable sincronizada con Pct 0-100 y Texto) y devuelve el resultado.
    param(
        $Owner,
        [string]$Titulo = 'Procesando...',
        [Parameter(Mandatory)][string]$Script,
        [hashtable]$Variables = @{},
        [string[]]$Funciones = @()
    )

    [string]$xamlProgreso = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="460" Height="170" WindowStyle="None" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False" Topmost="True"
        Background="#1E1E2E" BorderBrush="#89B4FA" BorderThickness="1">
    <Grid Margin="24">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
        </Grid.RowDefinitions>
        <TextBlock x:Name="txtTituloProgreso" Grid.Row="0" Foreground="#89B4FA" FontSize="16"
                   FontWeight="Bold" Margin="0,0,0,14"/>
        <ProgressBar x:Name="pbProgreso" Grid.Row="1" Height="14" Minimum="0" Maximum="100"
                     Foreground="#89B4FA" Background="#313244" BorderThickness="0"/>
        <Grid Grid.Row="2" Margin="0,10,0,0">
            <TextBlock x:Name="txtPasoProgreso" Foreground="#CDD6F4" FontSize="12"
                       TextTrimming="CharacterEllipsis" HorizontalAlignment="Left" Width="340"/>
            <TextBlock x:Name="txtPctProgreso" Foreground="#BAC2DE" FontSize="12" HorizontalAlignment="Right"/>
        </Grid>
    </Grid>
</Window>
'@

    $progreso = [hashtable]::Synchronized(@{ Pct = 0; Texto = 'Iniciando...' })

    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($f in $Funciones) {
        $def = (Get-Command -Name $f -CommandType Function).Definition
        $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new($f, $def))
    }
    $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new('Progreso', $progreso, $null))
    foreach ($k in $Variables.Keys) {
        $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new($k, $Variables[$k], $null))
    }

    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss)
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($Script)

    $dlg = Import-XamlVentana -Xaml $xamlProgreso
    if ($Owner) { $dlg.Owner = $Owner } else { $dlg.WindowStartupLocation = 'CenterScreen' }
    $dlg.Add_ContentRendered({ param($s, $e) $s.Activate() | Out-Null })
    $txtTit = $dlg.FindName('txtTituloProgreso')
    $pb     = $dlg.FindName('pbProgreso')
    $txtPas = $dlg.FindName('txtPasoProgreso')
    $txtPct = $dlg.FindName('txtPctProgreso')
    $txtTit.Text = $Titulo

    $ctx = @{ Terminado = $false; Handle = $null }
    $dlg.Add_Closing({ param($s, $e) if (-not $ctx.Terminado) { $e.Cancel = $true } }.GetNewClosure())

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(100)
    $timer.Add_Tick({
        $pb.Value      = [double]$progreso.Pct
        $txtPas.Text   = [string]$progreso.Texto
        $txtPct.Text   = "$([int]$progreso.Pct)%"
        if ($ctx.Handle.IsCompleted) {
            $timer.Stop()
            $ctx.Terminado = $true
            $dlg.Close()
        }
    }.GetNewClosure())

    $salida = @{ Resultado = $null; Error = $null }
    try {
        $ctx.Handle = $ps.BeginInvoke()
        $timer.Start()
        $dlg.ShowDialog() | Out-Null
        try {
            $r = $ps.EndInvoke($ctx.Handle)
            $salida.Resultado = if ($r -and $r.Count -gt 0) { $r[$r.Count - 1] } else { $null }
        } catch {
            $salida.Error = $_.Exception.Message
        }
    } finally {
        $timer.Stop()
        $ps.Dispose()
        $rs.Dispose()
    }
    return $salida
}

function Start-ModoGUI {
    # Cargar ensamblados WPF
    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    Add-Type -AssemblyName System.Windows.Forms

    # Inicializar datos
    New-RutaReporte | Out-Null
    $rutaRel = Get-RutaReporteRelativa
    $badgeMotor = "$($script:MotorPS)$(if($script:EsFallback51){' (fallback 5.1)'})"

    # ---- XAML de la ventana principal (here-string literal @' '@ para no expandir $Windows) ----
    [string]$xamlPrincipal = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Win10UP2Win11advisor - Asistente de Diagnóstico de Actualización"
        Width="1200" Height="750" MinWidth="900" MinHeight="600"
        WindowStartupLocation="CenterScreen"
        Background="#1E1E2E" Foreground="#CDD6F4">
    <Window.Resources>
        <!-- Estilo botón principal -->
        <Style x:Key="BtnPrimary" TargetType="Button">
            <Setter Property="Background" Value="#313244"/>
            <Setter Property="Foreground" Value="#CDD6F4"/>
            <Setter Property="BorderBrush" Value="#45475A"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="12,6"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="4" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter Property="Background" Value="#45475A"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter Property="Background" Value="#585B70"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <!-- Estilo botón de acción (verde) -->
        <Style x:Key="BtnAccion" TargetType="Button" BasedOn="{StaticResource BtnPrimary}">
            <Setter Property="Background" Value="#1E6940"/>
            <Setter Property="Foreground" Value="#A6E3A1"/>
            <Setter Property="BorderBrush" Value="#A6E3A1"/>
        </Style>
        <!-- Estilo nav lateral -->
        <Style x:Key="NavItem" TargetType="Button">
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Foreground" Value="#BAC2DE"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="16,10"/>
            <Setter Property="HorizontalContentAlignment" Value="Left"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Background="{TemplateBinding Background}"
                                BorderThickness="3,0,0,0"
                                BorderBrush="Transparent"
                                Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Left" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter Property="Background" Value="#313244"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <!-- Estilo ComboBox -->
        <Style TargetType="ComboBox">
            <Setter Property="Background" Value="#313244"/>
            <Setter Property="Foreground" Value="#CDD6F4"/>
            <Setter Property="BorderBrush" Value="#45475A"/>
            <Setter Property="Padding" Value="6,4"/>
        </Style>
        <!-- Estilo TextBox -->
        <Style TargetType="TextBox">
            <Setter Property="Background" Value="#313244"/>
            <Setter Property="Foreground" Value="#CDD6F4"/>
            <Setter Property="BorderBrush" Value="#45475A"/>
            <Setter Property="CaretBrush" Value="#CDD6F4"/>
            <Setter Property="Padding" Value="6,4"/>
        </Style>
        <!-- Estilo ListView -->
        <Style TargetType="ListView">
            <Setter Property="Background" Value="#181825"/>
            <Setter Property="BorderBrush" Value="#313244"/>
            <Setter Property="Foreground" Value="#CDD6F4"/>
        </Style>
        <Style TargetType="ListViewItem">
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Foreground" Value="#CDD6F4"/>
            <Setter Property="Padding" Value="4,2"/>
            <Style.Triggers>
                <Trigger Property="IsSelected" Value="True">
                    <Setter Property="Background" Value="#313244"/>
                </Trigger>
                <Trigger Property="IsMouseOver" Value="True">
                    <Setter Property="Background" Value="#2A2A3E"/>
                </Trigger>
            </Style.Triggers>
        </Style>
        <Style TargetType="GridViewColumnHeader">
            <Setter Property="Background" Value="#181825"/>
            <Setter Property="Foreground" Value="#89B4FA"/>
            <Setter Property="BorderBrush" Value="#313244"/>
            <Setter Property="Padding" Value="8,4"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
        </Style>
        <Style TargetType="ScrollBar">
            <Setter Property="Background" Value="#313244"/>
        </Style>
        <Style TargetType="Label">
            <Setter Property="Foreground" Value="#CDD6F4"/>
        </Style>
    </Window.Resources>

    <Grid>
        <Grid.RowDefinitions>
            <RowDefinition Height="52"/>
            <RowDefinition Height="*"/>
        </Grid.RowDefinitions>

        <!-- ═══ BARRA SUPERIOR ═══ -->
        <Border Grid.Row="0" Background="#181825" BorderBrush="#313244" BorderThickness="0,0,0,1">
            <Grid Margin="12,0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>

                <!-- Badge Admin + Motor -->
                <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                    <Border Background="#1E6940" CornerRadius="10" Padding="8,3" Margin="0,0,8,0">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="⬤ " Foreground="#A6E3A1" FontSize="8" VerticalAlignment="Center"/>
                            <TextBlock x:Name="txtBadgeAdmin" Text="Admin · pwsh.exe" Foreground="#A6E3A1" FontSize="12" FontWeight="SemiBold"/>
                        </StackPanel>
                    </Border>
                    <TextBlock x:Name="txtDestino" Text="Destino: Desktop\..." Foreground="#6C7086" FontSize="11" VerticalAlignment="Center"
                               TextTrimming="CharacterEllipsis" MaxWidth="400"/>
                </StackPanel>

                <!-- Título centrado -->
                <TextBlock Grid.Column="1" Text="Win10UP2Win11advisor" Foreground="#89B4FA"
                           FontSize="15" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/>

                <!-- Botones de acción -->
                <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="btnCicloCompleto" Content="▶ Ciclo automático completo" Style="{StaticResource BtnAccion}" Margin="0,0,8,0"/>
                    <Button x:Name="btnAbrirHtml" Content="🌐 Informe HTML" Style="{StaticResource BtnPrimary}" Margin="0,0,8,0"/>
                    <Button x:Name="btnAbrirCarpeta" Content="📁 Abrir carpeta" Style="{StaticResource BtnPrimary}"/>
                </StackPanel>
            </Grid>
        </Border>

        <!-- ═══ CUERPO PRINCIPAL ═══ -->
        <Grid Grid.Row="1">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="180"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>

            <!-- ─── BARRA LATERAL IZQUIERDA ─── -->
            <Border Grid.Column="0" Background="#181825" BorderBrush="#313244" BorderThickness="0,0,1,0">
                <StackPanel Margin="0,12,0,0">
                    <TextBlock Text="VISTAS" Foreground="#6C7086" FontSize="10" FontWeight="Bold"
                               Margin="16,0,0,8"/>
                    <Button x:Name="navResumen" Content="📊  Resumen y diagnóstico" Style="{StaticResource NavItem}"/>
                    <Button x:Name="navEventos" Content="🔔  WindowsUpdateClient" Style="{StaticResource NavItem}"/>
                    <Button x:Name="navPanther" Content="📄  Logs Panther y Rollback" Style="{StaticResource NavItem}"/>
                    <Button x:Name="navCarpeta" Content="📂  Carpeta de reportes" Style="{StaticResource NavItem}"/>
                </StackPanel>
            </Border>

            <!-- ─── ÁREA DE CONTENIDO ─── -->
            <Grid Grid.Column="1">

                <!-- ══ PANEL: RESUMEN Y DIAGNÓSTICO (DASHBOARD) ══ -->
                <ScrollViewer x:Name="panelResumen" Visibility="Visible" VerticalScrollBarVisibility="Auto">
                    <StackPanel Margin="12">

                        <!-- Banner de diagnóstico -->
                        <Border x:Name="bannerDiag" Background="#2D1A44" BorderBrush="#CBA6F7"
                                BorderThickness="0,0,0,2" Padding="16,12" CornerRadius="6">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <StackPanel Grid.Column="0">
                                    <TextBlock x:Name="txtDiagTitulo" Text="Sin análisis todavía"
                                               Foreground="#CBA6F7" FontSize="15" FontWeight="Bold"/>
                                    <TextBlock x:Name="txtDiagDesc" Text="Pulse «Ciclo automático completo» para analizar eventos y logs de la actualización."
                                               Foreground="#BAC2DE" FontSize="12" Margin="0,4,0,0" TextWrapping="Wrap"/>
                                </StackPanel>
                                <Border Grid.Column="1" VerticalAlignment="Center" Margin="12,0,0,0"
                                        Background="#3D2B5A" CornerRadius="4" Padding="10,4">
                                    <TextBlock x:Name="txtDiagConfianza" Text="Sin análisis"
                                               Foreground="#CBA6F7" FontSize="12" FontWeight="Bold"/>
                                </Border>
                            </Grid>
                        </Border>

                        <!-- Tarjetas KPI -->
                        <Grid Margin="0,10,0,0">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="*"/>
                            </Grid.ColumnDefinitions>
                            <Border Grid.Column="0" Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="6" Padding="14,10" Margin="0,0,8,0">
                                <StackPanel>
                                    <TextBlock Text="EVENTOS WINDOWS UPDATE" Foreground="#6C7086" FontSize="10" FontWeight="Bold"/>
                                    <TextBlock x:Name="txtKpiEventos" Text="—" Foreground="#89B4FA" FontSize="26" FontWeight="Bold"/>
                                    <TextBlock x:Name="txtKpiEventosSub" Text="últimos 90 días" Foreground="#6C7086" FontSize="11"/>
                                </StackPanel>
                            </Border>
                            <Border Grid.Column="1" Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="6" Padding="14,10" Margin="0,0,8,0">
                                <StackPanel>
                                    <TextBlock Text="ERRORES / CRÍTICOS" Foreground="#6C7086" FontSize="10" FontWeight="Bold"/>
                                    <TextBlock x:Name="txtKpiErrores" Text="—" Foreground="#F38BA8" FontSize="26" FontWeight="Bold"/>
                                    <TextBlock x:Name="txtKpiErroresSub" Text="en eventos" Foreground="#6C7086" FontSize="11"/>
                                </StackPanel>
                            </Border>
                            <Border Grid.Column="2" Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="6" Padding="14,10" Margin="0,0,8,0">
                                <StackPanel>
                                    <TextBlock Text="LÍNEAS DE LOG CON ERROR" Foreground="#6C7086" FontSize="10" FontWeight="Bold"/>
                                    <TextBlock x:Name="txtKpiLogs" Text="—" Foreground="#FAB387" FontSize="26" FontWeight="Bold"/>
                                    <TextBlock x:Name="txtKpiLogsSub" Text="Panther y Rollback" Foreground="#6C7086" FontSize="11"/>
                                </StackPanel>
                            </Border>
                            <Border Grid.Column="3" Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="6" Padding="14,10">
                                <StackPanel>
                                    <TextBlock Text="CÓDIGO DE ERROR PRINCIPAL" Foreground="#6C7086" FontSize="10" FontWeight="Bold"/>
                                    <TextBlock x:Name="txtKpiCodigo" Text="—" Foreground="#F9E2AF" FontSize="22" FontWeight="Bold" FontFamily="Consolas"/>
                                    <TextBlock x:Name="txtKpiCodigoSub" Text="más frecuente" Foreground="#6C7086" FontSize="11"/>
                                </StackPanel>
                            </Border>
                        </Grid>

                        <!-- Categorías + recomendaciones -->
                        <Grid Margin="0,10,0,0">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="*"/>
                            </Grid.ColumnDefinitions>
                            <Border Grid.Column="0" Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="6" Padding="14,10" Margin="0,0,8,0">
                                <StackPanel>
                                    <TextBlock Text="Causas probables (puntuación)" Foreground="#89B4FA" FontSize="13" FontWeight="SemiBold" Margin="0,0,0,8"/>
                                    <TextBlock x:Name="txtCategoriasVacio" Text="Sin datos. Ejecute el ciclo automático." Foreground="#6C7086" FontSize="12"/>
                                    <ItemsControl x:Name="icCategorias">
                                        <ItemsControl.ItemTemplate>
                                            <DataTemplate>
                                                <Grid Margin="0,0,0,8">
                                                    <Grid.RowDefinitions>
                                                        <RowDefinition Height="Auto"/>
                                                        <RowDefinition Height="Auto"/>
                                                    </Grid.RowDefinitions>
                                                    <Grid Grid.Row="0">
                                                        <TextBlock Text="{Binding Nombre}" Foreground="#CDD6F4" FontSize="12"/>
                                                        <TextBlock Text="{Binding Etiqueta}" Foreground="#BAC2DE" FontSize="12" HorizontalAlignment="Right"/>
                                                    </Grid>
                                                    <Border Grid.Row="1" Height="8" Background="#313244" CornerRadius="4" Margin="0,3,0,0">
                                                        <Border Height="8" CornerRadius="4" Background="#CBA6F7"
                                                                HorizontalAlignment="Left" Width="{Binding Ancho}"/>
                                                    </Border>
                                                </Grid>
                                            </DataTemplate>
                                        </ItemsControl.ItemTemplate>
                                    </ItemsControl>
                                </StackPanel>
                            </Border>
                            <Border Grid.Column="1" Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="6" Padding="14,10">
                                <StackPanel>
                                    <TextBlock Text="Qué hacer ahora" Foreground="#A6E3A1" FontSize="13" FontWeight="SemiBold" Margin="0,0,0,8"/>
                                    <TextBlock x:Name="txtRecomendaciones" Text="Se mostrarán recomendaciones según la causa detectada."
                                               Foreground="#BAC2DE" FontSize="12" TextWrapping="Wrap"/>
                                    <TextBlock Text="Códigos de error detectados" Foreground="#89B4FA" FontSize="13" FontWeight="SemiBold" Margin="0,14,0,6"/>
                                    <TextBlock x:Name="txtCodigosDetectados" Text="—" Foreground="#F9E2AF" FontSize="12"
                                               TextWrapping="Wrap"/>
                                </StackPanel>
                            </Border>
                        </Grid>

                        <!-- Eventos críticos recientes -->
                        <Border Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="6" Padding="14,10" Margin="0,10,0,0">
                            <StackPanel>
                                <Grid Margin="0,0,0,8">
                                    <TextBlock Text="Errores y eventos críticos recientes" Foreground="#F38BA8" FontSize="13" FontWeight="SemiBold"/>
                                    <Button x:Name="btnVerEventos" Content="Ver todos los eventos →" HorizontalAlignment="Right"
                                            Style="{StaticResource BtnPrimary}" Padding="10,3"/>
                                </Grid>
                                <TextBlock x:Name="txtSinErroresEventos" Text="Sin datos. Ejecute el ciclo automático."
                                           Foreground="#6C7086" FontSize="12"/>
                                <ItemsControl x:Name="icEventosCriticos">
                                    <ItemsControl.ItemTemplate>
                                        <DataTemplate>
                                            <Grid Margin="0,0,0,4">
                                                <Grid.ColumnDefinitions>
                                                    <ColumnDefinition Width="130"/>
                                                    <ColumnDefinition Width="50"/>
                                                    <ColumnDefinition Width="*"/>
                                                </Grid.ColumnDefinitions>
                                                <TextBlock Grid.Column="0" Text="{Binding HoraStr}" Foreground="#6C7086" FontSize="11" FontFamily="Consolas"/>
                                                <TextBlock Grid.Column="1" Text="{Binding IDEvento}" Foreground="#F9E2AF" FontSize="11" FontFamily="Consolas"/>
                                                <TextBlock Grid.Column="2" Text="{Binding Mensaje}" Foreground="#F38BA8" FontSize="11"
                                                           TextTrimming="CharacterEllipsis"/>
                                            </Grid>
                                        </DataTemplate>
                                    </ItemsControl.ItemTemplate>
                                </ItemsControl>
                            </StackPanel>
                        </Border>

                        <!-- Fuentes analizadas -->
                        <Border Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="6" Padding="14,10" Margin="0,10,0,0">
                            <StackPanel>
                                <TextBlock Text="Fuentes analizadas" Foreground="#89B4FA" FontSize="13" FontWeight="SemiBold" Margin="0,0,0,6"/>
                                <TextBlock x:Name="txtFuentes" Text="—" Foreground="#BAC2DE" FontSize="12"
                                           FontFamily="Consolas" TextWrapping="Wrap"/>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                </ScrollViewer>

                <!-- ══ PANEL: WINDOWSUPDATECLIENT (EVENTOS) ══ -->
                <Grid x:Name="panelEventos" Visibility="Collapsed">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>

                    <!-- Barra de filtros -->
                    <Border Grid.Row="0" Background="#181825" Padding="12,8" Margin="12,12,12,0" CornerRadius="4">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="140"/>
                                <ColumnDefinition Width="130"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBox x:Name="txtBuscarEventos" Grid.Column="0" Margin="0,0,8,0"
                                     Text="" Tag="Buscar eventos o patrones..."/>
                            <ComboBox x:Name="cmbSeveridad" Grid.Column="1" Margin="0,0,8,0">
                                <ComboBoxItem Content="Severidad: Todos" IsSelected="True"/>
                                <ComboBoxItem Content="Error"/>
                                <ComboBoxItem Content="Crítico"/>
                                <ComboBoxItem Content="Advertencia"/>
                                <ComboBoxItem Content="Información"/>
                            </ComboBox>
                            <TextBox x:Name="txtCodigoFiltro" Grid.Column="2" Margin="0,0,8,0"
                                     Text="" Tag="0xC1900101"/>
                            <Button x:Name="btnGenerarReportes" Content="📋 Generar reportes" Grid.Column="3"
                                    Style="{StaticResource BtnPrimary}"/>
                        </Grid>
                    </Border>

                    <!-- Panel dividido: tabla + inspector -->
                    <Grid Grid.Row="1" Margin="12,8,12,12">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="5"/>
                            <ColumnDefinition Width="320"/>
                        
                        </Grid.ColumnDefinitions>

                        <!-- Tabla de eventos -->
                        <Border Grid.Column="0" Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="4">
                            <Grid>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="Auto"/>
                                    <RowDefinition Height="*"/>
                                </Grid.RowDefinitions>
                                <Border Grid.Row="0" Background="#313244" Padding="10,6" CornerRadius="4,4,0,0">
                                    <TextBlock Text="Eventos de WindowsUpdateClient (Operational)"
                                               Foreground="#89B4FA" FontSize="12" FontWeight="SemiBold"/>
                                </Border>
                                <ListView x:Name="lvEventos" Grid.Row="1" BorderThickness="0">
                                    <ListView.View>
                                        <GridView>
                                            <GridViewColumn Header="Hora" Width="130" DisplayMemberBinding="{Binding HoraStr}"/>
                                            <GridViewColumn Header="ID Evento" Width="80" DisplayMemberBinding="{Binding IDEvento}"/>
                                            <GridViewColumn Header="Severidad" Width="100">
                                                <GridViewColumn.CellTemplate>
                                                    <DataTemplate>
                                                        <Border x:Name="bdgSeveridad" CornerRadius="3" Padding="6,2" HorizontalAlignment="Left">
                                                            <TextBlock x:Name="txtSeveridad" Text="{Binding Nivel}" FontSize="11" FontWeight="SemiBold"/>
                                                        </Border>
                                                        <DataTemplate.Triggers>
                                                            <DataTrigger Binding="{Binding Nivel}" Value="Error">
                                                                <Setter TargetName="bdgSeveridad" Property="Background" Value="#3D1515"/>
                                                                <Setter TargetName="txtSeveridad" Property="Foreground" Value="#F38BA8"/>
                                                            </DataTrigger>
                                                            <DataTrigger Binding="{Binding Nivel}" Value="Crítico">
                                                                <Setter TargetName="bdgSeveridad" Property="Background" Value="#3D1515"/>
                                                                <Setter TargetName="txtSeveridad" Property="Foreground" Value="#FF5555"/>
                                                            </DataTrigger>
                                                            <DataTrigger Binding="{Binding Nivel}" Value="Advertencia">
                                                                <Setter TargetName="bdgSeveridad" Property="Background" Value="#3D2D15"/>
                                                                <Setter TargetName="txtSeveridad" Property="Foreground" Value="#FAB387"/>
                                                            </DataTrigger>
                                                            <DataTrigger Binding="{Binding Nivel}" Value="Información">
                                                                <Setter TargetName="bdgSeveridad" Property="Background" Value="#152A3D"/>
                                                                <Setter TargetName="txtSeveridad" Property="Foreground" Value="#89B4FA"/>
                                                            </DataTrigger>
                                                        </DataTemplate.Triggers>
                                                    </DataTemplate>
                                                </GridViewColumn.CellTemplate>
                                            </GridViewColumn>
                                            <GridViewColumn Header="Mensaje / Descripción" Width="400" DisplayMemberBinding="{Binding Mensaje}"/>
                                        </GridView>
                                    </ListView.View>
                                </ListView>
                            </Grid>
                        </Border>

                        <!-- Divisor -->
                        <GridSplitter Grid.Column="1" Width="5" HorizontalAlignment="Stretch"
                                      Background="#313244" ResizeDirection="Columns"/>

                        <!-- Inspector de eventos -->
                        <Border Grid.Column="2" Background="#181825" BorderBrush="#313244" BorderThickness="1" CornerRadius="4">
                            <Grid>
                                <Grid.RowDefinitions>
                                    <RowDefinition Height="Auto"/>
                                    <RowDefinition Height="*"/>
                                    <RowDefinition Height="Auto"/>
                                </Grid.RowDefinitions>
                                <Border Grid.Row="0" Background="#313244" Padding="10,6" CornerRadius="4,4,0,0">
                                    <TextBlock Text="Inspector de Eventos" Foreground="#89B4FA"
                                               FontSize="12" FontWeight="SemiBold"/>
                                </Border>
                                <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Padding="10">
                                    <TextBlock x:Name="txtInspector" TextWrapping="Wrap" FontSize="12"
                                               Foreground="#BAC2DE" FontFamily="Consolas"
                                               Text="Seleccione un evento de la tabla para ver sus detalles completos."/>
                                </ScrollViewer>
                                <Button x:Name="btnCopiarDetalle" Grid.Row="2" Content="📋 Copiar detalle"
                                        Style="{StaticResource BtnPrimary}" Margin="8"/>
                            </Grid>
                        </Border>
                    </Grid>
                </Grid>

                <!-- ══ PANEL: LOGS PANTHER Y ROLLBACK ══ -->
                <Grid x:Name="panelPanther" Visibility="Collapsed">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>

                    <!-- Cabecera con selectores -->
                    <Border Grid.Row="0" Background="#181825" BorderBrush="#313244" BorderThickness="0,0,0,1" Padding="12,10">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBlock Grid.Column="0" Text="Visor de Registros de Configuración y Rollback"
                                       Foreground="#89B4FA" FontSize="13" FontWeight="Bold" VerticalAlignment="Center"/>
                            <StackPanel Grid.Column="1" Orientation="Horizontal" HorizontalAlignment="Center">
                                <RadioButton x:Name="rbPantherBT" Content="C:\$Windows.~BT\Sources\Panther"
                                             Foreground="#CDD6F4" Margin="0,0,16,0" IsChecked="True"
                                             Background="Transparent"/>
                                <RadioButton x:Name="rbRollback" Content="Rollback"
                                             Foreground="#CDD6F4" Margin="0,0,16,0" Background="Transparent"/>
                                <RadioButton x:Name="rbPantherFallback" Content="C:\Windows\Panther (fallback)"
                                             Foreground="#FAB387" Background="Transparent"/>
                            </StackPanel>
                            <StackPanel Grid.Column="2" Orientation="Horizontal">
                                <Border x:Name="tabSetupErr" Background="#313244" CornerRadius="4,4,0,0"
                                        Padding="12,6" Margin="0,0,2,0" Cursor="Hand">
                                    <TextBlock x:Name="txtTabSetupErr" Text="setuperr.log" Foreground="#CDD6F4" FontSize="12"/>
                                </Border>
                                <Border x:Name="tabSetupAct" Background="#45475A" CornerRadius="4,4,0,0"
                                        Padding="12,6" Cursor="Hand">
                                    <TextBlock x:Name="txtTabSetupAct" Text="setupact.log" Foreground="#BAC2DE" FontSize="12"/>
                                </Border>
                            </StackPanel>
                        </Grid>
                    </Border>

                    <!-- Barra de filtros Panther -->
                    <Border Grid.Row="1" Background="#181825" Padding="12,8" BorderBrush="#313244" BorderThickness="0,0,0,1">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="140"/>
                                <ColumnDefinition Width="120"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBox x:Name="txtBuscarPanther" Grid.Column="0" Margin="0,0,8,0" Tag="Buscar..."/>
                            <ComboBox x:Name="cmbGravedad" Grid.Column="1" Margin="0,0,8,0">
                                <ComboBoxItem Content="Gravedad: Todos" IsSelected="True"/>
                                <ComboBoxItem Content="Error"/>
                                <ComboBoxItem Content="Crítico"/>
                                <ComboBoxItem Content="Advertencia"/>
                                <ComboBoxItem Content="Información"/>
                            </ComboBox>
                            <TextBox x:Name="txtCodigoPanther" Grid.Column="2" Margin="0,0,8,0" Tag="0xC1900101"/>
                            <ToggleButton x:Name="tglSoloErrores" Content="Sólo errores" Grid.Column="3"
                                          Background="#313244" Foreground="#CDD6F4" BorderBrush="#45475A"
                                          Padding="10,4"/>
                        </Grid>
                    </Border>

                    <!-- Visor de líneas coloreadas -->
                    <Border Grid.Row="2" Background="#11111B" BorderBrush="#313244" BorderThickness="0,0,0,1" Margin="0">
                        <ItemsControl x:Name="icLineasLog" Margin="0,4"
                                      VirtualizingStackPanel.IsVirtualizing="True"
                                      VirtualizingStackPanel.VirtualizationMode="Recycling"
                                      ScrollViewer.CanContentScroll="True">
                                <ItemsControl.Template>
                                    <ControlTemplate TargetType="ItemsControl">
                                        <ScrollViewer Focusable="False" CanContentScroll="True"
                                                      VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto">
                                            <ItemsPresenter/>
                                        </ScrollViewer>
                                    </ControlTemplate>
                                </ItemsControl.Template>
                                <ItemsControl.ItemsPanel>
                                    <ItemsPanelTemplate>
                                        <VirtualizingStackPanel/>
                                    </ItemsPanelTemplate>
                                </ItemsControl.ItemsPanel>
                                <ItemsControl.ItemTemplate>
                                    <DataTemplate>
                                        <Grid x:Name="rowLinea" Margin="0,0,0,1" Background="Transparent">
                                            <Grid.ColumnDefinitions>
                                                <ColumnDefinition Width="60"/>
                                                <ColumnDefinition Width="*"/>
                                            </Grid.ColumnDefinitions>
                                            <TextBlock Grid.Column="0" Text="{Binding NumLinea}"
                                                       Foreground="#45475A" FontFamily="Consolas" FontSize="11"
                                                       TextAlignment="Right" Padding="0,0,8,0" VerticalAlignment="Center"/>
                                            <TextBlock x:Name="txtLinea" Grid.Column="1" Text="{Binding Texto}"
                                                       Foreground="#CDD6F4" FontFamily="Consolas" FontSize="11"
                                                       TextWrapping="NoWrap" Padding="4,1"/>
                                        </Grid>
                                        <DataTemplate.Triggers>
                                            <DataTrigger Binding="{Binding Severidad}" Value="Error">
                                                <Setter TargetName="rowLinea" Property="Background" Value="#2A151B"/>
                                                <Setter TargetName="txtLinea" Property="Foreground" Value="#F38BA8"/>
                                            </DataTrigger>
                                            <DataTrigger Binding="{Binding Severidad}" Value="Crítico">
                                                <Setter TargetName="rowLinea" Property="Background" Value="#331419"/>
                                                <Setter TargetName="txtLinea" Property="Foreground" Value="#FF5555"/>
                                                <Setter TargetName="txtLinea" Property="FontWeight" Value="Bold"/>
                                            </DataTrigger>
                                            <DataTrigger Binding="{Binding Severidad}" Value="Advertencia">
                                                <Setter TargetName="rowLinea" Property="Background" Value="#2A2215"/>
                                                <Setter TargetName="txtLinea" Property="Foreground" Value="#FAB387"/>
                                            </DataTrigger>
                                            <DataTrigger Binding="{Binding Severidad}" Value="Información">
                                                <Setter TargetName="txtLinea" Property="Foreground" Value="#BAC2DE"/>
                                            </DataTrigger>
                                        </DataTemplate.Triggers>
                                    </DataTemplate>
                                </ItemsControl.ItemTemplate>
                        </ItemsControl>
                    </Border>

                    <!-- Barra inferior -->
                    <Border Grid.Row="3" Background="#181825" Padding="12,8">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBlock x:Name="txtRutaSalidaPanther" Grid.Column="0"
                                       Foreground="#6C7086" FontSize="11" VerticalAlignment="Center"
                                       TextTrimming="CharacterEllipsis"/>
                            <StackPanel Grid.Column="1" Orientation="Horizontal">
                                <Button x:Name="btnCicloCompletoPanther" Content="▶ Ciclo automático completo"
                                        Style="{StaticResource BtnAccion}" Margin="0,0,8,0"/>
                                <Button x:Name="btnGenerarReportesPanther" Content="📋 Generar reportes"
                                        Style="{StaticResource BtnPrimary}"/>
                            </StackPanel>
                        </Grid>
                    </Border>
                </Grid>

                <!-- ══ PANEL: CARPETA DE REPORTES ══ -->
                <Grid x:Name="panelCarpeta" Visibility="Collapsed">
                    <StackPanel Margin="24" VerticalAlignment="Center" HorizontalAlignment="Center">
                        <TextBlock Text="📂 Carpeta de Reportes" Foreground="#89B4FA" FontSize="18" FontWeight="Bold"
                                   HorizontalAlignment="Center" Margin="0,0,0,16"/>
                        <TextBlock x:Name="txtRutaCarpeta" TextWrapping="Wrap" Foreground="#BAC2DE" FontSize="13"
                                   HorizontalAlignment="Center" TextAlignment="Center" Margin="0,0,0,20"/>
                        <Button x:Name="btnAbrirCarpetaPanel" Content="📁 Abrir carpeta en Explorador"
                                Style="{StaticResource BtnAccion}" HorizontalAlignment="Center" Padding="20,10"/>
                    </StackPanel>
                </Grid>

            </Grid>
        </Grid>
    </Grid>
</Window>
'@

    # Cargar ventana XAML usando Parse() con string directo
    try {
        $ventana = Import-XamlVentana -Xaml $xamlPrincipal
    } catch {
        [System.Windows.Forms.MessageBox]::Show(
            "Error al cargar la interfaz gráfica: $($_.Exception.Message)`n`nSe iniciará el modo CLI.",
            "Error GUI — $script:NOMBRE_APP", 'OK', 'Error'
        ) | Out-Null
        Start-ModoCLI
        return
    }

    # ---- Referencias a controles ----
    $txtBadgeAdmin    = $ventana.FindName('txtBadgeAdmin')
    $txtDestino       = $ventana.FindName('txtDestino')
    $btnCicloCompleto = $ventana.FindName('btnCicloCompleto')
    $btnAbrirCarpeta  = $ventana.FindName('btnAbrirCarpeta')
    $btnAbrirHtml     = $ventana.FindName('btnAbrirHtml')
    $navResumen       = $ventana.FindName('navResumen')
    $navEventos       = $ventana.FindName('navEventos')
    $navPanther       = $ventana.FindName('navPanther')
    $navCarpeta       = $ventana.FindName('navCarpeta')
    $panelResumen     = $ventana.FindName('panelResumen')
    $panelPanther     = $ventana.FindName('panelPanther')
    $panelCarpeta     = $ventana.FindName('panelCarpeta')
    $panelEventos     = $ventana.FindName('panelEventos')
    foreach ($n in 'txtKpiEventos','txtKpiEventosSub','txtKpiErrores','txtKpiLogs','txtKpiCodigo','txtKpiCodigoSub','txtCodigosDetectados','icCategorias','txtCategoriasVacio','icEventosCriticos','txtSinErroresEventos','txtRecomendaciones','txtFuentes','btnVerEventos') {
        Set-Variable -Name $n -Value $ventana.FindName($n)
    }
    $txtDiagTitulo    = $ventana.FindName('txtDiagTitulo')
    $txtDiagDesc      = $ventana.FindName('txtDiagDesc')
    $txtDiagConfianza = $ventana.FindName('txtDiagConfianza')
    $lvEventos        = $ventana.FindName('lvEventos')
    $txtInspector     = $ventana.FindName('txtInspector')
    $btnCopiarDetalle = $ventana.FindName('btnCopiarDetalle')
    $txtBuscarEventos = $ventana.FindName('txtBuscarEventos')
    $cmbSeveridad     = $ventana.FindName('cmbSeveridad')
    $txtCodigoFiltro  = $ventana.FindName('txtCodigoFiltro')
    $btnGenerarReportes = $ventana.FindName('btnGenerarReportes')
    $icLineasLog      = $ventana.FindName('icLineasLog')
    $txtBuscarPanther = $ventana.FindName('txtBuscarPanther')
    $cmbGravedad      = $ventana.FindName('cmbGravedad')
    $txtCodigoPanther = $ventana.FindName('txtCodigoPanther')
    $tglSoloErrores   = $ventana.FindName('tglSoloErrores')
    $txtRutaSalidaPanther = $ventana.FindName('txtRutaSalidaPanther')
    $btnCicloCompletoPanther = $ventana.FindName('btnCicloCompletoPanther')
    $btnGenerarReportesPanther = $ventana.FindName('btnGenerarReportesPanther')
    $txtRutaCarpeta   = $ventana.FindName('txtRutaCarpeta')
    $btnAbrirCarpetaPanel = $ventana.FindName('btnAbrirCarpetaPanel')
    $rbPantherBT      = $ventana.FindName('rbPantherBT')
    $rbRollback       = $ventana.FindName('rbRollback')
    $rbPantherFallback = $ventana.FindName('rbPantherFallback')
    $tabSetupErr      = $ventana.FindName('tabSetupErr')
    $tabSetupAct      = $ventana.FindName('tabSetupAct')
    $btnGenerarReportes2 = $ventana.FindName('btnGenerarReportesPanther')

    # Inicializar valores
    $txtBadgeAdmin.Text = "Admin · $badgeMotor"
    $txtDestino.Text    = "Destino: $rutaRel"
    $txtRutaSalidaPanther.Text = "Ruta de salida: $rutaRel"
    $txtRutaCarpeta.Text = $script:RutaReporteActual

    # ---- Variables de estado GUI ----
    $script:LogPantherCargado = $null
    $script:CacheFallback = @{}
    $script:TabActiva = 'setuperr'

    # ---- Función: actualizar diagnóstico en banner ----
    $actualizarBannerDiag = {
        param($diag)
        if ($diag) {
            $txtDiagTitulo.Text    = "Categoría sugerida: $($diag.CausaPrincipal)"
            $txtDiagDesc.Text      = $diag.Descripcion
            $txtDiagConfianza.Text = if ($diag.Evidencia) { $diag.Evidencia.Nivel } else { "Evidencia: $($diag.NivelConfianza)" }
            if ($diag.Evidencia) {
                $txtDiagDesc.Text += "`nConservar archivos y aplicaciones: $($diag.Evidencia.Conservar)"
            }
        }

        $eventos = @($script:DatosEventos)
        $criticos = @($eventos | Where-Object { $_.Nivel -in 'Crítico','Error' })
        $advert   = @($eventos | Where-Object { $_.Nivel -eq 'Advertencia' })
        $txtKpiEventos.Text    = "$($eventos.Count)"
        $txtKpiEventosSub.Text = "$($advert.Count) advertencias"
        $txtKpiErrores.Text    = "$($criticos.Count)"

        $info = $script:LogPantherCargado
        if ($info) {
            $conErr = @(@($info.LineasSetupErr) + @($info.LineasSetupAct) + @($info.LineasRollback) | Where-Object { $_ -and $_.Severidad -in 'Error','Crítico' })
            $nLog = $conErr.Count
            $txtKpiLogs.Text = "$nLog"
        }

        $codigos = @()
        if ($diag -and $diag.CodigosDetectados) { $codigos = @("$(@($diag.CodigosDetectados) -join ',')" -split '[,\s]+' | Where-Object { $_ }) }
        $codigoPrincipal = $null
        if ($diag -and $diag.CodigoError) {
            $m = @("$($diag.CodigoError)" -split '[,\s]+' | Where-Object { $_ -match '^0x' -and $_ -notmatch '^0x0+$' })
            if ($m.Count) { $codigoPrincipal = $m[0] }
        }
        if (-not $codigoPrincipal) {
            $m = @($codigos | Where-Object { "$_" -notmatch '^0x0+$' })
            if ($m.Count) { $codigoPrincipal = $m[0] }
        }
        $txtKpiCodigo.Text = if ($codigoPrincipal) { $codigoPrincipal } else { '—' }
        $ctxPrincipal = Get-ContextoCodigoError $codigoPrincipal
        $txtKpiCodigoSub.Text = if ($ctxPrincipal) { $ctxPrincipal.Nombre } else { 'más frecuente' }
        $lineasCod = foreach ($c in ($codigos | Where-Object { $_ -notmatch '^0x0+$' } | Select-Object -Unique -First 8)) {
            $x = Get-ContextoCodigoError $c
            "$c — $($x.Nombre)`n   $($x.Motivo)"
        }
        $txtCodigosDetectados.Text = if ($lineasCod) { @($lineasCod) -join "`n" } else { '—' }

        $items = [System.Collections.Generic.List[PSObject]]::new()
        if ($diag -and $diag.CategoriasDetectadas) {
            $max = ($diag.CategoriasDetectadas.Values | Measure-Object -Maximum).Maximum
            if (-not $max) { $max = 1 }
            foreach ($k in ($diag.CategoriasDetectadas.GetEnumerator() | Sort-Object Value -Descending)) {
                $items.Add([pscustomobject]@{
                    Nombre   = [string]$k.Key
                    Etiqueta = "$($k.Value) pts"
                    Ancho    = [double][math]::Max(4, 260 * $k.Value / $max)
                })
            }
        }
        $icCategorias.ItemsSource = $items
        $txtCategoriasVacio.Visibility = if ($items.Count) { 'Collapsed' } else { 'Visible' }

        $recientes = @($criticos | Select-Object -First 8)
        $icEventosCriticos.ItemsSource = $recientes
        $txtSinErroresEventos.Visibility = if ($recientes.Count) { 'Collapsed' } else { 'Visible' }
        if ($eventos.Count -gt 0 -and -not $recientes.Count) { $txtSinErroresEventos.Text = 'No hay errores ni eventos críticos.' }

        if ($diag) {
            $motivo = if ($ctxPrincipal -and $ctxPrincipal.Conocido) { "`n2. Motivo del código ${codigoPrincipal}: $($ctxPrincipal.Motivo)" } else { "`n2. Consulte los eventos críticos y los logs de Panther/Rollback para el detalle." }
            $txtRecomendaciones.Text = "1. Causa principal: $($diag.CausaPrincipal).$motivo`n3. Genere los reportes para compartirlos o guardarlos."
        }
        $txtFuentes.Text = "Eventos: Microsoft-Windows-WindowsUpdateClient`nLogs: Panther / Rollback`nReportes: $($script:RutaReporteActual)"
    }

    # ---- Función: cargar eventos en ListView ----
    $cargarEventosEnLV = {
        param($lista)
        $lvEventos.Items.Clear()
        foreach ($ev in $lista) {
            $lvEventos.Items.Add($ev) | Out-Null
        }
    }

    # ---- Función: filtrar eventos ----
    $filtrarEventos = {
        $textoBuscar  = $txtBuscarEventos.Text.Trim()
        # FIX 2: sin ?. — PS 5.1 compatible
        $selSev       = $cmbSeveridad.SelectedItem -as [System.Windows.Controls.ComboBoxItem]
        $severidad    = if ($selSev) { $selSev.Content } else { '' }
        $codigoFiltro = $txtCodigoFiltro.Text.Trim()

        $lista = $script:DatosEventos | Where-Object {
            $cumpleTexto = $true
            $cumpleSev   = $true
            $cumpleCodigo = $true

            if ($textoBuscar -and $textoBuscar -ne 'Buscar eventos o patrones...') {
                $cumpleTexto = $_.Mensaje -match [regex]::Escape($textoBuscar) -or $_.MensajeCompleto -match [regex]::Escape($textoBuscar)
            }
            if ($severidad -and $severidad -notin 'Severidad: Todos','') {
                $cumpleSev = $_.Nivel -eq $severidad
            }
            if ($codigoFiltro -and $codigoFiltro -ne '0xC1900101') {
                $cumpleCodigo = $_.CodigoError -eq $codigoFiltro -or $_.Mensaje -match [regex]::Escape($codigoFiltro)
            }
            $cumpleTexto -and $cumpleSev -and $cumpleCodigo
        }

        & $cargarEventosEnLV $lista
    }

    # ---- Función: cargar líneas en visor Panther ----
    $cargarLineasPanther = {
        param([array]$lineas)

        $icLineasLog.ItemsSource = $null
        $coleccion = [System.Collections.ObjectModel.ObservableCollection[PSObject]]::new()

        $textoBuscar  = $txtBuscarPanther.Text.Trim()
        # FIX 2: sin ?. — PS 5.1 compatible
        $selGrav      = $cmbGravedad.SelectedItem -as [System.Windows.Controls.ComboBoxItem]
        $gravedad     = if ($selGrav) { $selGrav.Content } else { '' }
        $codigoPanther = $txtCodigoPanther.Text.Trim()
        $soloErrores  = $tglSoloErrores.IsChecked

        foreach ($l in $lineas) {
            $mostrar = $true
            if ($soloErrores -and $l.Severidad -notin 'Error','Crítico') { $mostrar = $false }
            if ($textoBuscar -and $textoBuscar -ne 'Buscar...') {
                if ($l.Texto -notmatch [regex]::Escape($textoBuscar)) { $mostrar = $false }
            }
            if ($gravedad -and $gravedad -notin 'Gravedad: Todos','') {
                if ($l.Severidad -ne $gravedad) { $mostrar = $false }
            }
            if ($codigoPanther -and $codigoPanther -ne '0xC1900101') {
                if ($l.CodigoError -ne $codigoPanther -and $l.Texto -notmatch [regex]::Escape($codigoPanther)) { $mostrar = $false }
            }
            if ($mostrar) { $coleccion.Add($l) | Out-Null }
        }

        $icLineasLog.ItemsSource = $coleccion
    }

    # ---- Tareas pesadas: se ejecutan en segundo plano con diálogo modal de progreso ----
    $funcionesTarea = @('New-RutaReporte','Get-RutaReporteRelativa','Invoke-EscaneoEventos','Get-RutaLogActiva',
                        'Read-LogPantherStreaming','Invoke-AnalisisPantherRollback','Invoke-DiagnosticoRollback','Export-Reportes',
                        'ConvertTo-JsonTexto','ConvertTo-ValorCodigo','Get-ContextoCodigoError','New-ReporteHtml',
                        'Get-EvidenciaActualizacion','Get-ComprobacionesEquipo','Format-EvidenciaActualizacion')
    $variablesTarea = {
        param($eventos)
        @{
            NOMBRE_APP = $script:NOMBRE_APP; VERSION_APP = $script:VERSION_APP; TITULO_APP = $script:TITULO_APP
            RUTAS_PANTHER = $script:RUTAS_PANTHER; RUTAS_ROLLBACK = $script:RUTAS_ROLLBACK
            PATRONES_ROLLBACK = $script:PATRONES_ROLLBACK
            CATALOGO_CODIGOS = $script:CATALOGO_CODIGOS; INDICE_CODIGOS = $null
            MotorPS = $script:MotorPS; EsFallback51 = $script:EsFallback51
            RutaReporteActual = $script:RutaReporteActual; DiagnosticoActual = $script:DiagnosticoActual
            DatosEventos = $eventos
            DatosLineasLog = [System.Collections.Generic.List[PSObject]]::new()
        }
    }

    $scriptCiclo = @'
$Progreso.Pct = 5;  $Progreso.Texto = 'Escaneando eventos de Windows Update...'
Invoke-EscaneoEventos | Out-Null
$Progreso.Pct = 35; $Progreso.Texto = 'Analizando logs Panther y Rollback...'
$info = Invoke-AnalisisPantherRollback
$Progreso.Pct = 60; $Progreso.Texto = 'Ejecutando diagnóstico automático...'
$diag = Invoke-DiagnosticoRollback -Eventos $script:DatosEventos -LineasSetupErr $info.LineasSetupErr -LineasSetupAct $info.LineasSetupAct -LineasRollback $info.LineasRollback -Evidencia (Get-EvidenciaActualizacion -Eventos $script:DatosEventos)
$Progreso.Pct = 75; $Progreso.Texto = 'Generando reportes...'
Export-Reportes -RutaDestino $RutaReporteActual -InfoLog $info | Out-Null
$Progreso.Pct = 100; $Progreso.Texto = 'Completado'
@{ Eventos = $script:DatosEventos; Info = $info; Diag = $diag }
'@

    $scriptPanther = @'
$Progreso.Pct = 10; $Progreso.Texto = 'Leyendo logs Panther y Rollback...'
$info = Invoke-AnalisisPantherRollback
$Progreso.Pct = 100; $Progreso.Texto = 'Completado'
@{ Info = $info }
'@

    $scriptReportes = @'
$Progreso.Pct = 10; $Progreso.Texto = 'Generando reportes...'
Export-Reportes -RutaDestino $RutaReporteActual | Out-Null
$Progreso.Pct = 100; $Progreso.Texto = 'Completado'
@{ Ok = $true }
'@

    $mostrarErrorTarea = {
        param([string]$mensaje)
        [System.Windows.MessageBox]::Show("La operación falló: $mensaje", "Error — $script:NOMBRE_APP", 'OK', 'Error') | Out-Null
    }

    $aplicarInfoLog = {
        param($infoLog)
        $script:LogPantherCargado = $infoLog
        $script:DatosLineasLog.Clear()
        foreach ($l in $infoLog.LineasSetupErr) { $script:DatosLineasLog.Add($l) }
        foreach ($l in $infoLog.LineasSetupAct) { $script:DatosLineasLog.Add($l) }
        foreach ($l in $infoLog.LineasRollback)  { $script:DatosLineasLog.Add($l) }
    }

    # ---- Función: ejecutar ciclo completo ----
    $ejecutarCicloCompleto = {
        $vars = & $variablesTarea ([System.Collections.Generic.List[PSObject]]::new())
        $r = Invoke-TareaConProgreso -Owner $ventana -Titulo 'Analizando actualización...' `
            -Script $scriptCiclo -Variables $vars -Funciones $funcionesTarea
        if ($r.Error -or -not $r.Resultado) {
            & $mostrarErrorTarea $(if ($r.Error) { $r.Error } else { 'sin resultado' })
            return
        }
        $res = $r.Resultado
        $script:DatosEventos.Clear()
        foreach ($ev in $res.Eventos) { $script:DatosEventos.Add($ev) }
        & $cargarEventosEnLV $script:DatosEventos
        & $aplicarInfoLog $res.Info
        $script:DiagnosticoActual = $res.Diag
        & $actualizarBannerDiag $res.Diag

        $lineasActivas = if ($script:TabActiva -eq 'setuperr') { $res.Info.LineasSetupErr } else { $res.Info.LineasSetupAct }
        & $cargarLineasPanther $lineasActivas
        $txtRutaCarpeta.Text = $script:RutaReporteActual
    }

    # ---- Navegación entre paneles ----
    $mostrarPanel = {
        param([string]$nombre)
        $panelResumen.Visibility = 'Collapsed'
        $panelEventos.Visibility = 'Collapsed'
        $panelPanther.Visibility = 'Collapsed'
        $panelCarpeta.Visibility = 'Collapsed'
        switch ($nombre) {
            'resumen'  { $panelResumen.Visibility = 'Visible' }
            'eventos'  { $panelEventos.Visibility = 'Visible' }
            'panther'  { $panelPanther.Visibility = 'Visible' }
            'carpeta'  { $panelCarpeta.Visibility = 'Visible' }
        }
    }

    # ---- Eventos de navegación ----
    $navResumen.Add_Click({ & $mostrarPanel 'resumen' })
    $navEventos.Add_Click({ & $mostrarPanel 'eventos' })
    $btnVerEventos.Add_Click({ & $mostrarPanel 'eventos' })
    $navPanther.Add_Click({
        & $mostrarPanel 'panther'
        if (-not $script:LogPantherCargado) {
            $vars = & $variablesTarea ([System.Collections.Generic.List[PSObject]]::new())
            $r = Invoke-TareaConProgreso -Owner $ventana -Titulo 'Leyendo logs de Panther...' `
                -Script $scriptPanther -Variables $vars -Funciones $funcionesTarea
            if ($r.Error -or -not $r.Resultado) {
                & $mostrarErrorTarea $(if ($r.Error) { $r.Error } else { 'sin resultado' })
                return
            }
            & $aplicarInfoLog $r.Resultado.Info
            & $actualizarBannerDiag $script:DiagnosticoActual
            & $cargarLineasPanther $r.Resultado.Info.LineasSetupErr
        }
    })
    $navCarpeta.Add_Click({
        & $mostrarPanel 'carpeta'
        $txtRutaCarpeta.Text = $script:RutaReporteActual
    })

    # ---- Botones principales ----
    $btnCicloCompleto.Add_Click($ejecutarCicloCompleto)
    $btnCicloCompletoPanther.Add_Click($ejecutarCicloCompleto)

    $btnAbrirCarpeta.Add_Click({
        if ($script:RutaReporteActual -and (Test-Path $script:RutaReporteActual)) {
            Start-Process 'explorer.exe' -ArgumentList $script:RutaReporteActual
        }
    })
    $btnAbrirHtml.Add_Click({
        $html = if ($script:RutaReporteActual) { Join-Path $script:RutaReporteActual 'Informe_Unificado.html' }
        if ($html -and (Test-Path $html)) {
            Start-Process $html
        } else {
            [System.Windows.MessageBox]::Show("Aún no hay informe HTML. Ejecute el ciclo automático o 'Generar reportes'.", $script:NOMBRE_APP, 'OK', 'Information') | Out-Null
        }
    })
    $btnAbrirCarpetaPanel.Add_Click({
        if ($script:RutaReporteActual -and (Test-Path $script:RutaReporteActual)) {
            Start-Process 'explorer.exe' -ArgumentList $script:RutaReporteActual
        }
    })

    $accionGenerarReportes = {
        $vars = & $variablesTarea $script:DatosEventos
        $r = Invoke-TareaConProgreso -Owner $ventana -Titulo 'Generando reportes...' `
            -Script $scriptReportes -Variables $vars -Funciones $funcionesTarea
        if ($r.Error -or -not $r.Resultado) {
            & $mostrarErrorTarea $(if ($r.Error) { $r.Error } else { 'sin resultado' })
            return
        }
        [System.Windows.MessageBox]::Show(
            "Reportes generados correctamente en:`n$script:RutaReporteActual",
            "Reportes generados — $script:NOMBRE_APP",
            'OK', 'Information'
        ) | Out-Null
    }
    $btnGenerarReportes.Add_Click($accionGenerarReportes)
    $btnGenerarReportesPanther.Add_Click($accionGenerarReportes)

    # ---- Selección de evento en ListView ----
    $lvEventos.Add_SelectionChanged({
        $ev = $lvEventos.SelectedItem
        if ($ev) {
            $txtInspector.Text = @"
Hora         : $($ev.HoraStr)
ID de Evento : $($ev.IDEvento)
Severidad    : $($ev.Nivel)
Proveedor    : $($ev.Proveedor)
Código Error : $($ev.CodigoError)

Mensaje completo:
$($ev.MensajeCompleto)
"@
        }
    })

    # ---- Copiar detalle ----
    $btnCopiarDetalle.Add_Click({
        if ($txtInspector.Text) {
            [System.Windows.Clipboard]::SetText($txtInspector.Text)
        }
    })

    # ---- Filtros de eventos (en tiempo real, con retardo para no congelar al teclear) ----
    $nuevoDebounce = {
        param([scriptblock]$accion)
        $t = New-Object System.Windows.Threading.DispatcherTimer
        $t.Interval = [TimeSpan]::FromMilliseconds(300)
        $t.Add_Tick({ $t.Stop(); & $accion }.GetNewClosure())
        return $t
    }
    $debounceEventos = & $nuevoDebounce $filtrarEventos
    $solicitarFiltroEventos = { $debounceEventos.Stop(); $debounceEventos.Start() }
    $txtBuscarEventos.Add_TextChanged($solicitarFiltroEventos)
    $cmbSeveridad.Add_SelectionChanged($solicitarFiltroEventos)
    $txtCodigoFiltro.Add_TextChanged($solicitarFiltroEventos)

    # ---- Filtros Panther ----
    $obtenerLineasOrigenPanther = {
        if ($rbRollback.IsChecked) {
            if ($script:LogPantherCargado) { return $script:LogPantherCargado.LineasRollback }
            return @()
        }
        if ($rbPantherFallback.IsChecked) {
            $rutaFb = 'C:\Windows\Panther'
            $arch = if ($script:TabActiva -eq 'setuperr') { 'setuperr.log' } else { 'setupact.log' }
            $rutaCompleta = Join-Path $rutaFb $arch
            if (Test-Path $rutaCompleta) {
                $maxL = if ($script:TabActiva -eq 'setuperr') { 5000 } else { 10000 }
                if (-not $script:CacheFallback.ContainsKey($rutaCompleta)) {
                    $scriptLeer = '$Progreso.Pct = 10; $Progreso.Texto = "Leyendo $RutaLog..."; , (Read-LogPantherStreaming -RutaArchivo $RutaLog -MaxLineas $MaxLineas)'
                    $r = Invoke-TareaConProgreso -Owner $ventana -Titulo 'Leyendo log...' -Script $scriptLeer `
                        -Variables @{ RutaLog = $rutaCompleta; MaxLineas = $maxL } -Funciones @('Read-LogPantherStreaming')
                    if ($r.Error -or -not $r.Resultado) {
                        & $mostrarErrorTarea $(if ($r.Error) { $r.Error } else { 'sin resultado' })
                        return @()
                    }
                    $script:CacheFallback[$rutaCompleta] = $r.Resultado
                }
                return $script:CacheFallback[$rutaCompleta]
            }
            return @()
        }
        if ($script:LogPantherCargado) {
            if ($script:TabActiva -eq 'setuperr') { return $script:LogPantherCargado.LineasSetupErr }
            return $script:LogPantherCargado.LineasSetupAct
        }
        return @()
    }

    $filtrarPantherAhora = {
        $lineasActivas = & $obtenerLineasOrigenPanther
        & $cargarLineasPanther $lineasActivas
    }
    $debouncePanther = & $nuevoDebounce $filtrarPantherAhora
    $solicitarFiltroPanther = { $debouncePanther.Stop(); $debouncePanther.Start() }
    $txtBuscarPanther.Add_TextChanged($solicitarFiltroPanther)
    $cmbGravedad.Add_SelectionChanged($solicitarFiltroPanther)
    $txtCodigoPanther.Add_TextChanged($solicitarFiltroPanther)
    $tglSoloErrores.Add_Checked($filtrarPantherAhora)
    $tglSoloErrores.Add_Unchecked($filtrarPantherAhora)
    $rbPantherBT.Add_Checked($filtrarPantherAhora)
    $rbRollback.Add_Checked($filtrarPantherAhora)
    $rbPantherFallback.Add_Checked($filtrarPantherAhora)

    # ---- Tabs setuperr/setupact ----
    $tabSetupErr.Add_MouseLeftButtonUp({
        $script:TabActiva = 'setuperr'
        $tabSetupErr.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#313244')
        $tabSetupAct.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#45475A')
        & $filtrarPantherAhora
    })
    $tabSetupAct.Add_MouseLeftButtonUp({
        $script:TabActiva = 'setupact'
        $tabSetupAct.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#313244')
        $tabSetupErr.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString('#45475A')
        & $filtrarPantherAhora
    })

    # ---- Mostrar ventana ----
    $ventana.ShowDialog() | Out-Null
}

# ============================================================
# REGIÓN: POPUP INICIAL DE SELECCIÓN DE UI
# ============================================================
function Show-PopupSeleccionUI {
    # Intentar mostrar popup WPF; fallback a consola si falla
    try {
        Add-Type -AssemblyName PresentationFramework
        Add-Type -AssemblyName PresentationCore

        [string]$xamlPopup = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Win10UP2Win11advisor — Seleccionar modo"
        Width="440" Height="300" ResizeMode="NoResize"
        WindowStartupLocation="CenterScreen"
        Background="#1E1E2E" Foreground="#CDD6F4">
    <Grid Margin="24">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- Logo / Título -->
        <StackPanel Grid.Row="0" HorizontalAlignment="Center" Margin="0,0,0,16">
            <TextBlock Text="Win10UP2Win11advisor" Foreground="#89B4FA"
                       FontSize="18" FontWeight="Bold" HorizontalAlignment="Center"/>
            <TextBlock Text="Asistente de Diagnóstico de Actualización" Foreground="#6C7086"
                       FontSize="12" HorizontalAlignment="Center" Margin="0,4,0,0"/>
            <Border Background="#1E6940" CornerRadius="10" Padding="10,3" Margin="0,8,0,0" HorizontalAlignment="Center">
                <TextBlock x:Name="txtMotorBadge" Text="⬤  Admin · pwsh.exe"
                           Foreground="#A6E3A1" FontSize="11" FontWeight="SemiBold"/>
            </Border>
        </StackPanel>

        <TextBlock Grid.Row="1" Text="Seleccione el modo de interfaz:"
                   Foreground="#BAC2DE" FontSize="13" HorizontalAlignment="Center" Margin="0,0,0,16"/>

        <!-- Botones de selección -->
        <Grid Grid.Row="2">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="16"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>

            <Button x:Name="btnGUI" Grid.Column="0">
                <Button.Template>
                    <ControlTemplate TargetType="Button">
                        <Border Background="#313244" BorderBrush="#89B4FA" BorderThickness="2"
                                CornerRadius="8" Padding="12,16" Cursor="Hand">
                            <StackPanel HorizontalAlignment="Center">
                                <TextBlock Text="🖥" FontSize="28" HorizontalAlignment="Center"/>
                                <TextBlock Text="Modo GUI" Foreground="#89B4FA" FontSize="14"
                                           FontWeight="Bold" HorizontalAlignment="Center" Margin="0,8,0,0"/>
                                <TextBlock Text="Interfaz visual" Foreground="#6C7086" FontSize="11"
                                           HorizontalAlignment="Center" Margin="0,2,0,0"/>
                            </StackPanel>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter Property="Background" Value="#45475A"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Button.Template>
            </Button>

            <Button x:Name="btnCLI" Grid.Column="2">
                <Button.Template>
                    <ControlTemplate TargetType="Button">
                        <Border Background="#313244" BorderBrush="#A6E3A1" BorderThickness="2"
                                CornerRadius="8" Padding="12,16" Cursor="Hand">
                            <StackPanel HorizontalAlignment="Center">
                                <TextBlock Text="⌨" FontSize="28" HorizontalAlignment="Center"/>
                                <TextBlock Text="Modo CLI" Foreground="#A6E3A1" FontSize="14"
                                           FontWeight="Bold" HorizontalAlignment="Center" Margin="0,8,0,0"/>
                                <TextBlock Text="Consola interactiva" Foreground="#6C7086" FontSize="11"
                                           HorizontalAlignment="Center" Margin="0,2,0,0"/>
                            </StackPanel>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter Property="Background" Value="#45475A"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Button.Template>
            </Button>
        </Grid>

        <TextBlock Grid.Row="3" Text="Sesión con privilegios de Administrador activa"
                   Foreground="#45475A" FontSize="10" HorizontalAlignment="Center" Margin="0,12,0,0"/>
    </Grid>
</Window>
'@

        $popup = Import-XamlVentana -Xaml $xamlPopup

        $txtMotorBadge = $popup.FindName('txtMotorBadge')
        $btnGUI  = $popup.FindName('btnGUI')
        $btnCLI  = $popup.FindName('btnCLI')

        $txtMotorBadge.Text = "⬤  Admin · $($script:MotorPS)$(if($script:EsFallback51){' (fallback 5.1)'})"

        $script:EleccionUI = $null

        $btnGUI.Add_Click({
            $script:EleccionUI = 'GUI'
            $popup.Close()
        })
        $btnCLI.Add_Click({
            $script:EleccionUI = 'CLI'
            $popup.Close()
        })

        $popup.ShowDialog() | Out-Null
        return $script:EleccionUI

    } catch {
        # Fallback a selección por consola
        Write-Host ""
        Write-Host "  Win10UP2Win11advisor — Seleccionar modo" -ForegroundColor Cyan
        Write-Host "  ─────────────────────────────────────────" -ForegroundColor DarkCyan
        Write-Host "  [1] Modo GUI (Interfaz visual)" -ForegroundColor Blue
        Write-Host "  [2] Modo CLI (Consola interactiva)" -ForegroundColor Green
        Write-Host ""
        Write-Host "  Seleccione [1] o [2]: " -ForegroundColor Yellow -NoNewline
        $resp = Read-Host
        return if ($resp -eq '1') { 'GUI' } else { 'CLI' }
    }
}

# ============================================================
# REGIÓN: PUNTO DE ENTRADA PRINCIPAL
# ============================================================

# Detectar motor
Get-MotorPowerShell | Out-Null

# Verificar y elevar privilegios
if (($ModoUI -ne 'Diagnostico' -or -not $CarpetaLogs) -and -not (Test-EsAdministrador)) {
    # Intentar auto-elevación
    $elevado = Invoke-AutoElevacion -ModoUI $ModoUI -Opciones @{
        CarpetaLogs = $CarpetaLogs; Medio = $Medio; InformeAnterior = $InformeAnterior
        Destino = $Destino; Anonimizar = $Anonimizar
    }
    if (-not $elevado) {
        # La instancia sin privilegios debe terminar
        exit 0
    }
}

# Ya somos Administrador — mostrar popup de selección si no se especificó modo
if ([string]::IsNullOrEmpty($ModoUI)) {
    $ModoUI = Show-PopupSeleccionUI
}

# Lanzar la interfaz elegida
switch ($ModoUI) {
    'Diagnostico' {
        if ($CarpetaLogs -and -not (Test-Path -LiteralPath $CarpetaLogs -PathType Container)) {
            throw "Carpeta de logs no válida: $CarpetaLogs"
        }
        $evidencia = Get-EvidenciaActualizacion -Carpeta $CarpetaLogs -Medio $Medio -InformeAnterior $InformeAnterior -Anonimizar:$Anonimizar
        if (-not $Destino) { $Destino = New-RutaReporte }
        New-Item -ItemType Directory -Path $Destino -Force -ErrorAction Stop | Out-Null
        $txt = Join-Path $Destino 'Evidencia_Actualizacion.txt'
        Format-EvidenciaActualizacion $evidencia | Set-Content -LiteralPath $txt -Encoding UTF8 -ErrorAction Stop
        $json = Join-Path $Destino 'Evidencia_Actualizacion.json'
        $evidencia | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $json -Encoding UTF8 -ErrorAction Stop
        $infoVacia = @{ LineasSetupErr = @(); LineasSetupAct = @(); LineasRollback = @(); RutaPanther = ''; RutaRollback = ''; EsFallback = $false }
        New-ReporteHtml -RutaDestino $Destino -Fecha (Get-Date) -InfoLog $infoVacia -Evidencia $evidencia -ArchivosTxt @('Evidencia_Actualizacion.txt','Evidencia_Actualizacion.json') -OcultarRutaDestino:$Anonimizar
        $txt
        $json
    }
    'GUI' { Start-ModoGUI }
    'CLI' { Start-ModoCLI }
    default {
        # Si no se eligió nada (popup cerrado), preguntar por consola
        Write-Host "No se seleccionó modo. Iniciando CLI por defecto..." -ForegroundColor Yellow
        Start-ModoCLI
    }
}
