# Uso: pwsh -File Tests\Test-ReporteHtml.ps1 [-BrowserPath 'C:\...\msedge.exe']
param([string]$BrowserPath = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe")
$ErrorActionPreference = 'Stop'
$ps1 = Join-Path $PSScriptRoot '..\Win10UP2Win11advisor.ps1'
$errores = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($ps1, [ref]$null, [ref]$errores)
if ($errores) { throw "Errores de sintaxis: $errores" }
$cat = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:CATALOGO_CODIGOS' }, $true)
. ([scriptblock]::Create($cat.Extent.Text))
foreach ($nombre in 'ConvertTo-ValorCodigo','Get-ContextoCodigoError','Invoke-DiagnosticoRollback','ConvertTo-JsonTexto','New-ReporteHtml','Export-Reportes') {
    $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $nombre }, $true)
    if (-not $fn) { throw "Falta la función $nombre" }
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Assert($condicion, $mensaje) { if (-not $condicion) { throw $mensaje } }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("reporte-html-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    $script:NOMBRE_APP = 'Win10UP2Win11advisor'; $script:VERSION_APP = 'Ejemplo'; $script:MotorPS = 'PowerShell'; $script:EsFallback51 = $false
    $script:INDICE_CODIGOS = $null
    $script:PATRONES_ROLLBACK = @{}
    $variantes = [System.Collections.Generic.List[PSObject]]::new()
    foreach ($codigo in '0x0017', '0x00000017', '0x00000001') {
        $variantes.Add([pscustomobject]@{ CodigoError = $codigo })
    }
    $diagnostico = Invoke-DiagnosticoRollback -Eventos $variantes
    Assert ($diagnostico.CodigoError -ceq '0x00000017') 'Las variantes de un código deben sumar para elegir el principal'
    Assert ($diagnostico.CodigosDetectados -ceq '0x00000017, 0x00000001') 'El diagnóstico debe listar códigos canónicos únicos'
    $script:DiagnosticoActual = [pscustomobject]@{ CausaPrincipal = 'Espacio en disco'; Descripcion = 'Ejemplo de coincidencia detectada en los registros.'; CodigoError = '0x80070070'; NivelConfianza = 'Alta'; PorcentajeConf = 90; CodigosDetectados = '0x80070070'; CategoriasDetectadas = @{}; FechaAnalisis = Get-Date }
    $mensaje = ('e' * 4100) + "`r`nEVENTO_FINAL </script>"
    $linea = ('l' * 2100) + "`r`nLOG_FINAL </script>"
    $niveles = @("Cr$([char]0x00ed)tico", 'Error', 'Advertencia', "Informaci$([char]0x00f3)n", 'Detallado')
    $script:DatosEventos = [System.Collections.Generic.List[PSObject]]::new()
    $logs = [System.Collections.Generic.List[PSObject]]::new()
    for ($i = 1; $i -le 350; $i++) {
        $marca = if ($i -le 320) { 'coincide' } else { 'excluir' }
        $textoEv = if ($i -eq 1) { "$marca $mensaje" } else { "$marca evento $i" }
        $textoLog = if ($i -eq 1) { "$marca $linea" } else { "$marca log $i" }
        $script:DatosEventos.Add([pscustomobject]@{ HoraStr = '01/02/2025 10:00:00'; IDEvento = $i; Nivel = $niveles[($i-1)%5]; Proveedor = 'Test'; CodigoError = '0xc1900101'; MensajeCompleto = $textoEv })
        $logs.Add([pscustomobject]@{ NumLinea = $i; Severidad = 'Error'; CodigoError = '0xdeadbeef'; Texto = $textoLog })
    }
    $info = [pscustomobject]@{ LineasSetupErr = $logs; LineasSetupAct = @(); LineasRollback = @(); RutaPanther = ''; EsFallback = $false }
    $evidencia = [pscustomobject]@{
        Nivel = 'Hallazgo explícito de Setup'
        Conservar = 'Windows Setup rechazó la opción de migración solicitada (0xC1900204).'
        Inicio = [datetime]'2025-02-01T10:00:00'
        Fin = [datetime]'2025-02-01T10:05:00'
        Comprobaciones = @{ 'Inicio de Setup' = 'Inicio desde Windows indicado por Setup' }
        Fuentes = @(@{ Estado = 'Leído'; Ruta = 'Panther\CompatData.xml' })
        Comparacion = @()
        Hallazgos = @(@{
            Tipo = 'Aplicación bloqueante'; Codigo = '0xC1900208'; Extendido = ''; Fase = 'DOWNLEVEL'
            Apariciones = 1; Hora = '2025-02-01 10:05:00'; Archivo = 'Panther\CompatData.xml'; Linea = 0
            Detalle = 'Ejemplo de bloqueo marcado por el análisis de compatibilidad.'
            NotaRelacionada = 'setupact.log:1803 · Aplicación de prueba'
        })
    }
    $ruta = New-ReporteHtml -RutaDestino $tmp -Fecha (Get-Date) -InfoLog $info -Evidencia $evidencia -OcultarRutaDestino
    $html = [IO.File]::ReadAllText($ruta, [Text.Encoding]::UTF8)
    $json = [regex]::Match($html, '(?s)<script type="application/json" id="datos">(.*?)</script>').Groups[1].Value
    $d = $json | ConvertFrom-Json
    Assert ($d.eventos[0][5] -ceq "coincide $mensaje") 'El mensaje de evento no se conservó íntegro'
    Assert ($d.logs[0][4] -ceq "coincide $linea") 'La línea de log no se conservó íntegra'
    Assert ($d.codigos.Count -eq ($script:CATALOGO_CODIGOS.Count + 1) -and $d.detectados -eq 3) 'Catálogo o número de códigos detectados incorrecto'
    foreach ($codigo in $script:CATALOGO_CODIGOS.Keys) {
        $canon = '0x{0:X8}' -f (ConvertTo-ValorCodigo $codigo)
        Assert (@($d.codigos | Where-Object { $_[0] -eq $canon -and $_[3] -eq 1 }).Count -eq 1) "Falta el código $canon"
    }
    Assert (@($d.codigos | Where-Object { $_[0] -eq '0xDEADBEEF' -and $_[3] -eq 0 -and $_[5] -eq 350 }).Count -eq 1) 'Código desconocido o conteo incorrecto'
    $fallo = $false
    $destinoInvalido = Join-Path $tmp 'invalido'
    New-Item -ItemType Directory -Path $destinoInvalido | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $destinoInvalido 'Informe_Unificado.html') | Out-Null
    try { New-ReporteHtml -RutaDestino $destinoInvalido -Fecha (Get-Date) -InfoLog $info -ErrorAction Continue | Out-Null } catch { $fallo = $true }
    Assert $fallo 'El fallo de escritura no llegó al catch con ErrorAction Continue'
    function Invoke-AnalisisPantherRollback { $info }
    $falloExportacion = $false
    try { Export-Reportes -RutaDestino $destinoInvalido | Out-Null } catch { $falloExportacion = $true }
    Assert $falloExportacion 'Export-Reportes ocultó un error de escritura del HTML'
    if (-not (Test-Path -LiteralPath $BrowserPath)) { throw "No se encontró el navegador: $BrowserPath" }
    & node (Join-Path $PSScriptRoot 'Test-ReporteHtml.js') $ruta $BrowserPath
    if ($LASTEXITCODE -ne 0) { throw 'Fallaron las pruebas del navegador' }
    $script:DatosEventos.Clear(); $script:DiagnosticoActual = $null
    $info.LineasSetupErr = @()
    $vacio = New-ReporteHtml -RutaDestino $tmp -Fecha (Get-Date) -InfoLog $info
    $jsonVacio = [regex]::Match([IO.File]::ReadAllText($vacio), '(?s)<script type="application/json" id="datos">(.*?)</script>').Groups[1].Value | ConvertFrom-Json
    Assert ($jsonVacio.detectados -eq 0 -and $jsonVacio.codigos.Count -eq $script:CATALOGO_CODIGOS.Count) 'El informe vacío debe incluir todo el catálogo y ningún código detectado'
    $info | Add-Member -NotePropertyName RutaRollback -NotePropertyValue 'C:\Rollback'
    $info.LineasRollback = @(
        [pscustomobject]@{ Archivo = 'primero.log'; NumLinea = 1; Severidad = 'Error'; CodigoError = ''; Texto = 'Primer archivo' }
        [pscustomobject]@{ Archivo = 'segundo.log'; NumLinea = 1; Severidad = 'Error'; CodigoError = ''; Texto = 'Segundo archivo' }
    )
    $ruta = New-ReporteHtml -RutaDestino $tmp -Fecha (Get-Date) -InfoLog $info
    $json = [regex]::Match([IO.File]::ReadAllText($ruta), '(?s)<script type="application/json" id="datos">(.*?)</script>').Groups[1].Value
    $rollback = $json | ConvertFrom-Json
    Assert ($rollback.meta.rollback -eq $info.RutaRollback) 'Falta la ruta de Rollback'
    Assert ($rollback.logFiles[$rollback.logs[0][0]] -eq 'Rollback/primero.log') 'Origen incorrecto del primer log'
    Assert ($rollback.logFiles[$rollback.logs[1][0]] -eq 'Rollback/segundo.log') 'Origen incorrecto del segundo log'
    Export-Reportes -RutaDestino $tmp | Out-Null
    $extracto = [IO.File]::ReadAllText((Join-Path $tmp 'Rollback_Logs.txt'))
    $resumen = [IO.File]::ReadAllText((Join-Path $tmp 'Resumen_Diagnostico.txt'))
    Assert ($extracto -match '(?s)--- primero\.log ---.*Primer archivo.*--- segundo\.log ---.*Segundo archivo') 'El extracto perdió el origen de las líneas'
    Assert ($resumen -match '3\.000 líneas por archivo') 'Falta el límite de lectura en el resumen'
    Write-Host 'OK   datos completos, catálogo, KPI, origen de Rollback y error de escritura'
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force
}
