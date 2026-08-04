#Requires -Version 5.1
<#
.SYNOPSIS
    ZenOpti - programa principal con menu interactivo.
.DESCRIPTION
    Flujo: permisos -> diagnostico -> optimizacion -> reversion -> informe.

    Regla innegociable heredada del modulo de seguridad: ninguna optimizacion
    se aplica sin punto de restauracion y respaldo del registro. El menu no
    ofrece forma de saltearla.

    Para uso desatendido (tareas programadas, CI) usar Start-ZenOpti.ps1, que
    expone los mismos modulos por parametros sin interaccion.
.EXAMPLE
    .\ZenOpti.ps1
#>
[CmdletBinding()]
param(
    [string]$PingTarget = '1.1.1.1'
)

$ErrorActionPreference = 'Stop'

# ===========================================================================
# Preflight: se ejecuta ANTES de cargar nada
# ===========================================================================
# Al copiar la carpeta a otra maquina, los fallos tipicos ocurren antes de que
# exista cualquier manejo de errores, y la ventana se cierra sin decir nada.
# Esto los detecta y los explica.

function Show-ZenPreflightError {
    param([string]$Titulo, [string[]]$Lineas)
    Write-Host ''
    Write-Host '  =============================================' -ForegroundColor Red
    Write-Host "   $Titulo" -ForegroundColor Red
    Write-Host '  =============================================' -ForegroundColor Red
    foreach ($l in $Lineas) { Write-Host "   $l" -ForegroundColor Yellow }
    Write-Host ''
    Write-Host '   Enter para cerrar...' -NoNewline -ForegroundColor DarkGray
    $null = Read-Host
}

# --- Version de PowerShell --------------------------------------------------
if ($PSVersionTable.PSVersion.Major -lt 5) {
    Show-ZenPreflightError -Titulo 'VERSION DE POWERSHELL INSUFICIENTE' -Lineas @(
        "Detectada: $($PSVersionTable.PSVersion)"
        'ZenOpti necesita Windows PowerShell 5.1 o superior.'
    )
    exit 1
}

# --- Que el script sepa donde esta ------------------------------------------
if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) {
    Show-ZenPreflightError -Titulo 'NO SE PUDO DETERMINAR LA CARPETA DEL SCRIPT' -Lineas @(
        'Esto pasa al pegar el contenido en la consola en vez de ejecutar el archivo.'
        'Ejecutalo asi:  .\ZenOpti.ps1    o usa ZenOpti.cmd'
    )
    exit 1
}

$moduleDir = Join-Path $PSScriptRoot 'modules'

# --- Copia completa? ---------------------------------------------------------
$requeridos = @(
    'ZenOpti.Safety', 'ZenOpti.ChangeLedger', 'ZenOpti.Network', 'ZenOpti.Storage'
    'ZenOpti.Services', 'ZenOpti.Games', 'ZenOpti.Diagnostics', 'ZenOpti.Cleanup'
    'ZenOpti.Audit', 'ZenOpti.SelfTest'
)
if (-not (Test-Path -LiteralPath $moduleDir)) {
    Show-ZenPreflightError -Titulo 'FALTA LA CARPETA modules' -Lineas @(
        "Se buscaba en: $moduleDir"
        'Copia la carpeta ZenOpti COMPLETA, no solo el .ps1 principal.'
    )
    exit 1
}
$faltantes = @()
foreach ($m in $requeridos) {
    if (-not (Test-Path -LiteralPath (Join-Path $moduleDir "$m.psm1"))) { $faltantes += $m }
}
if ($faltantes.Count) {
    Show-ZenPreflightError -Titulo 'LA COPIA ESTA INCOMPLETA' -Lineas (
        @('Faltan estos modulos en la carpeta "modules":') + ($faltantes | ForEach-Object { "  - $_.psm1" })
    )
    exit 1
}

# --- Archivos marcados como "de otro equipo" (Mark of the Web) --------------
# Windows marca con un flujo alternativo los archivos que vienen de otra
# maquina, de un zip o de una descarga. Import-Module los rechaza, y el error
# no menciona la marca: dice que no se pueden ejecutar scripts.
try {
    $bloqueados = @(
        Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -eq '.ps1' -or $_.Extension -eq '.psm1' } |
            Where-Object { Get-Item -LiteralPath $_.FullName -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue }
    )
    if ($bloqueados.Count) {
        Write-Host ''
        Write-Host ("  {0} archivo(s) venian marcados como copiados de otro equipo." -f $bloqueados.Count) -ForegroundColor Yellow
        Write-Host '  Desbloqueando...' -ForegroundColor Gray
        foreach ($b in $bloqueados) { Unblock-File -LiteralPath $b.FullName -ErrorAction SilentlyContinue }
        Write-Host '  Listo.' -ForegroundColor Green
    }
} catch { }

# --- Directiva de ejecucion --------------------------------------------------
try {
    $pol = Get-ExecutionPolicy
    if ($pol -in @('Restricted', 'AllSigned')) {
        Write-Host ''
        Write-Host "  AVISO: la directiva de ejecucion es '$pol'." -ForegroundColor Yellow
        Write-Host '  Si algo falla al cargar modulos, arranca con ZenOpti.cmd,' -ForegroundColor Gray
        Write-Host '  que la evita sin cambiar la configuracion del equipo.' -ForegroundColor Gray
    }
} catch { }

# ===========================================================================
# Carga de modulos
# ===========================================================================
$modules = @(
    'ZenOpti.Safety'
    'ZenOpti.ChangeLedger'
    'ZenOpti.Network'
    'ZenOpti.Storage'
    'ZenOpti.Services'
    'ZenOpti.Games'
    'ZenOpti.Diagnostics'
    'ZenOpti.Cleanup'
    'ZenOpti.Audit'
    'ZenOpti.SelfTest'
)
# La carga ocurre ANTES del try/catch principal, asi que necesita el suyo: un
# error de sintaxis en cualquier .psm1 cerraria la ventana sin mostrar nada.
foreach ($m in $modules) {
    $p = Join-Path $moduleDir "$m.psm1"
    try {
        if (-not (Test-Path -LiteralPath $p)) { throw "No se encontro el archivo." }
        Import-Module $p -Force -DisableNameChecking -ErrorAction Stop
    }
    catch [System.Management.Automation.PSSecurityException] {
        # Caso tipico al copiar entre maquinas: la directiva de ejecucion o la
        # marca de origen bloquean el modulo. El mensaje nativo no lo explica.
        Write-Host ''
        Write-Host '  =============================================' -ForegroundColor Red
        Write-Host "   BLOQUEADO POR SEGURIDAD: $m" -ForegroundColor Red
        Write-Host '  =============================================' -ForegroundColor Red
        Write-Host ("   {0}" -f $_.Exception.Message) -ForegroundColor Gray
        Write-Host ''
        Write-Host '   Windows esta bloqueando el modulo por la directiva de' -ForegroundColor Yellow
        Write-Host '   ejecucion o por venir de otro equipo.' -ForegroundColor Yellow
        Write-Host ''
        Write-Host '   Solucion: arranca con ZenOpti.cmd en vez del .ps1.' -ForegroundColor Green
        Write-Host '   Ese lanzador desbloquea los archivos y evita la directiva' -ForegroundColor Gray
        Write-Host '   sin cambiar la configuracion del equipo.' -ForegroundColor Gray
        Write-Host ''
        Write-Host '   Enter para cerrar...' -NoNewline -ForegroundColor DarkGray
        $null = Read-Host
        exit 1
    }
    catch {
        Write-Host ''
        Write-Host '  =============================================' -ForegroundColor Red
        Write-Host "   NO SE PUDO CARGAR EL MODULO: $m" -ForegroundColor Red
        Write-Host '  =============================================' -ForegroundColor Red
        Write-Host ("   Ruta : {0}" -f $p) -ForegroundColor DarkGray
        Write-Host ("   Error: {0}" -f $_.Exception.Message) -ForegroundColor Red
        if ($_.InvocationInfo -and $_.InvocationInfo.ScriptLineNumber) {
            Write-Host ("   Linea: {0}" -f $_.InvocationInfo.ScriptLineNumber) -ForegroundColor DarkGray
        }
        Write-Host ''
        Write-Host '   Suele ser un error de sintaxis en ese .psm1.' -ForegroundColor Yellow
        Write-Host '   Enter para cerrar...' -NoNewline -ForegroundColor DarkGray
        $null = Read-Host
        exit 1
    }
}

# Estado de la sesion.
$script:Guard          = $null   # resultado del checkpoint de seguridad
$script:BeforeSnapshot = $null
$script:AfterSnapshot  = $null
$script:SessionLedgers = New-Object System.Collections.Generic.List[string]

# ===========================================================================
# Utilidades de interfaz
# ===========================================================================

function Show-ZenBanner {
    Clear-Host
    Write-Host ''
    Write-Host '  +--------------------------------------------------+' -ForegroundColor Cyan
    Write-Host '  |                    Z e n O p t i                 |' -ForegroundColor Cyan
    Write-Host '  |     Optimizacion de latencia y frame pacing      |' -ForegroundColor Cyan
    Write-Host '  +--------------------------------------------------+' -ForegroundColor Cyan
    Write-Host ''
}

function Show-ZenStatusBar {
    $sec = if ($script:Guard -and $script:Guard.SafeToProceed) { 'RESPALDADO' } else { 'sin respaldo' }
    $secColor = if ($script:Guard -and $script:Guard.SafeToProceed) { 'Green' } else { 'Yellow' }
    $snap = if ($script:BeforeSnapshot) { 'capturado' } else { 'no capturado' }
    $snapColor = if ($script:BeforeSnapshot) { 'Green' } else { 'DarkGray' }

    Write-Host '   Estado: ' -NoNewline -ForegroundColor DarkGray
    Write-Host $sec -NoNewline -ForegroundColor $secColor
    Write-Host '  |  Snapshot inicial: ' -NoNewline -ForegroundColor DarkGray
    Write-Host $snap -NoNewline -ForegroundColor $snapColor
    Write-Host ('  |  Cambios en esta sesion: {0}' -f $script:SessionLedgers.Count) -ForegroundColor DarkGray
    Write-Host ''
}

function Read-ZenChoice {
    param([string]$Prompt = '  Opcion')
    Write-Host ''
    Write-Host "$Prompt : " -NoNewline -ForegroundColor White
    return (Read-Host)
}

<#
.SYNOPSIS
    Ejecuta una accion del menu sin que un error cierre el programa.
.DESCRIPTION
    Con $ErrorActionPreference='Stop', cualquier error terminante que no se
    atrape sube por la pila, termina el script y CIERRA LA VENTANA -- llevandose
    el mensaje de error antes de que se pueda leer. Esto envuelve cada accion:
    muestra el error con archivo y linea, lo escribe al log y vuelve al menu.
#>
function Invoke-ZenAction {
    param(
        [Parameter(Mandatory)][scriptblock]$Action,
        [string]$Name = 'la accion'
    )
    try {
        & $Action
    } catch {
        $err  = $_
        $file = if ($err.InvocationInfo -and $err.InvocationInfo.ScriptName) {
                    Split-Path -Leaf $err.InvocationInfo.ScriptName
                } else { '(desconocido)' }
        $line = if ($err.InvocationInfo) { $err.InvocationInfo.ScriptLineNumber } else { 0 }

        Write-Host ''
        Write-Host '  ---------------------------------------------' -ForegroundColor Red
        Write-Host "   ERROR en $Name" -ForegroundColor Red
        Write-Host '  ---------------------------------------------' -ForegroundColor Red
        Write-Host ("   {0}" -f $err.Exception.Message) -ForegroundColor Red
        Write-Host ("   Origen: {0}, linea {1}" -f $file, $line) -ForegroundColor DarkGray
        if ($err.InvocationInfo -and $err.InvocationInfo.Line) {
            Write-Host ("   Codigo: {0}" -f $err.InvocationInfo.Line.Trim()) -ForegroundColor DarkGray
        }
        Write-Host ("   Tipo  : {0}" -f $err.Exception.GetType().FullName) -ForegroundColor DarkGray
        Write-Host ''
        Write-Host '   El programa NO se cerro. Podes seguir usando el menu.' -ForegroundColor Yellow

        try {
            Write-ZenLog -Message ("ERROR en {0}: {1} [{2}:{3}]" -f $Name, $err.Exception.Message, $file, $line) -Level ERROR
            Write-ZenLog -Message ("Stack: {0}" -f $err.ScriptStackTrace) -Level ERROR
        } catch { }
    }
}

function Wait-ZenKey {
    Write-Host ''
    Write-Host '  Enter para volver...' -NoNewline -ForegroundColor DarkGray
    $null = Read-Host
}

function Confirm-ZenAction {
    param([string]$Message)
    Write-Host ''
    Write-Host "  $Message (S/N): " -NoNewline -ForegroundColor Yellow
    $a = Read-Host
    return ($a -match '^[sSyY]')
}

function Show-ZenTable {
    param($Rows, [string]$Title)
    if ($Title) {
        Write-Host ''
        Write-Host "  $Title" -ForegroundColor Cyan
    }
    $items = @($Rows)
    if (-not $items.Count) {
        Write-Host '   (sin datos)' -ForegroundColor DarkGray
        return
    }
    # Un solo objeto con muchas propiedades se corta en Format-Table; los
    # resultados de diagnostico son casi siempre un objeto unico, asi que se
    # muestran como lista.
    $text = if ($items.Count -eq 1) {
        $items | Format-List | Out-String -Width 200
    } else {
        $items | Format-Table -AutoSize | Out-String -Width 200
    }
    foreach ($line in ($text -split "`r?`n")) {
        if ($line.Trim()) { Write-Host "   $line" }
    }
}

# ===========================================================================
# 1. Verificacion de permisos
# ===========================================================================

function Initialize-ZenSession {
    Show-ZenBanner
    Write-Host '  [1/5] Verificando permisos...' -ForegroundColor White
    Write-Host ''

    if (-not (Test-ZenAdministrator)) {
        Write-Host '  Esta sesion NO tiene privilegios de Administrador.' -ForegroundColor Red
        Write-Host '  ZenOpti necesita elevacion para crear el punto de restauracion' -ForegroundColor Gray
        Write-Host '  y modificar el registro del sistema.' -ForegroundColor Gray
        Write-Host ''
        if (Confirm-ZenAction 'Relanzar como Administrador?') {
            Test-ZenAdministrator -Relaunch -ScriptPath $PSCommandPath | Out-Null
        }
        Write-Host ''
        Write-Host '  Cerrando: sin elevacion no se puede continuar de forma segura.' -ForegroundColor Red
        return $false
    }

    Initialize-ZenLog | Out-Null
    Write-Host '  Permisos de Administrador confirmados.' -ForegroundColor Green

    # Auto-test de las listas de servicios antes de ofrecer nada.
    if (-not (Test-ZenServiceModule)) {
        Write-Host '  ADVERTENCIA: el modulo de servicios tiene listas inconsistentes.' -ForegroundColor Red
        Write-Host '  El menu de Debloat quedara deshabilitado.' -ForegroundColor Yellow
        $script:ServicesDisabled = $true
    }

    Start-Sleep -Milliseconds 700
    return $true
}

# ===========================================================================
# Guarda de seguridad: se ejecuta antes de la PRIMERA optimizacion
# ===========================================================================

function Assert-ZenSafety {
    if ($script:Guard -and $script:Guard.SafeToProceed) { return $true }

    Write-Host ''
    Write-Host '  Antes de aplicar cambios hay que respaldar el sistema.' -ForegroundColor Yellow
    Write-Host '  Esto crea un punto de restauracion y exporta las claves del registro' -ForegroundColor Gray
    Write-Host '  que se van a modificar. Puede tardar entre 1 y 3 minutos.' -ForegroundColor Gray

    if (-not (Confirm-ZenAction 'Continuar con el respaldo?')) {
        Write-Host '  Cancelado. No se aplico ningun cambio.' -ForegroundColor Yellow
        return $false
    }

    Write-Host ''
    $script:Guard = Invoke-ZenSafetyCheckpoint -Scope All

    if (-not $script:Guard.SafeToProceed) {
        Write-Host ''
        Write-Host '  ABORTADO: no se pudo respaldar el sistema.' -ForegroundColor Red
        Write-Host ("  Motivo: {0}" -f $script:Guard.RestorePoint.Message) -ForegroundColor Gray
        Write-Host '  No se aplico ningun cambio.' -ForegroundColor Red
        return $false
    }

    Write-Host ''
    Write-Host '  Sistema respaldado. Es seguro continuar.' -ForegroundColor Green
    return $true
}

function Register-ZenSessionLedger {
    param($Result)
    if ($Result -and $Result.LedgerPath) {
        $script:SessionLedgers.Add($Result.LedgerPath)
    }
}

# ===========================================================================
# 2. Menu de diagnostico
# ===========================================================================

function Show-ZenDiagnosticsMenu {
    while ($true) {
        Show-ZenBanner
        Show-ZenStatusBar
        Write-Host '  [2/5] DIAGNOSTICO' -ForegroundColor White
        Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray
        Write-Host '   1) Ping, jitter y perdida de paquetes'
        Write-Host '   2) Bufferbloat (latencia bajo carga, consume hasta 500 MB)'
        Write-Host '   3) Estado de servicios'
        Write-Host '   4) Adaptador de red y DNS'
        Write-Host '   5) Plan del pagefile y discos'
        Write-Host ''
        Write-Host '   6) Snapshot completo ANTES (guarda linea base)' -ForegroundColor Green
        Write-Host ''
        Write-Host '   0) Volver'

        switch ((Read-ZenChoice)) {
            '1' {
                Invoke-ZenAction -Name 'medicion de latencia' -Action {
                    Write-Host ''
                    $r = Measure-ZenLatency -Target $PingTarget -Count 30
                    Show-ZenTable -Rows $r -Title "Latencia a $PingTarget"
                }
                Wait-ZenKey
            }
            '2' {
                Invoke-ZenAction -Name 'test de bufferbloat' -Action {
                    Write-Host ''
                    Write-Host '  Este test satura el enlace con descargas en paralelo.' -ForegroundColor Yellow
                    Write-Host '  Consume hasta 500 MB de datos reales. Cuanto mas rapida tu' -ForegroundColor Yellow
                    Write-Host '  conexion, mas datos hacen falta para saturarla.' -ForegroundColor Yellow
                    Write-Host '  NO lo corras en una conexion con limite de datos.' -ForegroundColor Red
                    if (Confirm-ZenAction 'Continuar?') {
                        Write-Host ''
                        # 3 conexiones, no 4: con 4 Cloudflare devuelve 429.
                        $r = Test-ZenBufferbloat -Target $PingTarget -Connections 3 -MaxDataMB 500
                        Show-ZenTable -Rows $r -Title 'Bufferbloat'
                        if ($r.Note) { Write-Host "  Nota: $($r.Note)" -ForegroundColor Yellow }
                    }
                }
                Wait-ZenKey
            }
            '3' {
                Invoke-ZenAction -Name 'estado de servicios' -Action {
                    Show-ZenTable -Rows (Get-ZenServiceReport) -Title 'Servicios'
                    Write-Host '  Los marcados PROTEGIDO estan en la blocklist y no se tocan nunca.' -ForegroundColor DarkGray
                }
                Wait-ZenKey
            }
            '4' {
                Invoke-ZenAction -Name 'consulta de adaptador y DNS' -Action {
                    $a = Get-ZenActiveAdapter
                    if ($a) {
                        Show-ZenTable -Rows $a -Title 'Adaptador activo'
                        Show-ZenTable -Rows (Get-DnsClientServerAddress -InterfaceIndex $a.InterfaceIndex |
                            Select-Object InterfaceAlias, AddressFamily, @{n='Servidores';e={$_.ServerAddresses -join ', '}}) -Title 'DNS'
                    }
                }
                Wait-ZenKey
            }
            '5' {
                Invoke-ZenAction -Name 'plan de pagefile y discos' -Action {
                    Show-ZenPagefilePlan
                    Show-ZenTable -Rows (Get-ZenStorageVolume) -Title 'Volumenes'
                }
                Wait-ZenKey
            }
            '6' {
                Invoke-ZenAction -Name 'captura del snapshot inicial' -Action {
                    Write-Host ''
                    $bb = Confirm-ZenAction 'Incluir bufferbloat? (consume hasta 500 MB, tarda mas)'
                    Write-Host ''
                    $script:BeforeSnapshot = New-ZenSnapshot -Label 'before' -Target $PingTarget -IncludeBufferbloat:$bb
                    Write-Host ''
                    Write-Host '  Linea base capturada. Ahora podes optimizar y comparar despues.' -ForegroundColor Green
                }
                Wait-ZenKey
            }
            '0' { return }
            default { }
        }
    }
}

# ===========================================================================
# 3. Menu de optimizacion
# ===========================================================================

function Show-ZenOptimizationMenu {
    while ($true) {
        Show-ZenBanner
        Show-ZenStatusBar

        if (-not $script:BeforeSnapshot) {
            Write-Host '   Sin snapshot inicial: no vas a poder comparar antes/despues.' -ForegroundColor Yellow
            Write-Host '   Recomendado: Diagnostico -> opcion 6 antes de optimizar.' -ForegroundColor DarkGray
            Write-Host ''
        }

        Write-Host '  [3/5] OPTIMIZACION' -ForegroundColor White
        Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray
        Write-Host '   1) Red        - Nagle, DNS Cloudflare, EEE, interrupt moderation'
        Write-Host '   2) Sistema    - pagefile fijo y TRIM en SSD'
        Write-Host '   3) Juegos     - MMCSS y Game DVR'
        if ($script:ServicesDisabled) {
            Write-Host '   4) Debloat    - DESHABILITADO (listas inconsistentes)' -ForegroundColor Red
        } else {
            Write-Host '   4) Debloat    - telemetria y servicios inutiles'
        }
        Write-Host ''
        Write-Host '   5) Aplicar TODO en orden' -ForegroundColor Green
        Write-Host ''
        Write-Host '   0) Volver'

        $choice = Read-ZenChoice
        if ($choice -eq '0') { return }
        if ($choice -notin @('1', '2', '3', '4', '5')) { continue }
        if ($choice -eq '4' -and $script:ServicesDisabled) { continue }

        # Se toma el VALOR DE RETORNO de Invoke-ZenAction en vez de asignar
        # dentro del scriptblock: '&' ejecuta en un scope hijo, asi que una
        # asignacion ahi adentro crearia una variable local y el padre seguiria
        # viendo el valor viejo. Si la accion falla no devuelve nada -> $null.
        $safe = Invoke-ZenAction -Name 'checkpoint de seguridad' -Action { Assert-ZenSafety }
        if ($safe -ne $true) { Wait-ZenKey; continue }

        Write-Host ''
        Invoke-ZenAction -Name 'aplicacion de optimizaciones' -Action {
            switch ($choice) {
                '1' { Register-ZenSessionLedger (Invoke-ZenNetworkOptimization) }
                '2' { Register-ZenSessionLedger (Invoke-ZenStorageOptimization) }
                '3' { Register-ZenSessionLedger (Invoke-ZenGameOptimization) }
                '4' {
                    $sm = Confirm-ZenAction 'Evaluar SysMain midiendo su consumo? (tarda ~10 s)'
                    Register-ZenSessionLedger (Invoke-ZenServiceCleanup -IncludeSysMain:$sm)
                }
                '5' {
                    # Cada fase va en su propio Invoke-ZenAction: si una falla,
                    # las demas igual se aplican y el ledger de las que si
                    # corrieron queda guardado.
                    Invoke-ZenAction -Name 'optimizacion de red'     -Action { Register-ZenSessionLedger (Invoke-ZenNetworkOptimization) }
                    Invoke-ZenAction -Name 'optimizacion de sistema' -Action { Register-ZenSessionLedger (Invoke-ZenStorageOptimization) }
                    Invoke-ZenAction -Name 'optimizacion de juegos'  -Action { Register-ZenSessionLedger (Invoke-ZenGameOptimization -SkipMmcss) }
                    if (-not $script:ServicesDisabled) {
                        Invoke-ZenAction -Name 'debloat de servicios' -Action { Register-ZenSessionLedger (Invoke-ZenServiceCleanup) }
                    }
                }
            }
        }

        Write-Host ''
        Write-Host '  Listo. Reinicia el equipo para que todo tome efecto.' -ForegroundColor Yellow
        Wait-ZenKey
    }
}

# ===========================================================================
# Auditoria: que dejaron aplicado otras herramientas
# ===========================================================================

function Show-ZenAuditMenu {
    while ($true) {
        Show-ZenBanner
        Show-ZenStatusBar
        Write-Host '  AUDITORIA DEL SISTEMA' -ForegroundColor White
        Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray
        Write-Host '   Detecta ajustes que se apartan del default documentado de' -ForegroundColor Gray
        Write-Host '   Windows: los tuyos, los de otra herramienta o los de una guia.' -ForegroundColor Gray
        Write-Host '   No dicta veredictos: dice cual es el default y cual la contrapartida.' -ForegroundColor Gray

        # $null = no se pudo analizar. @() = analizado y sin hallazgos. La
        # diferencia importa: si la auditoria falla, decir "sistema limpio"
        # seria peor que no decir nada.
        $script:UltimaAuditoria = $null
        Invoke-ZenAction -Name 'auditoria' -Action {
            Write-Host ''
            Write-Host '   Analizando...' -ForegroundColor DarkGray
            $script:UltimaAuditoria = @(Get-ZenAuditReport)
        }

        Write-Host ''
        if ($null -eq $script:UltimaAuditoria) {
            Write-Host '   LA AUDITORIA NO PUDO COMPLETARSE.' -ForegroundColor Red
            Write-Host '   El error esta arriba. NO significa que el sistema este limpio:' -ForegroundColor Yellow
            Write-Host '   significa que no se pudo verificar.' -ForegroundColor Yellow
            Wait-ZenKey
            return
        }

        $hallazgos = @($script:UltimaAuditoria)

        if (-not $hallazgos.Count) {
            Write-Host '   Sin hallazgos. Nada fuera del default documentado.' -ForegroundColor Green
        } else {
            foreach ($h in $hallazgos) {
                $col = switch ($h.Severidad) { 'Alta' { 'Red' } 'Media' { 'Yellow' } default { 'Gray' } }
                Write-Host ('   [{0,-5}] {1}' -f $h.Severidad, $h.Titulo) -ForegroundColor $col
                Write-Host ('           ahora: {0}   |   default: {1}' -f $h.Actual, $h.PorDefecto) -ForegroundColor DarkGray
            }
        }

        Write-Host ''
        Write-Host '   1) Ver el detalle de cada hallazgo'
        Write-Host '   2) Corregir hallazgos (uno por uno)'
        Write-Host '   3) Plan de energia y core parking'
        Write-Host ''
        Write-Host '   0) Volver'

        switch ((Read-ZenChoice)) {
            '1' {
                Invoke-ZenAction -Name 'detalle de auditoria' -Action {
                    foreach ($h in $hallazgos) {
                        $col = switch ($h.Severidad) { 'Alta' { 'Red' } 'Media' { 'Yellow' } default { 'Gray' } }
                        Write-Host ''
                        Write-Host ('   {0}  [{1}]' -f $h.Titulo, $h.Severidad) -ForegroundColor $col
                        Write-Host ('   Ahora: {0}    Default: {1}' -f $h.Actual, $h.PorDefecto) -ForegroundColor Gray
                        Write-Host ('   {0}' -f $h.Detalle) -ForegroundColor DarkGray
                    }
                }
                Wait-ZenKey
            }
            '2' {
                Invoke-ZenAction -Name 'correccion de hallazgos' -Action {
                    if (-not $hallazgos.Count) { Write-Host '  Nada que corregir.' -ForegroundColor Green; return }

                    $corregibles = @($hallazgos | Where-Object { $_.Fixable })
                    if (-not $corregibles.Count) {
                        Write-Host ''
                        Write-Host '  Ninguno de los hallazgos se corrige automaticamente.' -ForegroundColor Yellow
                        Write-Host '  Mira el detalle (opcion 1): cada uno explica como resolverlo a mano.' -ForegroundColor Gray
                        return
                    }

                    $safe = Assert-ZenSafety
                    if ($safe -ne $true) { return }

                    $elegidos = @()
                    foreach ($h in $corregibles) {
                        Write-Host ''
                        $col = switch ($h.Severidad) { 'Alta' { 'Red' } 'Media' { 'Yellow' } default { 'Gray' } }
                        Write-Host ('   {0}  [{1}]' -f $h.Titulo, $h.Severidad) -ForegroundColor $col
                        Write-Host ('   {0}' -f $h.Detalle) -ForegroundColor DarkGray
                        if (Confirm-ZenAction 'Corregir?') { $elegidos += $h.Id }
                    }
                    if (-not $elegidos.Count) { Write-Host ''; Write-Host '  No se eligio nada.' -ForegroundColor Yellow; return }

                    Write-Host ''
                    $r = Invoke-ZenAudit -Fix $elegidos
                    Register-ZenSessionLedger $r
                    Write-Host ''
                    Write-Host ('  Corregidos: {0}' -f $r.Fixed) -ForegroundColor Green
                }
                Wait-ZenKey
            }
            '3' {
                Invoke-ZenAction -Name 'plan de energia' -Action {
                    $plan = Get-ZenActivePowerScheme
                    Write-Host ''
                    Write-Host ('   Plan activo: {0}' -f $(if ($plan) { $plan.Nombre } else { 'desconocido' })) -ForegroundColor Cyan
                    Write-Host ''
                    Write-Host '   Estos planes desactivan el ahorro de energia: en un portatil' -ForegroundColor Yellow
                    Write-Host '   recortan la autonomia de forma notoria y suben la temperatura.' -ForegroundColor Yellow
                    Write-Host '   La ganancia frente a Alto rendimiento suele ser chica.' -ForegroundColor Yellow
                    Write-Host ''
                    Write-Host '    1) Alto rendimiento'
                    Write-Host '    2) Ultimate Performance'
                    Write-Host '    3) Volver a Equilibrado'
                    Write-Host '    0) Cancelar'

                    $op = Read-ZenChoice -Prompt '  Plan'
                    if ($op -eq '0' -or -not $op) { return }

                    $elegido = switch ($op) { '1' { 'HighPerformance' } '2' { 'Ultimate' } '3' { 'Balanced' } default { $null } }
                    if (-not $elegido) { return }

                    $safe = Assert-ZenSafety
                    if ($safe -ne $true) { return }

                    $cp = $false
                    if ($elegido -ne 'Balanced') {
                        $cp = Confirm-ZenAction 'Desactivar tambien el core parking? (mas consumo en reposo)'
                    }

                    Write-Host ''
                    $cs = New-ZenChangeSet -Name 'Power'
                    $null = Set-ZenPowerPlan -ChangeSet $cs -Plan $elegido -DisableCoreParking:$cp
                    if ($cs.Entries.Count -gt 0) {
                        $p = Save-ZenChangeSet -ChangeSet $cs
                        $script:SessionLedgers.Add($p)
                    }
                }
                Wait-ZenKey
            }
            '0' { return }
            default { }
        }
    }
}

# ===========================================================================
# Limpieza de disco
# ===========================================================================

<#
.SYNOPSIS
    Muestra el resultado de una limpieza distinguiendo borrado de cuarentena.
.DESCRIPTION
    Lo movido a cuarentena NO libero disco todavia. Mostrar un unico total
    seria enganoso, asi que se separan y se ofrece purgar en el momento.
#>
function Show-ZenCleanupOutcome {
    param($Result)

    Write-Host ''
    Write-Host ('  Espacio liberado : {0}' -f $Result.FreedText) -ForegroundColor Green

    if ($Result.QuarantinedBytes -gt 0) {
        Write-Host ('  En cuarentena    : {0}' -f $Result.QuarantinedText) -ForegroundColor Yellow
        Write-Host '  La cuarentena es reversible desde el menu 4, pero todavia' -ForegroundColor Gray
        Write-Host '  ocupa disco. Se libera recien al purgarla.' -ForegroundColor Gray
        Write-Host ''
        if (Confirm-ZenAction 'Purgar la cuarentena ahora? (deja de ser reversible)') {
            $null = Clear-ZenQuarantine -OlderThanDays 0
            Write-Host ('  Liberado en total: {0}' -f (
                '{0:N2} GB' -f ($Result.PotentialBytes / 1GB))) -ForegroundColor Green
        }
    }

    if ($Result.Blocked -gt 0) {
        Write-Host ('  {0} archivo(s) en uso omitidos. Es normal.' -f $Result.Blocked) -ForegroundColor DarkGray
    }

    $fallos = @($Result.Results | Where-Object { "$($_.Detalle)" -like 'FALLO:*' })
    if ($fallos.Count) {
        Write-Host ''
        Write-Host '  Categorias que fallaron (las demas si se aplicaron):' -ForegroundColor Yellow
        foreach ($f in $fallos) { Write-Host ("   - {0}: {1}" -f $f.Nombre, $f.Detalle) -ForegroundColor DarkGray }
    }
}

function Show-ZenCleanupMenu {
    while ($true) {
        Show-ZenBanner
        Show-ZenStatusBar
        Write-Host '  LIMPIEZA DE DISCO' -ForegroundColor White
        Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray
        Write-Host '   Este es el unico modulo donde el ledger no puede salvarte del todo:' -ForegroundColor Yellow
        Write-Host '   un archivo borrado no vuelve. Lo chico va a cuarentena reversible;' -ForegroundColor Gray
        Write-Host '   lo grande se elimina directo y se avisa antes.' -ForegroundColor Gray

        $reporte = $null
        Invoke-ZenAction -Name 'analisis de limpieza' -Action {
            Write-Host ''
            Write-Host '   Analizando...' -ForegroundColor DarkGray
            $script:UltimoReporte = Get-ZenCleanupReport
        }
        $reporte = @($script:UltimoReporte)

        Write-Host ''
        Write-Host ('   {0,-20} {1,-9} {2,10} {3,8}  {4}' -f 'CATEGORIA', 'RIESGO', 'ESPACIO', 'ARCH.', 'POR DEFECTO') -ForegroundColor Cyan
        foreach ($r in $reporte) {
            $color = switch ($r.Riesgo) { 'Safe' { 'Gray' } 'Caution' { 'Yellow' } default { 'Red' } }
            Write-Host ('   {0,-20} {1,-9} {2,10} {3,8}  {4}' -f `
                $r.Id, $r.Riesgo, $r.Espacio, $r.Archivos, $(if ($r.PorDefecto) { 'si' } else { '-' })) -ForegroundColor $color
        }

        $totalSafe = ($reporte | Where-Object { $_.PorDefecto } | Measure-Object -Property Bytes -Sum).Sum
        Write-Host ''
        Write-Host ('   Limpieza segura liberaria: {0:N2} GB' -f ($totalSafe / 1GB)) -ForegroundColor Green
        Write-Host ''
        Write-Host '   1) Limpieza segura (solo categorias Safe)' -ForegroundColor Green
        Write-Host '   2) Elegir categorias una por una'
        Write-Host '   3) Ver detalle de cada categoria'
        Write-Host '   4) Purgar cuarentenas de mas de 7 dias'
        Write-Host ''
        Write-Host '   0) Volver'

        switch ((Read-ZenChoice)) {
            '1' {
                Invoke-ZenAction -Name 'limpieza segura' -Action {
                    if (Confirm-ZenAction 'Ejecutar la limpieza segura?') {
                        Write-Host ''
                        $r = Invoke-ZenCleanup
                        Register-ZenSessionLedger $r
                        Show-ZenCleanupOutcome -Result $r
                    }
                }
                Wait-ZenKey
            }
            '2' {
                Invoke-ZenAction -Name 'limpieza selectiva' -Action {
                    $elegidas = @()
                    foreach ($r in $reporte) {
                        if ($r.Espacio -eq '-' -and $r.Archivos -eq 0 -and $r.Riesgo -eq 'Safe') { continue }
                        Write-Host ''
                        $col = switch ($r.Riesgo) { 'Safe' { 'Gray' } 'Caution' { 'Yellow' } default { 'Red' } }
                        Write-Host ("   {0} [{1}] - {2}" -f $r.Categoria, $r.Riesgo, $r.Espacio) -ForegroundColor $col
                        Write-Host ("   {0}" -f $r.Detalle) -ForegroundColor DarkGray
                        if (Confirm-ZenAction 'Incluir?') { $elegidas += $r.Id }
                    }
                    if (-not $elegidas.Count) {
                        Write-Host ''
                        Write-Host '  No se eligio ninguna categoria.' -ForegroundColor Yellow
                        return
                    }
                    Write-Host ''
                    Write-Host ('  Se van a limpiar: {0}' -f ($elegidas -join ', ')) -ForegroundColor Cyan
                    if (Confirm-ZenAction 'Confirmar?') {
                        Write-Host ''
                        $r = Invoke-ZenCleanup -Id $elegidas
                        Register-ZenSessionLedger $r
                        Show-ZenCleanupOutcome -Result $r
                    }
                }
                Wait-ZenKey
            }
            '3' {
                Invoke-ZenAction -Name 'detalle de categorias' -Action {
                    foreach ($r in $reporte) {
                        Write-Host ''
                        $col = switch ($r.Riesgo) { 'Safe' { 'Green' } 'Caution' { 'Yellow' } default { 'Red' } }
                        Write-Host ("   {0}  [{1}]" -f $r.Categoria, $r.Riesgo) -ForegroundColor $col
                        Write-Host ("   {0}" -f $r.Detalle) -ForegroundColor Gray
                    }
                }
                Wait-ZenKey
            }
            '4' {
                Invoke-ZenAction -Name 'purga de cuarentena' -Action {
                    Write-Host ''
                    Write-Host '  Purgar deja de ser reversible lo que se limpio antes.' -ForegroundColor Yellow
                    if (Confirm-ZenAction 'Purgar cuarentenas de mas de 7 dias?') {
                        $null = Clear-ZenQuarantine -OlderThanDays 7
                    }
                }
                Wait-ZenKey
            }
            '0' { return }
            default { }
        }
    }
}

# ===========================================================================
# 4. Revertir cambios
# ===========================================================================

function Show-ZenUndoMenu {
    while ($true) {
        Show-ZenBanner
        Show-ZenStatusBar
        Write-Host '  [4/5] REVERTIR CAMBIOS' -ForegroundColor White
        Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray

        $sets = @(Get-ZenChangeSet)
        if (-not $sets.Count) {
            Write-Host '   No hay cambios registrados para revertir.' -ForegroundColor Gray
            Wait-ZenKey
            return
        }

        Write-Host '   Conjuntos de cambios disponibles:' -ForegroundColor Cyan
        for ($i = 0; $i -lt $sets.Count; $i++) {
            Write-Host ('    {0}) {1,-10} {2,3} cambios   {3}' -f `
                ($i + 1), $sets[$i].Name, $sets[$i].Changes, $sets[$i].CreatedUtc) -ForegroundColor Gray
        }
        Write-Host ''
        Write-Host '   A) Revertir TODO (del mas nuevo al mas viejo)' -ForegroundColor Yellow
        Write-Host '   R) Abrir Restaurar sistema (rstrui.exe)' -ForegroundColor Yellow
        Write-Host ''
        Write-Host '   0) Volver'

        $c = Read-ZenChoice
        if ($c -eq '0') { return }

        if ($c -match '^[aA]$') {
            Invoke-ZenAction -Name 'reversion completa' -Action {
                if (Confirm-ZenAction "Revertir los $($sets.Count) conjuntos?") {
                    $u = 0; $f = 0
                    foreach ($s in $sets) {
                        # Cada conjunto por separado: si uno falla, los otros
                        # igual se revierten.
                        Invoke-ZenAction -Name "reversion de '$($s.Name)'" -Action {
                            $r = Undo-ZenChangeSet -Path $s.Path
                            $script:LastUndone = $r.Undone; $script:LastFailed = $r.Failed
                        }
                        $u += $script:LastUndone; $f += $script:LastFailed
                        $script:LastUndone = 0; $script:LastFailed = 0
                    }
                    Write-Host ''
                    Write-Host ("  Revertidos: {0}   Fallos: {1}" -f $u, $f) -ForegroundColor Cyan
                    Write-Host '  Reinicia el equipo para completar la reversion.' -ForegroundColor Yellow
                }
            }
            Wait-ZenKey
            continue
        }

        if ($c -match '^[rR]$') {
            Write-Host ''
            Write-Host '  Abriendo Restaurar sistema. Busca el punto "Optimizacion_Previa".' -ForegroundColor Gray
            Start-Process -FilePath 'rstrui.exe'
            Wait-ZenKey
            continue
        }

        $idx = 0
        if ([int]::TryParse($c, [ref]$idx) -and $idx -ge 1 -and $idx -le $sets.Count) {
            $sel = $sets[$idx - 1]
            Invoke-ZenAction -Name "reversion de '$($sel.Name)'" -Action {
                if (Confirm-ZenAction "Revertir '$($sel.Name)' ($($sel.Changes) cambios)?") {
                    $r = Undo-ZenChangeSet -Path $sel.Path
                    Write-Host ''
                    Write-Host ("  Revertidos: {0} / {1}   Fallos: {2}" -f $r.Undone, $r.Total, $r.Failed) -ForegroundColor Cyan
                }
            }
            Wait-ZenKey
        }
    }
}

# ===========================================================================
# 5. Informe antes/despues
# ===========================================================================

function Show-ZenReport {
    Show-ZenBanner
    Write-Host '  [5/5] INFORME ANTES / DESPUES' -ForegroundColor White
    Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray

    $before = $script:BeforeSnapshot
    if (-not $before) {
        $cand = @(Get-ZenSnapshot | Where-Object { $_.Label -eq 'before' })
        if ($cand.Count) {
            $before = $cand[0].Data
            Write-Host ("  Usando el snapshot 'before' guardado del {0}" -f $cand[0].CreatedUtc) -ForegroundColor Gray
        }
    }

    if (-not $before) {
        Write-Host ''
        Write-Host '  No hay snapshot inicial. Sin linea base no hay con que comparar.' -ForegroundColor Yellow
        Write-Host '  Corre Diagnostico -> opcion 6 ANTES de optimizar.' -ForegroundColor Gray
        Wait-ZenKey
        return
    }

    Write-Host ''
    Write-Host '  Se va a capturar el estado actual para comparar.' -ForegroundColor Gray
    $bb = $null -ne $before.Bufferbloat
    if ($bb) { Write-Host '  Incluye bufferbloat porque la linea base lo tiene.' -ForegroundColor Gray }

    if (-not (Confirm-ZenAction 'Capturar estado actual?')) { return }

    Write-Host ''
    $script:AfterSnapshot = New-ZenSnapshot -Label 'after' -Target $PingTarget -IncludeBufferbloat:$bb

    $rows = Compare-ZenSnapshot -Before $before -After $script:AfterSnapshot

    Show-ZenBanner
    Write-Host '  INFORME ANTES / DESPUES' -ForegroundColor White
    Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray
    Show-ZenTable -Rows $rows

    Write-Host '  Como leer esto:' -ForegroundColor Cyan
    Write-Host '   - "aplicado" confirma que el tweak esta escrito. Eso es determinista.' -ForegroundColor Gray
    Write-Host '   - "MEJORA"/"EMPEORA" en latencia NO es concluyente con una sola' -ForegroundColor Gray
    Write-Host '     medicion: el ping varia solo por hora del dia, congestion del' -ForegroundColor Gray
    Write-Host '     proveedor y ruta. Repeti la medicion varias veces antes de' -ForegroundColor Gray
    Write-Host '     atribuirle el cambio a los tweaks.' -ForegroundColor Gray
    Write-Host '   - Se compara la MEDIANA, no el promedio, para que un pico aislado' -ForegroundColor Gray
    Write-Host '     no distorsione el resultado.' -ForegroundColor Gray

    $out = Join-Path (Join-Path $env:ProgramData 'ZenOpti') ('Informe_{0}.csv' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    try {
        $rows | Export-Csv -LiteralPath $out -NoTypeInformation -Encoding UTF8
        Write-Host ''
        Write-Host "  Informe guardado: $out" -ForegroundColor Green
    } catch {
        Write-Host "  No se pudo guardar el CSV: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    Wait-ZenKey
}

# ===========================================================================
# Menu principal
# ===========================================================================

function Show-ZenMainMenu {
    while ($true) {
        Show-ZenBanner
        Show-ZenStatusBar
        Write-Host '  MENU PRINCIPAL' -ForegroundColor White
        Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray
        Write-Host '   1) Diagnostico'
        Write-Host '   2) Optimizacion'
        Write-Host '   3) Auditoria  - que dejaron aplicado otras herramientas'
        Write-Host '   4) Limpieza de disco'
        Write-Host '   5) Revertir cambios'
        Write-Host '   6) Informe antes / despues'
        Write-Host ''
        Write-Host '   7) Ver blocklist de servicios protegidos' -ForegroundColor DarkGray
        Write-Host '   8) Auto-test (verifica que la reversion funcione)' -ForegroundColor DarkGray
        Write-Host ''
        Write-Host '   0) Salir'

        switch ((Read-ZenChoice)) {
            '1' { Invoke-ZenAction -Name 'menu de diagnostico'  -Action { Show-ZenDiagnosticsMenu } }
            '2' { Invoke-ZenAction -Name 'menu de optimizacion' -Action { Show-ZenOptimizationMenu } }
            '3' { Invoke-ZenAction -Name 'menu de auditoria'    -Action { Show-ZenAuditMenu } }
            '4' { Invoke-ZenAction -Name 'menu de limpieza'     -Action { Show-ZenCleanupMenu } }
            '5' { Invoke-ZenAction -Name 'menu de reversion'    -Action { Show-ZenUndoMenu } }
            '6' { Invoke-ZenAction -Name 'informe'              -Action { Show-ZenReport } }
            '7' {
                Invoke-ZenAction -Name 'blocklist' -Action {
                    Show-ZenTable -Rows (Get-ZenProtectedService) -Title 'Servicios protegidos (nunca se tocan)'
                }
                Wait-ZenKey
            }
            '8' {
                Invoke-ZenAction -Name 'auto-test' -Action {
                    Write-Host ''
                    Write-Host '  No modifica la configuracion del sistema: usa una clave' -ForegroundColor Gray
                    Write-Host '  sandbox en HKCU que se borra al terminar.' -ForegroundColor Gray
                    $null = Invoke-ZenSelfTest
                }
                Wait-ZenKey
            }
            '0' {
                Show-ZenBanner
                if ($script:SessionLedgers.Count) {
                    Write-Host '  Cambios aplicados en esta sesion:' -ForegroundColor Cyan
                    foreach ($l in $script:SessionLedgers) { Write-Host "   $l" -ForegroundColor DarkGray }
                    Write-Host ''
                    Write-Host '  Reinicia el equipo para que tomen efecto.' -ForegroundColor Yellow
                    Write-Host '  Para revertir mas adelante: .\ZenOpti.ps1 -> opcion 3' -ForegroundColor Gray
                }
                Write-Host ''
                return
            }
            default { }
        }
    }
}

# ===========================================================================
# Arranque
# ===========================================================================
$script:ServicesDisabled = $false
$script:LastUndone       = 0
$script:LastFailed       = 0
$script:UltimoReporte    = @()
$script:UltimaAuditoria  = @()

# Red de contencion final. Si algo escapa a los Invoke-ZenAction, se muestra
# aca y se espera una tecla: la ventana NO se cierra tragandose el error.
try {
    if (Initialize-ZenSession) {
        Show-ZenMainMenu
    }
}
catch {
    $err = $_
    Write-Host ''
    Write-Host '  =============================================' -ForegroundColor Red
    Write-Host '   ERROR NO CONTROLADO' -ForegroundColor Red
    Write-Host '  =============================================' -ForegroundColor Red
    Write-Host ("   {0}" -f $err.Exception.Message) -ForegroundColor Red
    if ($err.InvocationInfo) {
        Write-Host ("   Origen: {0}, linea {1}" -f `
            (Split-Path -Leaf ("$($err.InvocationInfo.ScriptName)")), $err.InvocationInfo.ScriptLineNumber) -ForegroundColor DarkGray
        Write-Host ("   Codigo: {0}" -f "$($err.InvocationInfo.Line)".Trim()) -ForegroundColor DarkGray
    }
    Write-Host ''
    Write-Host '   Stack:' -ForegroundColor DarkGray
    Write-Host ("   {0}" -f $err.ScriptStackTrace) -ForegroundColor DarkGray
    Write-Host ''
    try { Write-ZenLog -Message ("NO CONTROLADO: {0}`n{1}" -f $err.Exception.Message, $err.ScriptStackTrace) -Level ERROR } catch { }
    Write-Host '   Copia este error para reportarlo.' -ForegroundColor Yellow
    Write-Host '   Enter para cerrar...' -NoNewline -ForegroundColor DarkGray
    $null = Read-Host
}
