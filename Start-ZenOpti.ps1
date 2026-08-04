#Requires -Version 5.1
<#
.SYNOPSIS
    ZenOpti - punto de entrada. Fase 1: Seguridad. Fase 2: Red / Low Ping.
.DESCRIPTION
    Regla innegociable: si el checkpoint de seguridad no confirma respaldo,
    no se aplica ningun cambio.

    Cada ejecucion produce un "ledger" JSON con el valor previo exacto de cada
    cambio, para poder revertir con -Undo sin depender del punto de restauracion.
.PARAMETER Scope
    Ambitos de registro a respaldar antes de tocar nada.
.PARAMETER SafetyOnly
    Solo respalda; no aplica optimizaciones.
.PARAMETER SkipAdapterTweaks
    Omite EEE / interrupt moderation (los unicos tweaks que cortan la red).
.PARAMETER Undo
    Revierte el ultimo conjunto de cambios y termina.
.PARAMETER UndoPath
    Revierte un ledger especifico en vez del ultimo.
.PARAMETER Force
    No pide confirmacion antes de reiniciar el adaptador de red.
.EXAMPLE
    # Ensayo en seco: no toca nada.
    .\Start-ZenOpti.ps1 -WhatIf
.EXAMPLE
    # Respaldo completo + optimizaciones de red.
    .\Start-ZenOpti.ps1 -Scope All
.EXAMPLE
    # Revertir todo lo aplicado en la ultima corrida.
    .\Start-ZenOpti.ps1 -Undo
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Multimedia', 'Network', 'Graphics', 'Storage', 'Telemetry', 'All')]
    [string[]]$Scope = @('Multimedia', 'Network', 'Storage'),

    [ValidateRange(0, 100)]
    [int]$SystemResponsiveness = 10,

    [switch]$SafetyOnly,
    [switch]$SkipNetwork,
    [switch]$SkipStorage,
    [switch]$SkipServices,
    [switch]$SkipAdapterTweaks,
    [switch]$SkipIPv6Dns,
    [switch]$SkipPagefile,
    [switch]$SkipTrim,
    [switch]$AllowNoRestorePoint,
    [switch]$Force,

    # Evalua SysMain midiendo su consumo real (no por presencia de SSD).
    [switch]$IncludeSysMain,
    # WerSvc queda fuera por defecto: no corre en segundo plano.
    [switch]$IncludeWerSvc,

    # Muestrea el commit charge N minutos antes de dimensionar el pagefile.
    [ValidateRange(0, 120)]
    [int]$SampleMinutes = 0,

    [switch]$Undo,
    [string]$UndoPath,
    # Con -Undo: revierte TODOS los ledgers, del mas nuevo al mas viejo.
    [switch]$All,

    # Corre el auto-test y termina. No toca la configuracion del sistema.
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

# --- Carga de modulos -------------------------------------------------------
$moduleDir = Join-Path $PSScriptRoot 'modules'
foreach ($m in 'ZenOpti.Safety', 'ZenOpti.ChangeLedger', 'ZenOpti.Network', 'ZenOpti.Storage',
               'ZenOpti.Services', 'ZenOpti.Games', 'ZenOpti.Diagnostics', 'ZenOpti.SelfTest') {
    $p = Join-Path $moduleDir "$m.psm1"
    if (-not (Test-Path -LiteralPath $p)) { throw "No se encontro el modulo: $p" }
    Import-Module $p -Force -DisableNameChecking
}

# --- Auto-elevacion ---------------------------------------------------------
if (-not (Test-ZenAdministrator)) {
    Test-ZenAdministrator -Relaunch -ScriptPath $PSCommandPath | Out-Null
    return
}

Initialize-ZenLog | Out-Null

# --- Modo auto-test ---------------------------------------------------------
# Va antes que todo lo demas: si la reversion no funciona, no tiene sentido
# ofrecer aplicar nada.
if ($SelfTest) {
    $st = Invoke-ZenSelfTest
    exit $(if ($st.Failed -gt 0) { 1 } else { 0 })
}

# --- Modo reversion ---------------------------------------------------------
if ($Undo -or $UndoPath) {
    $targets = @()

    if ($UndoPath) {
        $targets = @($UndoPath)
    } else {
        $sets = @(Get-ZenChangeSet)
        if (-not $sets.Count) {
            Write-Host 'No hay ningun ledger de cambios para revertir.' -ForegroundColor Yellow
            exit 0
        }
        # Get-ZenChangeSet ya viene ordenado del mas nuevo al mas viejo, que es
        # el orden correcto para deshacer cambios encadenados.
        $targets = if ($All) { @($sets.Path) } else { @($sets[0].Path) }
        foreach ($s in $(if ($All) { $sets } else { @($sets[0]) })) {
            Write-Host ("  A revertir: {0} ({1} cambios) - {2}" -f $s.Name, $s.Changes, $s.CreatedUtc) -ForegroundColor Cyan
        }
    }

    $totalUndone = 0; $totalFailed = 0; $totalAll = 0
    foreach ($t in $targets) {
        $r = Undo-ZenChangeSet -Path $t
        $totalUndone += $r.Undone; $totalFailed += $r.Failed; $totalAll += $r.Total
    }

    Write-Host ''
    Write-Host ("Revertidos: {0} / {1}   Fallos: {2}" -f $totalUndone, $totalAll, $totalFailed) -ForegroundColor Cyan
    Write-Host 'Reinicie el equipo para que los cambios de MMCSS, TCP y pagefile tomen efecto.' -ForegroundColor Yellow
    exit $(if ($totalFailed) { 1 } else { 0 })
}

# ===========================================================================
# FASE 1 - Seguridad y respaldo
# ===========================================================================
$guard = Invoke-ZenSafetyCheckpoint -Scope $Scope -AllowNoRestorePoint:$AllowNoRestorePoint

Write-Host ''
Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
Write-Host ' FASE 1 - SEGURIDAD' -ForegroundColor Cyan
Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
Write-Host (' Administrador     : {0}' -f $guard.IsAdmin)
Write-Host (' Punto restauracion: {0}' -f $(if ($guard.RestorePoint.Success) { "#$($guard.RestorePoint.SequenceNumber) - $($guard.RestorePoint.CreationTime)" } else { "FALLO - $($guard.RestorePoint.Message)" }))
if ($guard.RegistryBackup) {
    Write-Host (' Claves exportadas : {0} (omitidas: {1}, fallos: {2})' -f $guard.RegistryBackup.Exported, $guard.RegistryBackup.Skipped, $guard.RegistryBackup.Failed)
    Write-Host (' Respaldo en       : {0}' -f $guard.RegistryBackup.BackupPath)
}
Write-Host (' Log               : {0}' -f $guard.LogPath)
Write-Host ''

if (-not $guard.SafeToProceed) {
    Write-Host 'ABORTADO: el sistema no quedo respaldado. No se aplico ningun cambio.' -ForegroundColor Red
    exit 1
}

if ($SafetyOnly) {
    Write-Host 'Modo -SafetyOnly: respaldo completo, sin optimizaciones.' -ForegroundColor Green
    exit 0
}

# ===========================================================================
# FASE 2 - Red y latencia (Low Ping)
# ===========================================================================
# El ledger va SIEMPRE a %ProgramData%\ZenOpti\ChangeSets (ubicacion canonica)
# para que -Undo lo encuentre sin importar donde quedo el respaldo del registro.
$ledgers     = New-Object System.Collections.Generic.List[string]
$needsReboot = $false
$net         = $null
$sto         = $null

if (-not $SkipNetwork) {
    $net = Invoke-ZenNetworkOptimization -SystemResponsiveness $SystemResponsiveness `
        -SkipAdapterTweaks:$SkipAdapterTweaks -SkipIPv6Dns:$SkipIPv6Dns -Force:$Force

    Write-Host ''
    Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
    Write-Host ' FASE 2 - RED Y LATENCIA' -ForegroundColor Cyan
    Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
    if ($net.Adapter) {
        Write-Host (' Adaptador         : {0} ({1})' -f $net.Adapter.Name, $net.Adapter.LinkSpeed)
        Write-Host (' Gateway           : {0}' -f $net.Adapter.IPv4Gateway)
    }
    Write-Host (' Cambios aplicados : {0}' -f $net.Changes)
    if ($net.LedgerPath) { $ledgers.Add($net.LedgerPath) }
    if ($net.NeedsReboot) { $needsReboot = $true }
}

# ===========================================================================
# FASE 3 - Memoria virtual y almacenamiento
# ===========================================================================
if (-not $SkipStorage) {
    $sto = Invoke-ZenStorageOptimization -SkipPagefile:$SkipPagefile -SkipTrim:$SkipTrim `
        -SampleMinutes $SampleMinutes

    Write-Host ''
    Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
    Write-Host ' FASE 3 - MEMORIA VIRTUAL Y ALMACENAMIENTO' -ForegroundColor Cyan
    Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
    Write-Host (' Pagefile          : {0}{1}' -f $sto.Recommendation.RecommendedText, $(if ($sto.PagefileSet) { ' (aplicado, fijo)' } else { ' (no aplicado)' }))
    foreach ($t in $sto.TrimResults) {
        Write-Host ('  TRIM {0}: {1} en {2} s  [{3}]' -f $t.DriveLetter, $(if ($t.Success) { 'OK' } else { 'FALLO' }), $t.Seconds, $t.Model)
    }
    Write-Host (' Cambios aplicados : {0}' -f $sto.Changes)
    if ($sto.LedgerPath) { $ledgers.Add($sto.LedgerPath) }
    if ($sto.NeedsReboot) { $needsReboot = $true }
}

# ===========================================================================
# FASE 4 - Servicios (Clean System)
# ===========================================================================
if (-not $SkipServices) {
    # Auto-test de las listas antes de tocar un solo servicio. Si candidatos y
    # blocklist se contradicen, es un bug de configuracion: se aborta la fase.
    if (-not (Test-ZenServiceModule)) {
        Write-Host 'ABORTADA la fase de servicios: las listas internas son inconsistentes.' -ForegroundColor Red
    } else {
        $svc = Invoke-ZenServiceCleanup -IncludeSysMain:$IncludeSysMain -IncludeWerSvc:$IncludeWerSvc

        Write-Host ''
        Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
        Write-Host ' FASE 4 - SERVICIOS' -ForegroundColor Cyan
        Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
        Write-Host (' Servicios modificados : {0}' -f $svc.Applied)
        if ($svc.SysMain -and $svc.SysMain.Exists) {
            Write-Host (' SysMain               : CPU {0}% / IO {1} MB/s -> {2}' -f `
                $svc.SysMain.CpuPercent, $svc.SysMain.IoMBPerSec, $svc.SysMain.StartType)
        }
        if ($svc.LedgerPath) { $ledgers.Add($svc.LedgerPath) }
        if ($svc.NeedsReboot) { $needsReboot = $true }
    }
}

# --- Cierre -----------------------------------------------------------------
# Copia de cortesia junto al respaldo, para que respaldo y ledgers viajen juntos.
if ($guard.RegistryBackup) {
    foreach ($l in $ledgers) {
        try { Copy-Item -LiteralPath $l -Destination $guard.RegistryBackup.BackupPath -Force } catch { }
    }
}

Write-Host ''
Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
foreach ($l in $ledgers) { Write-Host (' Ledger: {0}' -f $l) -ForegroundColor DarkGray }
if ($ledgers.Count) {
    Write-Host ''
    Write-Host ' Para revertir TODO (se revierten todos los ledgers):' -ForegroundColor Yellow
    Write-Host '   .\Start-ZenOpti.ps1 -Undo -All' -ForegroundColor Yellow
    Write-Host ' Para revertir solo el ultimo:' -ForegroundColor Yellow
    Write-Host '   .\Start-ZenOpti.ps1 -Undo' -ForegroundColor Yellow
}
Write-Host '--------------------------------------------------' -ForegroundColor DarkGray
Write-Host ''

if ($needsReboot) {
    Write-Host 'REINICIE el equipo: MMCSS, stack TCP y pagefile requieren reinicio.' -ForegroundColor Yellow
}

exit 0
