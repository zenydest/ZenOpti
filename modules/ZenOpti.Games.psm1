#Requires -Version 5.1
<#
    ZenOpti - Modulo Juegos
    -----------------------
    Compone MMCSS (ya implementado en ZenOpti.Network) y agrega la desactivacion
    de Game Bar / Game DVR.

    QUE NO ESTA ACA Y POR QUE:
      - Win32PrioritySeparation (0x26): cambia el quantum del planificador. La
        evidencia es contradictoria y el efecto depende del CPU y del juego.
        Sin un metodo de medicion de frame times no hay forma de justificarlo.
      - HAGS (HwSchMode): depende del driver de GPU y de la generacion de
        hardware; en varias combinaciones empeora el frame pacing.
    Ambos entran cuando el modulo de diagnostico pueda medir frame times.

    NOTA DE ENCODING: archivo en ASCII puro (ver ZenOpti.Safety.psm1).
#>

$ErrorActionPreference = 'Stop'

$script:GameConfigStore = 'HKCU:\System\GameConfigStore'
$script:GameBarPolicy   = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR'
$script:GameBarUser     = 'HKCU:\SOFTWARE\Microsoft\GameBar'

function Write-ZenGameLog {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO')
    if (Get-Command -Name 'Write-ZenLog' -ErrorAction SilentlyContinue) {
        Write-ZenLog -Message $Message -Level $Level
    } else {
        $color = @{ INFO = 'Gray'; OK = 'Green'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
        Write-Host ('[{0,-5}] {1}' -f $Level, $Message) -ForegroundColor $color
    }
}

<#
.SYNOPSIS
    Desactiva Game Bar y Game DVR (captura en segundo plano).
.DESCRIPTION
    Game DVR mantiene un buffer de grabacion constante mientras hay un juego en
    primer plano. Ese "background recording" es la parte que cuesta rendimiento:
    consume GPU para codificar y puede introducir stutter en el frame pacing.

    Claves que se tocan:
      HKCU\System\GameConfigStore\GameDVR_Enabled            = 0
      HKCU\System\GameConfigStore\GameDVR_FSEBehaviorMode    = 2  (deshabilita
        las optimizaciones de pantalla completa heredadas)
      HKLM\SOFTWARE\Policies\Microsoft\Windows\GameDVR\AllowGameDVR = 0
      HKCU\SOFTWARE\Microsoft\GameBar\ShowStartupPanel       = 0

    QUE SE PIERDE: la grabacion con Win+G, los clips automaticos y las capturas
    de pantalla por atajo. Si usas Game Bar para grabar partidas, NO apliques
    esto: es una funcion, no bloatware.

    OJO CON HKCU: se escribe en el perfil del usuario que ejecuta el script.
    Si se corre elevado desde OTRA cuenta, los cambios de HKCU van a esa otra
    cuenta y no tendran efecto en la sesion de juego.
#>
function Disable-ZenGameDVR {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)]$ChangeSet)

    Write-ZenGameLog "Desactivando Game DVR / Game Bar para el usuario '$env:USERNAME'..." -Level INFO

    Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:GameConfigStore `
        -Name 'GameDVR_Enabled' -Value 0 -Type DWord `
        -Reason 'Detiene la grabacion en segundo plano durante el juego'

    Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:GameConfigStore `
        -Name 'GameDVR_FSEBehaviorMode' -Value 2 -Type DWord `
        -Reason 'Deshabilita las optimizaciones de pantalla completa heredadas'

    Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:GameBarPolicy `
        -Name 'AllowGameDVR' -Value 0 -Type DWord `
        -Reason 'Directiva de equipo: bloquea Game DVR para todos los usuarios'

    Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:GameBarUser `
        -Name 'ShowStartupPanel' -Value 0 -Type DWord `
        -Reason 'Evita el panel de Game Bar al abrir un juego'

    Write-ZenGameLog 'Game DVR desactivado. Requiere cerrar y reabrir la sesion para tomar efecto completo.' -Level OK
    return $true
}

<#
.SYNOPSIS
    Aplica el paquete de optimizaciones orientadas a juegos.
.DESCRIPTION
    Compone MMCSS (NetworkThrottlingIndex + SystemResponsiveness, del modulo de
    red) y Game DVR. No duplica logica: reutiliza Set-ZenMultimediaThrottling.
.PARAMETER SkipMmcss
    Omite MMCSS (util si ya se aplico en la fase de red).
.EXAMPLE
    Invoke-ZenGameOptimization -WhatIf
#>
function Invoke-ZenGameOptimization {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateRange(0, 100)][int]$SystemResponsiveness = 10,
        [switch]$SkipMmcss,
        [switch]$SkipGameDVR
    )

    Write-ZenGameLog '=== ZenOpti :: Optimizacion para juegos ===' -Level INFO

    $cs = New-ZenChangeSet -Name 'Games'
    $steps = [ordered]@{}

    if (-not $SkipMmcss) {
        if (Get-Command -Name 'Set-ZenMultimediaThrottling' -ErrorAction SilentlyContinue) {
            $steps['MMCSS'] = Set-ZenMultimediaThrottling -ChangeSet $cs -SystemResponsiveness $SystemResponsiveness
        } else {
            Write-ZenGameLog 'ZenOpti.Network no esta cargado: se omite MMCSS.' -Level WARN
        }
    }

    if (-not $SkipGameDVR) {
        $steps['GameDVR'] = Disable-ZenGameDVR -ChangeSet $cs
    }

    $ledgerPath = $null
    if ($cs.Entries.Count -gt 0) { $ledgerPath = Save-ZenChangeSet -ChangeSet $cs }
    else { Write-ZenGameLog 'Todo ya estaba aplicado. Sin cambios.' -Level OK }

    [pscustomobject]@{
        Success     = $true
        Steps       = $steps
        Changes     = $cs.Entries.Count
        LedgerPath  = $ledgerPath
        NeedsReboot = ($cs.Entries.Count -gt 0)
    }
}

Export-ModuleMember -Function @(
    'Disable-ZenGameDVR'
    'Invoke-ZenGameOptimization'
)
