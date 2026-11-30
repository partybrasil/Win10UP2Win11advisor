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
    $vals = $script:CATALOGO_CODIGOS.Keys | ForEach-Object { ConvertTo-ValorCodigo $_ }
    $malos = @($script:CATALOGO_CODIGOS.Keys | Where-Object { $null -eq (ConvertTo-ValorCodigo $_) })
    $incompletos = @($script:CATALOGO_CODIGOS.GetEnumerator() | Where-Object { $_.Value.Count -ne 2 -or -not $_.Value[0] -or -not $_.Value[1] })
    if (@($vals | Select-Object -Unique).Count -eq $script:CATALOGO_CODIGOS.Count -and -not $malos -and -not $incompletos) { Write-Host "OK   catálogo consistente ($($script:CATALOGO_CODIGOS.Count) códigos, sin duplicados)" } else { Write-Host 'FAIL catálogo: duplicados, claves no válidas o entradas incompletas'; $fallos++ }
}
exit $fallos
