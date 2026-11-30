#Requires -Version 5.1
<#
.SYNOPSIS
    Win10UP2Win11advisor - Asistente de Diagnóstico de Actualización Windows 10 → Windows 11
.DESCRIPTION
    Herramienta de inspección, filtrado, correlación y diagnóstico de fallos de actualización
    y reversión automática (rollback) de Windows 10 (Pro/Home) a Windows 11 (Pro/Home).
    Solo lectura — no modifica ni elimina archivos del sistema.
.PARAMETER ModoUI
    Modo de interfaz a lanzar directamente: 'GUI' o 'CLI'.
    Si se omite, se muestra el popup de selección al arrancar.
.NOTES
    Versión     : 1.0.1
    Fecha       : 2026-11-30
    Motor       : PowerShell 7 (pwsh.exe) con fallback automático a Windows PowerShell 5.1
    Uso remoto  : irm "https://raw.githubusercontent.com/.../Win10UP2Win11advisor.ps1" | iex
#>

# FIX 1: param() al inicio del script para permitir paso de parámetros en irm | iex y -File
param(
    [ValidateSet('GUI','CLI','')]
    [string]$ModoUI = ''
)

# ============================================================
# REGIÓN: CONSTANTES Y CONFIGURACIÓN GLOBAL
# ============================================================
Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'

$script:NOMBRE_APP    = 'Win10UP2Win11advisor'
$script:VERSION_APP   = '1.0.0'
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
    'Driver/Controlador'      = @('0xC1900101', 'driver', 'DRIVER_', 'dxgkrnl', 'nvlddmkm', 'igdkmd', 'atikmpag', 'iusb3hub', 'RollbackFailure')
    'TPM/SecureBoot'          = @('TPM', 'SecureBoot', 'Secure Boot', 'tpm.sys', 'BitLocker')
    'Espacio en disco'        = @('0x80070070', 'disk space', 'espacio', 'DiskSpaceError')
    'Compatibilidad hardware'  = @('0xC1900208', 'HardBlocker', 'SoftBlocker', 'CompatibilityCheck')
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
    param([string]$ModoUI = '')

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
            if ($ev.Message -match '(0x[0-9A-Fa-f]{4,8})') {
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
        [int]$MaxLineas = 10000
    )

    $lineas = [System.Collections.Generic.List[PSObject]]::new()
    if (-not (Test-Path $RutaArchivo)) { return $lineas }

    try {
        $lector = [System.IO.StreamReader]::new($RutaArchivo, [System.Text.Encoding]::UTF8, $true, 65536)
        $numLinea = 0
        while (-not $lector.EndOfStream -and $numLinea -lt $MaxLineas) {
            $linea = $lector.ReadLine()
            $numLinea++

            # Determinar severidad de la línea
            $severidad = 'Información'
            if ($linea -match '\[ERROR\]|\berror\b|Error:|SYSPRP.*fail|RollbackFailure|Fatal' -or
                $linea -match '0x[Cc][0-9A-Fa-f]{7}|0x80[0-9A-Fa-f]{6}') {
                $severidad = 'Error'
            } elseif ($linea -match '\[WARNING\]|\[WARN\]|warning|Warning:|Advertencia') {
                $severidad = 'Advertencia'
            } elseif ($linea -match 'Rollback|ROLLBACK|rollback') {
                $severidad = 'Crítico'
            }

            # Extraer código de error
            $codigoError = ''
            if ($linea -match '(0x[0-9A-Fa-f]{4,8})') {
                $codigoError = $matches[1]
            }

            $lineas.Add([PSCustomObject]@{
                NumLinea    = $numLinea
                Texto       = $linea
                Severidad   = $severidad
                CodigoError = $codigoError
            })
        }
        $lector.Close()
        $lector.Dispose()
    } catch {
        $lineas.Add([PSCustomObject]@{
            NumLinea    = 0
            Texto       = "ERROR al leer archivo: $($_.Exception.Message)"
            Severidad   = 'Error'
            CodigoError = ''
        })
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
    '0xC1900101' = @('Fallo genérico de driver durante la actualización', 'Un controlador incompatible o corrupto provocó el rollback. Actualice o desinstale drivers (gráfica, almacenamiento, red) y desconecte periféricos USB.')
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
    '0x8007042B' = @('El proceso terminó inesperadamente', 'Un proceso de setup se cerró inesperadamente; suele ser software de seguridad o un driver. Desinstálelos temporalmente.')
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
    if (-not $Codigo) { return $null }
    $norm = $Codigo.Trim()
    if (-not $script:INDICE_CODIGOS) {
        $script:INDICE_CODIGOS = @{}
        foreach ($k in $script:CATALOGO_CODIGOS.Keys) {
            $n = ConvertTo-ValorCodigo $k
            if ($null -ne $n) { $script:INDICE_CODIGOS[[uint32]$n] = $script:CATALOGO_CODIGOS[$k] }
        }
    }
    $val = ConvertTo-ValorCodigo $norm
    if ($null -ne $val -and $script:INDICE_CODIGOS.ContainsKey([uint32]$val)) {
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
        [System.Collections.Generic.List[PSObject]]$LineasRollback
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

    # Código de error más frecuente
    if ($codigosEncontrados.Count -gt 0) {
        $codigoPrincipal = $codigosEncontrados | Group-Object | Sort-Object Count -Descending |
            Select-Object -First 1 -ExpandProperty Name
    }

    # Descripción detallada
    $descripcion = switch ($causaPrincipal) {
        'Driver/Controlador'      { "Fallo en driver o controlador de hardware durante la actualización. El sistema revertió a Windows 10 debido a un controlador incompatible o que causó inestabilidad." }
        'TPM/SecureBoot'          { "Problema con TPM 2.0 o Secure Boot. Windows 11 requiere TPM 2.0 y Secure Boot habilitado. Verificar BIOS/UEFI." }
        'Espacio en disco'        { "Espacio insuficiente en disco para completar la actualización. Se necesitan al menos 20 GB libres." }
        'Compatibilidad hardware'  { "Bloqueo de compatibilidad de hardware. El equipo no cumple uno o más requisitos de Windows 11." }
        'Error OOBE/FirstBoot'    { "Fallo durante la fase de configuración inicial (OOBE) o primer arranque de Windows 11, forzando la reversión." }
        'Error MoSetup'           { "Error en el motor de configuración (MoSetup). Puede indicar archivos de actualización corruptos o incompletos." }
        'Reversión general'       { "Proceso de reversión (rollback) detectado en los logs. La causa exacta requiere análisis adicional de los registros." }
        default                   { "No se detectó una causa clara de rollback. Es posible que los logs de actualización no estén disponibles o hayan sido eliminados." }
    }

    $nivelConfianza = if ($confianza -ge 80) { "Alta ($confianza%)" }
                      elseif ($confianza -ge 50) { "Media ($confianza%)" }
                      elseif ($confianza -gt 0)  { "Baja ($confianza%)" }
                      else                       { "Sin datos" }

    $diagnostico = [PSCustomObject]@{
        CausaPrincipal   = $causaPrincipal
        Descripcion      = $descripcion
        CodigoError      = $codigoPrincipal
        NivelConfianza   = $nivelConfianza
        PorcentajeConf   = $confianza
        CodigosDetectados = ($codigosEncontrados | Select-Object -Unique) -join ', '
        CategoriasDetectadas = $puntuaciones
        FechaAnalisis    = Get-Date
    }

    $script:DiagnosticoActual = $diagnostico
    return $diagnostico
}

# ============================================================
# REGIÓN: GENERACIÓN DE REPORTES
# ============================================================
function Export-Reportes {
    param([string]$RutaDestino)

    if (-not $RutaDestino) { $RutaDestino = New-RutaReporte }
    New-Item -ItemType Directory -Path $RutaDestino -Force | Out-Null

    $archivosGenerados = [System.Collections.Generic.List[string]]::new()
    $ahora = Get-Date

    # --- Reporte 1: Resumen de diagnóstico ---
    $rutaResumen = Join-Path $RutaDestino 'Resumen_Diagnostico.txt'

    # FIX 2: sustituir operadores ?. y ?? por sintaxis compatible con PS 5.1
    $diagCausa    = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.CausaPrincipal } else { 'No analizado' }
    $diagDesc     = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.Descripcion }    else { 'Ejecute el ciclo de análisis primero.' }
    $diagCodigo   = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.CodigoError }    else { 'N/A' }
    $diagConf     = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.NivelConfianza } else { 'N/A' }
    $diagCodigos  = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.CodigosDetectados } else { 'Ninguno' }
    $diagFecha    = if ($script:DiagnosticoActual) { $script:DiagnosticoActual.FechaAnalisis.ToString('dd/MM/yyyy HH:mm:ss') } else { 'N/A' }

    $contenidoResumen = @"
================================================================================
  WIN10UP2WIN11ADVISOR — RESUMEN DE DIAGNÓSTICO
  Fecha del análisis : $($ahora.ToString('dd/MM/yyyy HH:mm:ss'))
  Motor PowerShell   : $script:MotorPS$(if($script:EsFallback51){' (fallback 5.1)'})
  Ruta de reporte    : $RutaDestino
================================================================================

RESULTADO DEL DIAGNÓSTICO
--------------------------
Causa principal detectada : $diagCausa
Descripción               : $diagDesc
Código de error principal : $diagCodigo
Nivel de confianza        : $diagConf
Códigos detectados        : $diagCodigos
Fecha del análisis        : $diagFecha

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
    Set-Content -Path $rutaResumen -Value $contenidoResumen -Encoding UTF8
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

        foreach ($ev in $script:DatosEventos) {
            $sb.AppendLine("--- EVENTO ---") | Out-Null
            $sb.AppendLine("Hora         : $($ev.HoraStr)") | Out-Null
            $sb.AppendLine("ID de Evento : $($ev.IDEvento)") | Out-Null
            $sb.AppendLine("Severidad    : $($ev.Nivel)") | Out-Null
            $sb.AppendLine("Proveedor    : $($ev.Proveedor)") | Out-Null
            $sb.AppendLine("Código Error : $($ev.CodigoError)") | Out-Null
            $sb.AppendLine("Mensaje      :") | Out-Null
            $sb.AppendLine($ev.MensajeCompleto) | Out-Null
            $sb.AppendLine() | Out-Null
        }

        Set-Content -Path $rutaEventos -Value $sb.ToString() -Encoding UTF8
        $archivosGenerados.Add($rutaEventos)
    }

    # --- Reporte 3: Extracto de logs Panther/Rollback ---
    $infoLog = Invoke-AnalisisPantherRollback
    if ($infoLog.LineasSetupErr.Count -gt 0 -or $infoLog.LineasSetupAct.Count -gt 0 -or $infoLog.LineasRollback.Count -gt 0) {

        # setuperr.log
        if ($infoLog.LineasSetupErr.Count -gt 0) {
            $rutaSetupErr = Join-Path $RutaDestino 'Panther_setuperr.txt'
            $sb2 = [System.Text.StringBuilder]::new()
            $sb2.AppendLine("=== setuperr.log — Ruta: $($infoLog.RutaPanther) $(if($infoLog.EsFallback){'[FALLBACK]'}) ===") | Out-Null
            foreach ($l in $infoLog.LineasSetupErr) {
                $sb2.AppendLine("[$($l.NumLinea.ToString().PadLeft(6))] [$($l.Severidad.PadRight(12))] $($l.Texto)") | Out-Null
            }
            Set-Content -Path $rutaSetupErr -Value $sb2.ToString() -Encoding UTF8
            $archivosGenerados.Add($rutaSetupErr)
        }

        # setupact.log
        if ($infoLog.LineasSetupAct.Count -gt 0) {
            $rutaSetupAct = Join-Path $RutaDestino 'Panther_setupact.txt'
            $sb3 = [System.Text.StringBuilder]::new()
            $sb3.AppendLine("=== setupact.log — Ruta: $($infoLog.RutaPanther) $(if($infoLog.EsFallback){'[FALLBACK]'}) ===") | Out-Null
            foreach ($l in $infoLog.LineasSetupAct) {
                $sb3.AppendLine("[$($l.NumLinea.ToString().PadLeft(6))] [$($l.Severidad.PadRight(12))] $($l.Texto)") | Out-Null
            }
            Set-Content -Path $rutaSetupAct -Value $sb3.ToString() -Encoding UTF8
            $archivosGenerados.Add($rutaSetupAct)
        }

        # Rollback logs
        if ($infoLog.LineasRollback.Count -gt 0) {
            $rutaRollback = Join-Path $RutaDestino 'Rollback_Logs.txt'
            $sb4 = [System.Text.StringBuilder]::new()
            $sb4.AppendLine("=== Logs de Rollback — Ruta: $($infoLog.RutaRollback) ===") | Out-Null
            foreach ($l in $infoLog.LineasRollback) {
                $sb4.AppendLine("[$($l.NumLinea.ToString().PadLeft(6))] [$($l.Severidad.PadRight(12))] $($l.Texto)") | Out-Null
            }
            Set-Content -Path $rutaRollback -Value $sb4.ToString() -Encoding UTF8
            $archivosGenerados.Add($rutaRollback)
        }
    }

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

    Write-Host ""
    Write-Host "  ╔══════════════════════════════════════════════════════════════════════╗" -ForegroundColor Yellow
    Write-Host "  ║            RESULTADO DEL ANÁLISIS DE ROLLBACK                       ║" -ForegroundColor Yellow
    Write-Host "  ╠══════════════════════════════════════════════════════════════════════╣" -ForegroundColor Yellow
    Write-Host "  ║  Causa detectada   : $($Diagnostico.CausaPrincipal.PadRight(47))║" -ForegroundColor Red
    Write-Host "  ║  Código de error   : $($Diagnostico.CodigoError.PadRight(47))║" -ForegroundColor Red
    Write-Host "  ║  Nivel de confianza: $($Diagnostico.NivelConfianza.PadRight(47))║" -ForegroundColor Green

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
                    -LineasRollback $infoLog.LineasRollback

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
                    -LineasRollback $infoLog.LineasRollback
                Write-Host "        Diagnóstico completado." -ForegroundColor Green

                # Mostrar resultado
                Show-DiagnosticoCLI -Diagnostico $diag

                # Paso 4
                Write-Host "  [4/4] Generando reportes en carpeta de salida..." -ForegroundColor Cyan
                $archivos = Export-Reportes -RutaDestino $script:RutaReporteActual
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
                $archivos = Export-Reportes -RutaDestino $script:RutaReporteActual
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
            $txtDiagTitulo.Text    = "⚠ Causa de Rollback detectada: $($diag.CausaPrincipal)"
            $txtDiagDesc.Text      = $diag.Descripcion
            $txtDiagConfianza.Text = "Confianza: $($diag.NivelConfianza)"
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
                        'Read-LogPantherStreaming','Invoke-AnalisisPantherRollback','Invoke-DiagnosticoRollback','Export-Reportes')
    $variablesTarea = {
        param($eventos)
        @{
            NOMBRE_APP = $script:NOMBRE_APP; VERSION_APP = $script:VERSION_APP; TITULO_APP = $script:TITULO_APP
            RUTAS_PANTHER = $script:RUTAS_PANTHER; RUTAS_ROLLBACK = $script:RUTAS_ROLLBACK
            PATRONES_ROLLBACK = $script:PATRONES_ROLLBACK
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
$diag = Invoke-DiagnosticoRollback -Eventos $script:DatosEventos -LineasSetupErr $info.LineasSetupErr -LineasSetupAct $info.LineasSetupAct -LineasRollback $info.LineasRollback
$Progreso.Pct = 75; $Progreso.Texto = 'Generando reportes...'
Export-Reportes -RutaDestino $RutaReporteActual | Out-Null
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
if (-not (Test-EsAdministrador)) {
    # Intentar auto-elevación
    $elevado = Invoke-AutoElevacion -ModoUI $ModoUI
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
    'GUI' { Start-ModoGUI }
    'CLI' { Start-ModoCLI }
    default {
        # Si no se eligió nada (popup cerrado), preguntar por consola
        Write-Host "No se seleccionó modo. Iniciando CLI por defecto..." -ForegroundColor Yellow
        Start-ModoCLI
    }
}
