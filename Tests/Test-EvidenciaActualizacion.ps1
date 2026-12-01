# Ejecutar en Windows PowerShell 5.1 o PowerShell 7.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$app = Join-Path $PSScriptRoot '..\Win10UP2Win11advisor.ps1'
$base = Join-Path ([IO.Path]::GetTempPath()) ('advisor-evidencia-' + [guid]::NewGuid().ToString('N'))
$panther = Join-Path $base 'logs\Panther'
$rollback = Join-Path $base 'logs\Rollback'
New-Item -ItemType Directory -Path $panther, $rollback -Force | Out-Null
function Assert($condicion, $mensaje) { if (-not $condicion) { throw $mensaje } }
try {
    $fecha = Get-Date
    $viejo = $fecha.AddDays(-1).ToString('yyyy-MM-dd HH:mm:ss')
    $inicio = $fecha.AddMinutes(-60).ToString('yyyy-MM-dd HH:mm:ss')
    $hora = $fecha.AddMinutes(-2).ToString('yyyy-MM-dd HH:mm:ss')
    $marcaRollback = $fecha.AddMinutes(-1).ToString('yyyy-MM-dd HH:mm:ss')
    $sistema = "C:\Users\UsuarioPrueba\datos"
    $act = @("$viejo Error SP antiguo 0x80070070", "$inicio Info SP SetupHost::Initialize Downlevel") +
        (@('Info SP relleno') * 299) + @("$hora Error SP intermedio 0x80070020") + (@('Info SP relleno') * 1500) +
        @("$hora Error MIG perfil $sistema 0x8007042B - 0x4000D", "$marcaRollback Info SP starting rollback")
    Set-Content -LiteralPath (Join-Path $panther 'setupact.log') -Value $act -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $panther 'setuperr.log') -Value @(
        "$hora Error MIG perfil $sistema 0x8007042B - 0x4000D",
        "$hora Error MIG perfil $sistema 0x8007042B - 0x4000D",
        "$hora Error CONX ScanOnly 0xC1900204"
    ) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $rollback 'setupact.log') -Value "$marcaRollback Error SP limpieza 0x80070005" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $rollback 'setupmem.dmp') -Value '' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $panther 'BlueBox.log') -Value "$hora Error MOUPG 0x8024402C" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $panther 'CBS.log') -Value "$hora, Error CBS Package_for_Prueba 0x800F081F" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $panther 'setupapi.dev.log') -Value @(
        '>>>  [Driver Install - oem9.inf]', '!!!  sto: Installation failed 0x80070005', '<<<  Section end'
    ) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $panther 'CompatData1.xml') -Value @'
<CompatReport xmlns="urn:compat"><Programs><Program Name="App de prueba"><CompatibilityInfo BlockingType="Hard" Message="Bloqueo de prueba"/></Program></Programs><DriverPackages><DriverPackage Inf="oem9.inf" BlockMigration="True"/></DriverPackages></CompatReport>
'@ -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $panther 'CompatData2.xml') -Value '<XML mal formado' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $panther 'prueba_APPRAISER_HumanReadable.xml') -Value @'
<Inventory><Asset><Property Name="DT_ANY_FMC_BlockingApplication" Value="TRUE"/><Property Name="LowerCaseLongPathUnexpanded" Value="C:\Users\UsuarioPrueba\bloqueo.exe"/></Asset></Inventory>
'@ -Encoding UTF8
    $archivoDiag = Join-Path $panther 'SetupDiagResults.xml'
    Set-Content -LiteralPath $archivoDiag -Value @'
<SetupDiag xmlns="urn:setupdiag"><ProfileName>FindSPFatalError</ProfileName><FailureDetails>Error 0x8007042B</FailureDetails></SetupDiag>
'@ -Encoding UTF8
    (Get-Item -LiteralPath $archivoDiag).LastWriteTime = $fecha.AddDays(10)
    Set-Content -LiteralPath (Join-Path $panther 'miglog.xml') -Value @'
<Migration><Object Status="Failed" Path="C:\Users\UsuarioPrueba\config.dat" ErrorCode="0x80070005"/></Migration>
'@ -Encoding UTF8
    $destino = Join-Path $base 'salida'
    $Error.Clear()
    & $app -ModoUI Diagnostico -CarpetaLogs (Join-Path $base 'logs') -Destino $destino -Anonimizar | Out-Null
    $rutaJson = Join-Path $destino 'Evidencia_Actualizacion.json'
    $json = Get-Content -LiteralPath $rutaJson -Raw
    $informe = $json | ConvertFrom-Json
    $txt = Get-Content -LiteralPath (Join-Path $destino 'Evidencia_Actualizacion.txt') -Raw
    $html = Get-Content -LiteralPath (Join-Path $destino 'Informe_Unificado.html') -Raw
    Assert ($informe.Hallazgos[0].Tipo -eq 'SetupDiag') 'SetupDiag debe quedar por delante de las heurísticas'
    Assert ($informe.Conservar -match '0xC1900204') 'Falta el bloqueo de la opción de conservación'
    Assert ($json -notmatch 'UsuarioPrueba' -and $txt -notmatch 'UsuarioPrueba' -and $html -notmatch 'UsuarioPrueba') 'La ruta personal se filtró en un informe anonimizado'
    Assert (@($informe.Fuentes | Where-Object Estado -like 'XML ilegible*').Count -eq 1) 'El XML inválido no se identificó'
    Assert (@($informe.Hallazgos | Where-Object Tipo -eq 'Controlador').Count -eq 2) 'Falta el INF bloqueado o su error en SetupAPI'
    Assert (@($informe.Hallazgos | Where-Object Tipo -eq 'Aplicación bloqueante').Count -eq 1) 'Falta la evidencia del Appraiser'
    Assert (@($informe.Hallazgos | Where-Object Archivo -like '*BlueBox.log').Count -eq 1) 'Falta el error de BlueBox'
    Assert (@($informe.Fuentes | Where-Object { $_.Ruta -like '*CBS.log' -and $_.Estado -like 'Omitido*' }).Count -eq 1) 'CBS se debe omitir cuando falta un indicio relacionado'
    Assert (@($informe.Hallazgos | Where-Object Tipo -eq 'Durante la reversión').Count -gt 0) 'Falta la distinción de errores de reversión'
    Assert (@($informe.Hallazgos | Where-Object Codigo -eq '0x80070070').Count -eq 0) 'El informe mezcló dos intentos'
    Assert (@($informe.Hallazgos | Where-Object { $_.Codigo -eq '0x80070020' -and $_.Linea -eq 302 }).Count -eq 1) 'Se omitió un error intermedio'
    Assert (@($informe.Hallazgos | Where-Object { $_.Tipo -eq 'Migración (XML)' -and $_.Componente -match 'config\.dat' }).Count -eq 1) 'Se omitió el objeto fallido del XML de migración'
    $migracion = @($informe.Hallazgos | Where-Object Tipo -eq 'Migración')
    Assert ($migracion.Count -eq 2 -and $migracion[0].Apariciones -eq 2 -and $migracion[1].Linea -eq 1803) 'Falló la agrupación o se perdió la línea final'
    Assert ($migracion[0].Fase -match 'MIGRATE_DATA' -and $migracion[0].NotaRelacionada -match '1803' -and $migracion[0].Componente -match '\[oculto\]') 'Falta la fase, el objeto migrado o el contexto relacionado'
    Assert ($html -match 'Evidencia de Windows Setup' -and $txt -match 'COBERTURA') 'Falta la evidencia exportada'
    $comparado = Join-Path $base 'comparado'
    & $app -ModoUI Diagnostico -CarpetaLogs (Join-Path $base 'logs') -Destino $comparado -Anonimizar -InformeAnterior $rutaJson | Out-Null
    $informe2 = Get-Content -LiteralPath (Join-Path $comparado 'Evidencia_Actualizacion.json') -Raw | ConvertFrom-Json
    Assert ($informe2.Comparacion.Count -eq 0) 'Dos capturas iguales deben producir una comparación vacía'
    Add-Content -LiteralPath (Join-Path $panther 'setuperr.log') -Value "$hora Error SP 0x800F081F" -Encoding UTF8
    & $app -ModoUI Diagnostico -CarpetaLogs (Join-Path $base 'logs') -Destino $comparado -Anonimizar -InformeAnterior $rutaJson | Out-Null
    $informe3 = Get-Content -LiteralPath (Join-Path $comparado 'Evidencia_Actualizacion.json') -Raw | ConvertFrom-Json
    Assert (@($informe3.Comparacion | Where-Object { $_ -match 'Hallazgo nuevo.*0x800F081F' }).Count -eq 1) 'Falta el nuevo fallo en la comparación'
    Assert (@($informe3.Hallazgos | Where-Object Componente -eq 'Package_for_Prueba').Count -eq 1) 'Falta el paquete implicado de CBS'
    $logsCronologia = Join-Path $base 'cronologia'
    $pantherCronologia = Join-Path $logsCronologia 'Panther'
    $rollbackCronologia = Join-Path $logsCronologia 'Rollback'
    New-Item -ItemType Directory -Path $pantherCronologia,$rollbackCronologia -Force | Out-Null
    $semanaAnterior = $fecha.AddDays(-7).ToString('yyyy-MM-dd HH:mm:ss')
    Set-Content -LiteralPath (Join-Path $pantherCronologia 'setupact.log') -Value "$semanaAnterior Error SP 0xC1900204"
    Set-Content -LiteralPath (Join-Path $rollbackCronologia 'setupact.log') -Value "$hora Error SP limpieza 0xC1900204"
    & $app -ModoUI Diagnostico -CarpetaLogs $logsCronologia -Destino $comparado | Out-Null
    $cronologia = Get-Content -LiteralPath (Join-Path $comparado 'Evidencia_Actualizacion.json') -Raw | ConvertFrom-Json
    $hallazgoReversion = @($cronologia.Hallazgos | Where-Object Codigo -eq '0xC1900204')
    Assert ($hallazgoReversion.Count -eq 1 -and $hallazgoReversion[0].Tipo -eq 'Durante la reversión' -and $hallazgoReversion[0].Hora -eq $hora) 'El intento se ancló en el Panther antiguo'
    Assert ($cronologia.Conservar -notmatch '0xC1900204') 'Un código de reversión se presentó como rechazo de la opción de conservación'
    & {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($app, [ref]$null, [ref]$null)
        $funcion = $ast.Find({
            param($nodo)
            $nodo -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $nodo.Name -eq 'Get-ComprobacionesEquipo'
        }, $true)
        . ([scriptblock]::Create($funcion.Extent.Text))
        function Import-Module { param($Name) }
        function Get-CimInstance {
            param($ClassName, $Namespace)
            if ($ClassName -eq 'Win32_Tpm') { [pscustomobject]@{ SpecVersion = '2.0, 0, 1.59' } }
            else { [pscustomobject]@{ Name = 'CPU de prueba' } }
        }
        function Confirm-SecureBootUEFI { $false }
        function Get-ComputerInfo { param($Property) [pscustomobject]@{ BiosFirmwareType = 'Uefi' } }
        function Get-Partition { [pscustomobject]@{ IsSystem = $true; IsBoot = $false; DiskNumber = 0; PartitionNumber = 1 } }
        function Get-Volume { param($Partition) [pscustomobject]@{ SizeRemaining = 200MB } }
        function Get-ItemPropertyValue {
            param($LiteralPath, $Name)
            if ($Name -eq 'EditionID') { 'Professional' } else { '0c0a' }
        }
        function Get-WindowsImage {
            param($ImagePath, $Index)
            if (-not $Index) {
                [pscustomobject]@{ ImageIndex = 1 }
                [pscustomobject]@{ ImageIndex = 2 }
            } else {
                $arquitectura = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITEW6432')
                if (-not $arquitectura) { $arquitectura = $env:PROCESSOR_ARCHITECTURE }
                if ($Index -eq 1) {
                    [pscustomobject]@{ EditionId = 'Professional'; Version = '10.0.26100.1'; Architecture = $arquitectura; DefaultLanguage = 'en-US' }
                } else {
                    [pscustomobject]@{ EditionId = 'Professional'; Version = '10.0.26100.1'; Architecture = 'otra'; DefaultLanguage = 'es-ES' }
                }
            }
        }
        $medio = Join-Path $base 'medio'
        New-Item -ItemType Directory -Path (Join-Path $medio 'sources') -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $medio 'sources\install.wim') | Out-Null
        $resultados = [ordered]@{}
        Get-ComprobacionesEquipo -Medio $medio -Comprobaciones $resultados
        Assert ($resultados.TPM -match 'TPM 2.0 detectado' -and $resultados['Secure Boot'] -eq 'Desactivado' -and
            $resultados.Firmware -eq 'Uefi' -and $resultados.Particiones -match 'MiB libres') 'Faltan comprobaciones de hardware'
        Assert ($resultados['Medio de instalación'] -match 'idioma base.*no coincide') 'Se combinaron el idioma y la arquitectura de índices diferentes'
    }
    Write-Host 'OK   intento, SetupDiag, compatibilidad, reversión, contexto, anonimización y exportación'
} finally {
    $temporal = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ([IO.Path]::GetDirectoryName((Resolve-Path -LiteralPath $base).Path).TrimEnd('\') -eq $temporal.TrimEnd('\')) {
        Remove-Item -LiteralPath $base -Recurse -Force
    }
}
