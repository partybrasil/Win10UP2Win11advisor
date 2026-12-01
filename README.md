# Win10UP2Win11advisor

> **Asistente de Diagnóstico de Actualización Windows 10 → Windows 11**
> Versión 1.0.1 · Solo lectura · Sin envío de datos · Sin telemetría

---

## ¿Qué hace esta herramienta?

`Win10UP2Win11advisor` inspecciona, filtra, correlaciona y exporta reportes de diagnóstico para identificar **por qué una actualización de Windows 10 (Pro/Home) hacia Windows 11 (Pro/Home) falla o revierte automáticamente** al sistema anterior.

Analiza:
- **Canal de eventos** `Microsoft-Windows-WindowsUpdateClient/Operational`
- **Logs de configuración** (`setuperr.log`, `setupact.log`) en `C:\$Windows.~BT\Sources\Panther`
- **Logs de reversión** en `C:\$Windows.~BT\Sources\Rollback`
- **Fallback automático** a `C:\Windows\Panther` si las rutas primarias no existen

> [!IMPORTANT]
> La herramienta es **solo lectura**: no modifica, elimina ni altera ningún archivo del sistema ni configuración de Windows.

---

## Requisitos

| Requisito | Detalle |
|-----------|---------|
| **Sistema operativo** | Windows 10 Pro o Home (con intento de actualización a Windows 11) |
| **PowerShell** | PowerShell 7 (`pwsh.exe`) — motor principal. Fallback automático a Windows PowerShell 5.1 si PS7 no está disponible |
| **Privilegios** | Administrador (la herramienta se auto-eleva con UAC al lanzarse) |
| **Espacio** | Variable según el tamaño de los eventos y logs recopilados |

---

## Modos de ejecución

### 1. Ejecutable directo (recomendado para usuarios finales)

Descarga el repositorio y ejecuta:

```
Win10UP2Win11advisor.exe
```

El ejecutable:
1. Solicita elevación UAC automáticamente
2. Muestra un popup para elegir entre **Modo GUI** (interfaz visual) o **Modo CLI** (consola)
3. Lanza la interfaz elegida con privilegios de Administrador garantizados

---

### 2. Ejecución remota del script (estilo `winutil`)

Desde una consola PowerShell **elevada** (Ejecutar como administrador):

```powershell
irm "https://raw.githubusercontent.com/partybrasil/Win10UP2Win11advisor/master/Win10UP2Win11advisor.ps1" | iex
```

> [!WARNING]
> Verifica siempre la URL del script antes de ejecutarlo con `irm | iex`.

---

### 3. Ejecución local del script `.ps1`

```powershell
# Desde PowerShell 7 elevado:
pwsh.exe -ExecutionPolicy Bypass -File ".\Win10UP2Win11advisor.ps1"

# Desde Windows PowerShell 5.1 elevado:
powershell.exe -ExecutionPolicy Bypass -File ".\Win10UP2Win11advisor.ps1"

# Forzar modo GUI o CLI directamente:
pwsh.exe -ExecutionPolicy Bypass -File ".\Win10UP2Win11advisor.ps1" -ModoUI GUI
pwsh.exe -ExecutionPolicy Bypass -File ".\Win10UP2Win11advisor.ps1" -ModoUI CLI
```

---

## Ciclo automático completo

El resumen del ciclo incluye evidencia de Windows Setup, una estimación del intervalo
del intento y un resultado separado para **conservar archivos y aplicaciones**.
Las fichas enlazan con el extracto correspondiente e indican la fuente, la línea
y la fase cuando se pueden determinar. El informe detalla las fuentes que faltan
o se leyeron parcialmente.

![Ejemplo del informe HTML con datos de prueba](docs/evidencia-actualizacion.png)

### Diagnóstico de una carpeta o medio de instalación

```powershell
# Analizar este equipo y comprobar un medio de Windows montado en D:
pwsh -File .\Win10UP2Win11advisor.ps1 -ModoUI Diagnostico -Medio D:\ -Destino .\Diagnostico

# Analizar una copia de logs sin consultar el equipo actual
pwsh -File .\Win10UP2Win11advisor.ps1 -ModoUI Diagnostico -CarpetaLogs .\LogsCopiados -Destino .\Diagnostico -Anonimizar

# Comparar otro intento con la captura anterior
pwsh -File .\Win10UP2Win11advisor.ps1 -ModoUI Diagnostico -CarpetaLogs .\SegundoIntento -InformeAnterior .\Diagnostico\Evidencia_Actualizacion.json -Destino .\Comparacion
```

La carpeta de logs admite archivos en su raíz o en subcarpetas `Panther`,
`Rollback` y `SetupDiag`. El diagnóstico genera HTML, texto y JSON. La opción
`-Anonimizar` oculta nombres del equipo local y nombres de perfil en rutas de
usuario reconocidas. Revisa el contenido antes de compartirlo.

La comparación de edición, arquitectura e idioma base ayuda a explicar bloqueos
de conservación. Confirma la opción **Conservar archivos personales y aplicaciones**
en Windows Setup, iniciado desde la sesión de Windows. La herramienta lee resultados
existentes de SetupDiag y del análisis de compatibilidad.

[SetupDiag](https://learn.microsoft.com/en-us/windows/deployment/upgrade/setupdiag) ·
[Logs de compatibilidad](https://learn.microsoft.com/en-us/troubleshoot/windows-client/setup-upgrade-and-drivers/use-windows-setup-compatibility-scan-logs-to-identify-blocking-issues) ·
[Códigos de fase y operación](https://learn.microsoft.com/en-us/troubleshoot/windows-client/setup-upgrade-and-drivers/windows-10-upgrade-error-codes)

### Análisis desde la interfaz

Tanto en GUI como en CLI, el **ciclo automático completo** realiza en un solo paso:

1. **Escaneo** del canal `WindowsUpdateClient/Operational` (hasta 500 eventos, últimos 90 días)
2. **Análisis** de logs `Panther` / `Rollback` (con fallback automático a `C:\Windows\Panther`)
3. **Diagnóstico** automático con detección de causa, código de error y nivel de confianza
4. **Exportación** de todos los reportes a la carpeta de salida en el Escritorio

---

## Carpeta de reportes (sin `.zip`)

Los reportes se guardan en el **Escritorio del usuario actual**, con esta estructura:

```
C:\Users\<Usuario>\Desktop\Win10UP2Win11advisor_Reports\
  └── DD-MM-AAAA-Scan-HH-MM-SS\
        ├── Resumen_Diagnostico.txt
        ├── Informe_Unificado.html
        ├── Eventos_WindowsUpdateClient_Operational.txt
        ├── Panther_setuperr.txt       (si existe)
        ├── Panther_setupact.txt       (si existe)
        └── Rollback_Logs.txt          (si existe)
```

Ejemplo de carpeta real:
```
C:\Users\Usuario\Desktop\Win10UP2Win11advisor_Reports\30-11-2026-Scan-12-43-00\
```

> [!NOTE]
> Los reportes **no se comprimen en `.zip`**. Cada escaneo crea una subcarpeta nueva con fecha y hora para mantener el historial de análisis.

El informe HTML incluye el catálogo completo de códigos y conserva los mensajes y líneas de log íntegros para búsqueda, detalle y exportación CSV. Al imprimir se incluyen todas las filas que coinciden con los filtros activos, aunque la vista esté paginada.

---

## Interfaz GUI (Modo Visual)

Ventana de tema oscuro moderno con:

- **Barra superior** con badge de estado Admin/motor, ruta de destino y botones de acción
- **Navegación lateral**: Resumen y diagnóstico · WindowsUpdateClient · Logs Panther y Rollback · Carpeta de reportes
- **Banner de diagnóstico** con causa detectada y nivel de confianza (ej. `Confianza: Alta (92%)`)
- **Tabla de eventos** con badges de severidad coloreados (rojo = Error, ámbar = Advertencia, azul = Información)
- **Inspector de eventos** con detalle completo del evento seleccionado
- **Visor de logs Panther/Rollback** con líneas coloreadas por severidad y filtros en tiempo real

---

## Interfaz CLI (Modo Consola)

Menú interactivo con las siguientes opciones:

```
  1. Escanear WindowsUpdateClient Operational
  2. Analizar Panther / Rollback (fallback C:\Windows\Panther)
  3. Ciclo automático completo (Escanear + Analizar + Reportes)
  4. Filtrar por código (ej. 0xC1900101) o driver
  5. Generar reportes en carpeta de salida
  0. Salir
```

---

## Compilar el ejecutable `.exe` (desarrolladores)

Si modificas el script `.ps1` y necesitas recompilar el ejecutable:

```powershell
# Desde PowerShell (elevado):
.\Build-Exe.ps1
```

El script `Build-Exe.ps1`:
- Instala `ps2exe` automáticamente desde PSGallery si no está disponible
- Compila `Win10UP2Win11advisor.ps1` → `Win10UP2Win11advisor.exe` con manifest UAC integrado
- El `.exe` resultante solicita elevación de Administrador al ejecutarse

---

## Precauciones de seguridad

> [!CAUTION]
> - **Verifica siempre la URL** antes de ejecutar cualquier script con `irm | iex`. Descarga y revisa el `.ps1` primero si tienes dudas.
> - El ejecutable requiere privilegios de **Administrador** porque los logs de Windows Update y el canal de eventos `WindowsUpdateClient/Operational` son accesibles solo con permisos elevados.
> - Esta herramienta **no envía datos a ningún servidor externo**. Todo el análisis es local.
> - No modifica el Registro de Windows ni ningún archivo del sistema.

---

## Estructura del repositorio

```
Win10UP2Win11advisor/
├── Win10UP2Win11advisor.ps1    ← Script principal autocontenido
├── Win10UP2Win11advisor.exe    ← Ejecutable compilado listo para usar
├── Build-Exe.ps1               ← Script de compilación del .exe
└── README.md                   ← Esta documentación
```

---

## Códigos de error habituales detectados

| Código | Significado habitual |
|--------|----------------------|
| `0xC1900101` | Fallo de driver/controlador durante la actualización |
| `0xC1900101-0x20004` | Fallo en fase SAFE_OS — driver incompatible |
| `0xC1900101-0x30018` | Fallo en fase FIRST_BOOT — driver incompatible |
| `0xC1900101-0x4001E` | Fallo en fase SECOND_BOOT |
| `0xC1900208` | Bloqueo de compatibilidad de hardware |
| `0x80070070` | Espacio insuficiente en disco |
| `0x8007042B` | Error durante la instalación (proceso terminado inesperadamente) |

---

*Win10UP2Win11advisor — Herramienta de diagnóstico de actualización. Solo lectura. Sin telemetría.*
