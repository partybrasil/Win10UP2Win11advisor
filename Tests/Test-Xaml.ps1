# Valida que los XAML embebidos (ventana principal y popup) cargan con Import-XamlVentana.
# Uso: powershell -STA -File Tests\Test-Xaml.ps1   (también funciona en pwsh -STA)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$ps1 = Join-Path $PSScriptRoot '..\Win10UP2Win11advisor.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($ps1, [ref]$null, [ref]$null)
$fallos = 0

$fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Import-XamlVentana' }, $true)
if (-not $fn) { Write-Host 'FAIL: Import-XamlVentana no existe'; exit 1 }
. ([scriptblock]::Create($fn.Extent.Text))

$hs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.StringConstantType -eq 'SingleQuotedHereString' -and $n.Value -match '^\s*<Window' }, $true)
if ($hs.Count -lt 2) { Write-Host "FAIL: se esperaban 2 XAML, hay $($hs.Count)"; exit 1 }
foreach ($h in $hs) {
    try { $w = Import-XamlVentana -Xaml $h.Value; if ($w -isnot [System.Windows.Window]) { throw 'no es Window' }; Write-Host "OK   XAML línea $($h.Extent.StartLineNumber)" }
    catch { Write-Host "FAIL XAML línea $($h.Extent.StartLineNumber): $($_.Exception.Message)"; $fallos++ }
}
try { Import-XamlVentana -Xaml $null; Write-Host 'FAIL: null no lanzó'; $fallos++ } catch { Write-Host 'OK   null/vacío lanza error claro' }

# Tarea en segundo plano con diálogo de progreso (funciones, variables y $script: dentro del runspace)
$fn2 = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-TareaConProgreso' }, $true)
if (-not $fn2) { Write-Host 'FAIL: Invoke-TareaConProgreso no existe'; exit 1 }
. ([scriptblock]::Create($fn2.Extent.Text))
function Get-Doble { "$($script:Base)x2:$($script:Base * 2)" }
$r = Invoke-TareaConProgreso -Titulo 'test' -Funciones @('Get-Doble') -Variables @{ Base = 21 } `
    -Script '$Progreso.Pct = 50; $Progreso.Texto = "mitad"; Start-Sleep -Milliseconds 300; @{ V = (Get-Doble) }'
if (-not $r.Error -and $r.Resultado.V -eq '21x2:42') { Write-Host 'OK   tarea en segundo plano devuelve resultado' } else { Write-Host "FAIL tarea: $($r.Error) / $($r.Resultado.V)"; $fallos++ }
$r = Invoke-TareaConProgreso -Titulo 'test' -Script 'throw "boom"'
if ($r.Error -match 'boom') { Write-Host 'OK   error de la tarea se propaga' } else { Write-Host "FAIL error no propagado: $($r.Error)"; $fallos++ }

$lectores = @('Read-LogPantherStreaming', 'Get-EvidenciaActualizacion', 'Format-EvidenciaActualizacion')
foreach ($lector in $lectores) {
    $astLector = $ast.Find({
        param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $lector
    }, $true)
    . ([scriptblock]::Create($astLector.Extent.Text))
}
$r = Invoke-TareaConProgreso -Titulo 'Prueba de evidencia' -Funciones $lectores -Variables @{ Carpeta = $PSScriptRoot } -Script @'
$evidencia = Get-EvidenciaActualizacion -Carpeta $Carpeta
@{ Nivel = $evidencia.Nivel; Texto = (Format-EvidenciaActualizacion $evidencia) -join "`n" }
'@
if (-not $r.Error -and $r.Resultado.Nivel -match 'Datos insuficientes' -and $r.Resultado.Texto -match 'COBERTURA') {
    Write-Host 'OK   diagnóstico y resumen de evidencia en el runspace de la GUI'
} else { Write-Host "FAIL evidencia en la GUI: $($r.Error)"; $fallos++ }

$cat = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:CATALOGO_CODIGOS' }, $true)
$fc = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-ContextoCodigoError' }, $true)
$fv = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertTo-ValorCodigo' }, $true)
if (-not $cat -or -not $fc -or -not $fv) { Write-Host 'FAIL: biblioteca de códigos no existe'; $fallos++ }
else {
    . ([scriptblock]::Create($cat.Extent.Text)); . ([scriptblock]::Create($fv.Extent.Text)); . ([scriptblock]::Create($fc.Extent.Text))
    $script:INDICE_CODIGOS = $null
    Set-StrictMode -Version Latest
    $a = Get-ContextoCodigoError '0xc1900101'; $b = Get-ContextoCodigoError '0xDEADBEEF'; $c = Get-ContextoCodigoError '0x00020017'
    if ($a.Conocido -and $a.Motivo -and -not $b.Conocido -and $b.Motivo -and $c.Conocido) { Write-Host 'OK   biblioteca de códigos (conocido, desconocido y normalización)' } else { Write-Host 'FAIL biblioteca de códigos'; $fallos++ }
    $nuevo = Get-ContextoCodigoError ' 8024002e '
    $invalido = Get-ContextoCodigoError '0x18024002E'
    if ($nuevo.Conocido -and $nuevo.Codigo -ceq '0x8024002E' -and -not $invalido.Conocido -and $invalido.Nombre -ne $b.Nombre -and $null -eq (Get-ContextoCodigoError ' ')) {
        Write-Host 'OK   código nuevo, formato canónico y entradas inválidas'
    } else { Write-Host 'FAIL normalización de códigos'; $fallos++ }
    $vals = $script:CATALOGO_CODIGOS.Keys | ForEach-Object { ConvertTo-ValorCodigo $_ }
    $malos = @($script:CATALOGO_CODIGOS.Keys | Where-Object { $null -eq (ConvertTo-ValorCodigo $_) })
    $incompletos = @($script:CATALOGO_CODIGOS.GetEnumerator() | Where-Object { $_.Value.Count -ne 2 -or -not $_.Value[0] -or -not $_.Value[1] })
    if (@($vals | Select-Object -Unique).Count -eq $script:CATALOGO_CODIGOS.Count -and -not $malos -and -not $incompletos) { Write-Host "OK   catálogo consistente ($($script:CATALOGO_CODIGOS.Count) códigos, sin duplicados)" } else { Write-Host 'FAIL catálogo: duplicados, claves no válidas o entradas incompletas'; $fallos++ }
}
# Informe HTML unificado: JSON embebido válido, conteos correctos y sintaxis JS correcta
$fj = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertTo-JsonTexto' }, $true)
$fh = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'New-ReporteHtml' }, $true)
if (-not $fj -or -not $fh) { Write-Host 'FAIL: New-ReporteHtml no existe'; $fallos++ }
else {
    . ([scriptblock]::Create($fj.Extent.Text)); . ([scriptblock]::Create($fh.Extent.Text))
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("html-test-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    $script:NOMBRE_APP = 'App'; $script:VERSION_APP = '1'; $script:MotorPS = 'test'; $script:EsFallback51 = $false
    $script:DiagnosticoActual = [pscustomobject]@{ CausaPrincipal = 'Driver "x" </script>'; Descripcion = 'd'; CodigoError = '0xC1900101'; NivelConfianza = 'Alta (90%)'; PorcentajeConf = 90
        CodigosDetectados = '0xC1900101, 0x80070070'; CategoriasDetectadas = @{ 'Driver' = 5; 'Disco' = 2 }; FechaAnalisis = Get-Date }
    $script:DatosEventos = [System.Collections.Generic.List[PSObject]]::new()
    $script:DatosEventos.Add([pscustomobject]@{ HoraStr = '01/02/2025 10:00:00'; IDEvento = 20; Nivel = 'Error'; Proveedor = 'P'; CodigoError = '0xc1900101'; MensajeCompleto = "linea1`r`nlinea2 </script> `"q`" \ `t" })
    $mk = { param($t, $s, $c) [pscustomobject]@{ NumLinea = 1; Texto = $t; Severidad = $s; CodigoError = $c } }
    $info = [pscustomobject]@{ LineasSetupErr = @(& $mk 'err 0x00020017 </script>' 'Error' '0x00020017'); LineasSetupAct = @(& $mk 'ok' 'Información' ''); LineasRollback = @(); RutaPanther = 'C:\x'; EsFallback = $true }
    $script:INDICE_CODIGOS = $null
    $rh = New-ReporteHtml -RutaDestino $tmp -Fecha (Get-Date) -InfoLog $info -ArchivosTxt @('a.txt')
    $txt = [IO.File]::ReadAllText($rh, [Text.Encoding]::UTF8)
    $m = [regex]::Match($txt, '(?s)<script type="application/json" id="datos">(.*?)</script>')
    try {
        $d = $m.Groups[1].Value | ConvertFrom-Json
        $ok = $d.eventos.Count -eq 1 -and $d.logs.Count -eq 2 -and $d.eventos[0][4] -eq '0xC1900101' -and $d.logs[0][3] -eq '0x00020017' -and $d.eventos[0][5] -like '*</script>*' -and ($d.codigos | Where-Object { $_[0] -eq '0x80070070' })
        if ($ok -and $txt -notmatch '__DATOS__|__TITULO__') { Write-Host 'OK   informe HTML: datos embebidos válidos (escape de </script>, códigos normalizados)' } else { Write-Host 'FAIL informe HTML: datos incorrectos'; $fallos++ }
    } catch { Write-Host "FAIL informe HTML: JSON inválido: $($_.Exception.Message)"; $fallos++ }
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($node) {
        $js = [regex]::Match($txt, '(?s)<script>(.*?)</script></body>').Groups[1].Value
        $jsf = Join-Path $tmp 'i.js'; [IO.File]::WriteAllText($jsf, $js)
        & node --check $jsf 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Host 'OK   informe HTML: sintaxis JavaScript válida' } else { Write-Host 'FAIL informe HTML: error de sintaxis JS'; $fallos++ }
    }
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
exit $fallos
