# ZenOpti

Optimizador de latencia y frame pacing para Windows 10 y 11, escrito en PowerShell.

**Todo cambio es reversible al valor exacto anterior.** No al valor "por defecto" que la herramienta cree correcto: al que tenías vos antes de tocar nada.

---

> [!WARNING]
> ZenOpti modifica el registro, servicios, memoria virtual y configuración de red. Antes de aplicar cualquier cambio crea un punto de restauración verificado y exporta las claves que va a tocar. Aun así, **corré `-SelfTest` primero** para comprobar que la reversión funciona en tu equipo.
>
> Se distribuye sin garantía. Leé la sección de limitaciones antes de usarlo.

## Por qué otro optimizador

La mayoría aplica una lista de tweaks y ofrece un "deshacer" que reescribe valores por defecto conocidos. Si tu equipo tenía algo distinto, lo perdés.

ZenOpti lleva un **ledger por valor**: antes de cada cambio guarda el dato anterior *y si el valor existía*. Al revertir, restaura o **elimina** según corresponda.

```
NuevoValor: (ausente) -> 7          # se creó un valor que no existía
Eliminado (no existia): NuevoValor  # la reversión lo borró, no lo dejó en un default inventado
Restaurado: DwordPrevio = 42        # este sí existía: vuelve a su valor exacto
```

`reg import` no puede hacerlo. Es la diferencia entre "deshacer" y "restaurar".

## Instalación

No requiere instalación. Descargá o cloná el repositorio y ejecutá:

```
ZenOpti.cmd
```

Doble clic. El lanzador desbloquea los archivos copiados de otro equipo, evita la directiva de ejecución sin cambiar la configuración del sistema, y no cierra la ventana pase lo que pase.

Si preferís PowerShell directo:

```powershell
.\Start-ZenOpti.ps1 -SelfTest      # verificar que la reversión funciona
.\ZenOpti.ps1                      # programa interactivo
.\Start-ZenOpti.ps1 -WhatIf        # ensayo en seco, no toca nada
.\Start-ZenOpti.ps1 -Undo -All     # revertir todo
```

**Requisitos:** Windows 10 o 11, Windows PowerShell 5.1, privilegios de Administrador (se auto-eleva).

## Menú

| | |
|---|---|
| **Diagnóstico** | Ping, jitter, pérdida, bufferbloat con nota A+/F, estado de servicios, plan de pagefile. La opción 6 guarda la línea base |
| **Optimización** | Red, Sistema, Juegos, Debloat |
| **Auditoría** | Detecta qué dejaron aplicado otras herramientas o guías |
| **Limpieza** | Temporales, cachés, WinSxS, con cuarentena reversible |
| **Revertir** | Por conjunto de cambios, todo junto, o abrir Restaurar sistema |
| **Informe** | Compara antes/después y exporta CSV |

## Módulos

| Módulo | Qué hace |
|---|---|
| `Safety` | Punto de restauración verificado + export del registro |
| `ChangeLedger` | Registra el valor previo de cada cambio; permite deshacer con precisión |
| `Network` | Nagle, MMCSS, DNS Cloudflare, EEE, interrupt moderation |
| `Storage` | Pagefile fijo dimensionado por commit charge, TRIM en SSD |
| `Services` | Debloat con blocklist de 40 servicios + verificación de dependencias |
| `Games` | MMCSS y Game DVR |
| `Diagnostics` | Latencia, bufferbloat, snapshots y comparación |
| `Cleanup` | Limpieza de disco con cuarentena reversible |
| `Audit` | Detecta ajustes fuera del default documentado; plan de energía |
| `SelfTest` | 19 verificaciones, incluido el round-trip real del ledger |

## Decisiones que se apartan de las guías habituales

Cada una está verificada contra documentación de Microsoft, no contra foros.

| Guía habitual | Qué hace ZenOpti | Por qué |
|---|---|---|
| Pagefile 1.5x / 3x RAM | Calcula sobre commit charge + volcado, con tope por disco | MS: el tamaño *"can't be generalized"*. 3x RAM es el techo de emergencia de Windows, no un objetivo |
| Desactivar SysMain si hay SSD | Mide CPU e I/O reales y decide | El problema documentado es HDD con poca RAM; en SSD suele aportar |
| Desactivar WerSvc | Queda activo | No corre en segundo plano: ahorra 0 ciclos, y sin él se pierden los volcados para diagnosticar un BSOD |
| Borrar `C:\Windows\Prefetch` | **Nunca** | Es lo que acelera arranque y apertura de apps. Borrarlo deja el equipo más lento |
| Desactivar la tarea de desfragmentación | La reactiva | Esa tarea es la que ejecuta el TRIM semanal en SSD |
| "Limpiar el registro" | **Nunca** | Sin beneficio medible, con riesgo real |

## Seguridad

El módulo de debloat usa **cinco capas**, porque una blocklist sola no cubre dependencias que la lista no anticipó:

1. **Blocklist inviolable** de 40 servicios. Ningún parámetro la saltea.
2. **Dependencias en vivo**: si algo que depende del servicio arranca en Automatic, rechaza.
3. **Medición previa**: un servicio detenido consume cero ciclos y lo dice.
4. **Manual por defecto** en vez de Disabled.
5. **Ledger** con StartupType y Status previos.

El antivirus **nunca** se modifica por script: Microsoft desaconseja tocar `WinDefend` y Tamper Protection lo bloquea. ZenOpti solo detecta y deriva a Seguridad de Windows.

## Estado de las pruebas

Probado en Windows 10 (equipo de desarrollo):

- ✅ Seguridad, respaldo y punto de restauración
- ✅ Red, Sistema, Auditoría, Limpieza
- ✅ Ledger: round-trip completo verificado por auto-test
- ⚠️ Juegos y Debloat: implementados, sin ejecutar en equipo real
- ⚠️ Windows 11: sin verificar de punta a punta

Si lo probás en otra configuración, los reportes son bienvenidos.

## Limitaciones conocidas

- **Bufferbloat**: solo satura la bajada. Consume hasta 500 MB de datos reales. Depende de Cloudflare/OVH. Contrastar con [waveform.com](https://www.waveform.com/tools/bufferbloat).
- **Latencia**: ICMP puede estar despriorizado. Una diferencia de pocos ms entre dos mediciones no prueba nada — repetir varias veces.
- **Nagle**: los juegos competitivos usan UDP, donde Nagle no interviene. El efecto real es menor al que se le atribuye.
- **Servicios en svchost compartido**: las cifras son del proceso host, no del servicio aislado. Se marca con `SharedHost`.
- **Windows Update** puede revertir la telemetría en actualizaciones de característica.
- **Limpieza de disco**: un archivo borrado no vuelve. Es el único módulo donde el ledger no cubre todo.
- **No mide DPC latency ni frame times.** Es la funcionalidad pendiente más importante.

## Notas de desarrollo

Dos trampas de PowerShell que costaron horas y están documentadas para que no vuelvan a aparecer.

### Nunca castear con `[int]` un valor que no controlás

Un DWORD de `0xFFFFFFFF` vuelve de `Get-ItemProperty` como **4294967295** y `[int]` desborda. Varios drivers devuelven `"Unknown"` donde se espera un número. Apareció **tres veces**: `SpindleSpeed`, `NetworkThrottlingIndex` y `DisableDeleteNotify`.

```powershell
# MAL — lanza con 4294967295 o con "Unknown"
if ([int]$valor -eq 0) { ... }

# BIEN
$n = 0L
if ([int64]::TryParse("$valor", [ref]$n) -and $n -eq 0) { ... }
```

Ojo con la asimetría: `(Get-Item $k).GetValue($n)` devuelve `-1` para ese mismo DWORD, pero `Get-ItemProperty` devuelve `4294967295`. Mismo patrón de bits, leído con y sin signo.

### `@($lista)` sobre un `List[object]` dentro de un literal

```powershell
# MAL — ArgumentException que no dice qué clave lo causó
$obj = [pscustomobject]@{ Entries = @($miList) }

# BIEN — funciona sobre List, array o $null, sin chequear tipo
$arr = @(); foreach ($e in $miList) { $arr += $e }
$obj = [pscustomobject]@{ Entries = $arr }
```

`@($miList | Where-Object {...})` **sí** es seguro: el `@()` se aplica a la salida de un pipeline, que ya viene enumerada.

### Comandos nativos y `$ErrorActionPreference = 'Stop'`

El stderr de un `.exe` redirigido con `2>&1` se convierte en error **terminante**, aunque el programa haya salido bien. `powercfg`, `bcdedit` y `dism` escriben avisos por stderr de forma rutinaria. Usar el helper `Invoke-ZenNative`.

### Salidas localizadas

`netsh`, `powercfg /q` y los contadores de rendimiento están **traducidos**. Un parseo por texto en inglés se rompe en un Windows en español. Preferir cmdlets (`Get-NetTCPSetting`), clases WMI (`Win32_PerfRawData_*`) o estructura posicional.

## Archivos generados

```
%ProgramData%\ZenOpti\
  Backups\<timestamp>\     export .reg + manifest.json + Restore-ZenOptiBackup.ps1
  ChangeSets\              ledgers JSON para -Undo
  Snapshots\               líneas base para el informe
  Quarantine\<timestamp>\  archivos en cuarentena, reversibles
  Logs\                    log diario
```

## Licencia

[MIT](LICENSE) — Damián Nieto
