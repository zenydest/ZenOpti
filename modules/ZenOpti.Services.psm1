#Requires -Version 5.1
<#
    ZenOpti - Modulo 'Clean System' (Servicios)
    -------------------------------------------
    Este es el modulo con mayor potencial de dejar un equipo sin arrancar, asi
    que la seguridad es por CAPAS, no por una sola lista:

      Capa 1 - Blocklist inviolable. Ningun parametro puede saltearla.
      Capa 2 - Verificacion de dependencias en vivo: si algo que depende del
               servicio esta en la blocklist o arranca automaticamente, se
               rechaza. Cubre dependencias que la lista no anticipa.
      Capa 3 - Medicion de consumo real antes de tocar nada. Un servicio que no
               esta corriendo consume CERO ciclos: desactivarlo no da ganancia.
      Capa 4 - Modo 'Manual' por defecto en vez de 'Disabled'. Windows puede
               levantarlo si algo lo necesita de verdad.
      Capa 5 - Ledger: StartupType y Status previos, para revertir exacto.

    NOTA DE ENCODING: archivo en ASCII puro (ver ZenOpti.Safety.psm1).
#>

$ErrorActionPreference = 'Stop'

$script:ServicesRoot = 'HKLM:\SYSTEM\CurrentControlSet\Services'

function Write-ZenSvcLog {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO')
    if (Get-Command -Name 'Write-ZenLog' -ErrorAction SilentlyContinue) {
        Write-ZenLog -Message $Message -Level $Level
    } else {
        $color = @{ INFO = 'Gray'; OK = 'Green'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
        Write-Host ('[{0,-5}] {1}' -f $Level, $Message) -ForegroundColor $color
    }
}

#region --- CAPA 1: Blocklist inviolable --------------------------------------

# Servicios que JAMAS deben tocarse. Ningun switch, parametro ni lista de
# usuario puede saltear esta tabla. Agrupados por consecuencia.
$script:NeverTouch = [ordered]@{

    # --- Arranque imposible / pantalla negra ---
    'DcomLaunch'              = 'DCOM Server Process Launcher. Desactivarlo deja el equipo SIN ARRANCAR.'
    'RpcSs'                   = 'Remote Procedure Call. Base de casi todo Windows. SIN ARRANQUE.'
    'RpcEptMapper'            = 'RPC Endpoint Mapper. SIN ARRANQUE.'
    'BrokerInfrastructure'    = 'Background Tasks Infrastructure. SIN ARRANQUE.'
    'CoreMessagingRegistrar'  = 'CoreMessaging. SIN ARRANQUE.'
    'SystemEventsBroker'      = 'System Events Broker. Rompe el arranque y el shell.'
    'PlugPlay'                = 'Plug and Play. Sin deteccion de hardware.'
    'Power'                   = 'Power. Gestion de energia; fatal en portatiles.'
    'LSM'                     = 'Local Session Manager. Sin sesiones de usuario.'
    'SamSs'                   = 'Security Accounts Manager. SIN ARRANQUE.'

    # --- No se puede iniciar sesion ---
    'ProfSvc'                 = 'User Profile Service. Sin perfiles: no se puede iniciar sesion.'
    'gpsvc'                   = 'Group Policy Client. Windows lo protege; romperlo impide el login.'
    'UserManager'             = 'User Manager. Rompe el inicio de sesion y el shell.'
    'Winlogon'                = 'Winlogon. SIN INICIO DE SESION.'

    # --- Red inutilizable ---
    'Dhcp'                    = 'DHCP Client. Sin IP automatica: sin red.'
    'Dnscache'                = 'DNS Client. Sin resolucion de nombres.'
    'NlaSvc'                  = 'Network Location Awareness. Rompe el perfil de red y el firewall.'
    'nsi'                     = 'Network Store Interface. Sin red.'
    'netprofm'                = 'Network List Service. Rompe la deteccion de red.'
    'BFE'                     = 'Base Filtering Engine. Rompe firewall/IPsec y deja el equipo expuesto.'
    'mpssvc'                  = 'Windows Defender Firewall. Riesgo de seguridad directo.'

    # --- Rompe actualizaciones, drivers o el shell ---
    'CryptSvc'                = 'Cryptographic Services. Rompe Windows Update y la firma de drivers.'
    'EventLog'                = 'Windows Event Log. Muchos servicios dependen de el.'
    'Schedule'                = 'Task Scheduler. En Windows 10+ desactivarlo puede impedir el arranque.'
    'Winmgmt'                 = 'WMI. Rompe media administracion de Windows (y a ZenOpti mismo).'
    'StateRepository'         = 'State Repository. Rompe apps de la Store y el menu Inicio.'
    'TokenBroker'             = 'Web Account Manager. Rompe el inicio de sesion con cuenta Microsoft.'
    'AppXSvc'                 = 'AppX Deployment. Rompe todas las apps de la Store.'
    'ClipSVC'                 = 'Client License Service. Rompe las apps de la Store.'
    'TrustedInstaller'        = 'Windows Modules Installer. Rompe actualizaciones y reparaciones.'
    'msiserver'               = 'Windows Installer. No se puede instalar ni desinstalar nada.'
    'DeviceInstall'           = 'Device Install Service. Rompe la instalacion de hardware nuevo.'
    'ShellHWDetection'        = 'Shell Hardware Detection. Rompe autoplay y dialogos del shell.'
    'Themes'                  = 'Themes. En Windows 10/11 degrada el shell de forma visible.'

    # --- Seguridad: requieren decision explicita, no "limpieza" ---
    'WinDefend'               = 'Microsoft Defender Antivirus. Decision de seguridad, no de rendimiento.'
    'SecurityHealthService'   = 'Windows Security. Decision de seguridad.'
    'wuauserv'                = 'Windows Update. Desactivarlo deja el equipo sin parches de seguridad.'
    'BITS'                    = 'BITS. Windows Update y muchas apps dependen de el.'

    # --- Audio: no es fatal, pero rompe el objetivo del proyecto ---
    'Audiosrv'                = 'Windows Audio. Sin sonido, y MMCSS pierde sentido.'
    'AudioEndpointBuilder'    = 'Audio Endpoint Builder. Sin dispositivos de audio.'
}

<#
.SYNOPSIS
    Normaliza un StartMode de WMI al valor que acepta Set-Service.
.DESCRIPTION
    WMI (Win32_Service.StartMode) devuelve 'Auto', pero
    Set-Service -StartupType solo acepta 'Automatic'. Guardar 'Auto' crudo en el
    ledger hace que la reversion falle por validacion justo en los servicios que
    arrancan solos, que son los unicos que este modulo toca.

    Esta conversion estaba duplicada en ZenOpti.Services y ZenOpti.ChangeLedger.
    Vive aca para que exista un unico lugar correcto y para poder testearla.
.EXAMPLE
    ConvertTo-ZenStartupType -StartMode 'Auto'   # -> 'Automatic'
#>
function ConvertTo-ZenStartupType {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$StartMode)

    switch ("$StartMode".Trim()) {
        'Auto'      { return 'Automatic' }
        'Automatic' { return 'Automatic' }
        'Manual'    { return 'Manual' }
        'Disabled'  { return 'Disabled' }
        'Boot'      { return 'Boot' }
        'System'    { return 'System' }
        default     { return 'Manual' }   # fallback conservador
    }
}

<#
.SYNOPSIS
    Indica si un servicio esta en la blocklist inviolable.
#>
function Test-ZenServiceBlocked {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Name)

    # Se recorre con -eq en vez de usar .Contains() a proposito:
    # OrderedDictionary.Contains() compara claves de forma SENSIBLE a mayusculas,
    # mientras que los nombres de servicio de Windows no lo son. Con .Contains()
    # un pedido de 'rpcss' se saltearia la proteccion de 'RpcSs'.
    foreach ($k in $script:NeverTouch.Keys) {
        if ($k -eq $Name) { return $true }
    }
    return $false
}

<#
.SYNOPSIS
    Muestra la blocklist completa con el motivo de cada entrada.
#>
function Get-ZenProtectedService {
    [CmdletBinding()]
    param()
    foreach ($k in $script:NeverTouch.Keys) {
        [pscustomobject]@{ Name = $k; Reason = $script:NeverTouch[$k] }
    }
}

#endregion

#region --- CAPA 3: Medicion de consumo real ----------------------------------

<#
.SYNOPSIS
    Mide el consumo real de un servicio antes de decidir si vale la pena tocarlo.
.DESCRIPTION
    Muestrea CPU e I/O del proceso que aloja el servicio durante N segundos.

    ADVERTENCIA DE ATRIBUCION: muchos servicios comparten un mismo svchost.exe.
    Si el host aloja varios servicios, las cifras son del PROCESO COMPLETO, no
    del servicio aislado, y se marca SharedHost=$true. En ese caso los numeros
    son un techo, no el costo real del servicio.
.EXAMPLE
    Measure-ZenServiceImpact -Name SysMain -Seconds 10
#>
function Measure-ZenServiceImpact {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [ValidateRange(2, 120)][int]$Seconds = 10
    )

    $result = [pscustomobject]@{
        Name           = $Name
        Exists         = $false
        Status         = 'Unknown'
        StartType      = 'Unknown'
        ProcessId      = 0
        IsRunning      = $false
        SharedHost     = $false
        ServicesInHost = 0
        CpuPercent     = 0.0
        WorkingSetMB   = 0.0
        IoMBPerSec     = 0.0
        Note           = $null
    }

    $svc = Get-CimInstance -ClassName Win32_Service -Filter "Name='$Name'" -ErrorAction SilentlyContinue
    if (-not $svc) {
        $result.Note = 'El servicio no existe en este sistema.'
        return $result
    }

    $result.Exists    = $true
    $result.Status    = $svc.State
    $result.StartType = $svc.StartMode
    $result.ProcessId = [int]$svc.ProcessId
    $result.IsRunning = ($svc.State -eq 'Running')

    if (-not $result.IsRunning -or $result.ProcessId -eq 0) {
        $result.Note = 'No esta en ejecucion: consume CERO ciclos de CPU. Desactivarlo no da ganancia de rendimiento.'
        return $result
    }

    # Cuantos servicios comparten este proceso?
    $siblings = @(Get-CimInstance -ClassName Win32_Service -Filter "ProcessId=$($result.ProcessId)" -ErrorAction SilentlyContinue)
    $result.ServicesInHost = $siblings.Count
    $result.SharedHost     = ($siblings.Count -gt 1)

    try {
        $p1 = Get-Process -Id $result.ProcessId -ErrorAction Stop
        $cpu1 = $p1.TotalProcessorTime
        $io1  = Get-CimInstance -ClassName Win32_PerfRawData_PerfProc_Process `
                    -Filter "IDProcess=$($result.ProcessId)" -ErrorAction SilentlyContinue

        $t0 = Get-Date
        Start-Sleep -Seconds $Seconds
        $elapsed = ((Get-Date) - $t0).TotalSeconds

        $p2 = Get-Process -Id $result.ProcessId -ErrorAction Stop
        $cpu2 = $p2.TotalProcessorTime
        $io2  = Get-CimInstance -ClassName Win32_PerfRawData_PerfProc_Process `
                    -Filter "IDProcess=$($result.ProcessId)" -ErrorAction SilentlyContinue

        $cores = [int]$env:NUMBER_OF_PROCESSORS
        if ($cores -lt 1) { $cores = 1 }
        $cpuDelta = ($cpu2 - $cpu1).TotalSeconds
        $result.CpuPercent   = [Math]::Round((($cpuDelta / ($elapsed * $cores)) * 100), 2)
        $result.WorkingSetMB = [Math]::Round(($p2.WorkingSet64 / 1MB), 1)

        if ($io1 -and $io2) {
            $bytes = ([int64]$io2.IOReadBytesPersec - [int64]$io1.IOReadBytesPersec) +
                     ([int64]$io2.IOWriteBytesPersec - [int64]$io1.IOWriteBytesPersec)
            if ($bytes -gt 0) {
                $result.IoMBPerSec = [Math]::Round((($bytes / $elapsed) / 1MB), 2)
            }
        }

        if ($result.SharedHost) {
            $result.Note = "Proceso compartido por $($siblings.Count) servicios: las cifras son del host completo, no solo de '$Name'."
        }
    } catch {
        $result.Note = "No se pudo medir: $($_.Exception.Message)"
    }

    return $result
}

#endregion

#region --- CAPA 2 + 5: Cambio seguro de servicio -----------------------------

<#
.SYNOPSIS
    Cambia el tipo de arranque de un servicio con todas las capas de seguridad.
.DESCRIPTION
    Rechaza si: esta en la blocklist, no existe, o algo que depende de el
    arranca automaticamente o esta protegido.

    Si Set-Service falla por ACL (Windows protege algunos servicios, DiagTrack
    entre ellos en ciertas compilaciones), cae a escribir el valor 'Start' en
    el registro, que es el mecanismo subyacente:
      0=Boot  1=System  2=Automatic  3=Manual  4=Disabled
.PARAMETER Mode
    Manual o Disabled.
#>
function Set-ZenServiceStartup {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Manual', 'Disabled')][string]$Mode,
        [string]$Reason,
        [switch]$StopNow
    )

    # --- CAPA 1 -------------------------------------------------------------
    if (Test-ZenServiceBlocked -Name $Name) {
        Write-ZenSvcLog "RECHAZADO: '$Name' esta en la blocklist. $($script:NeverTouch[$Name])" -Level ERROR
        return $false
    }

    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-ZenSvcLog "'$Name' no existe en este sistema. Omitido." -Level WARN
        return $false
    }

    $wmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='$Name'" -ErrorAction SilentlyContinue
    $rawStart = 'Unknown'
    if ($wmi) { $rawStart = [string]$wmi.StartMode }   # Auto|Manual|Disabled|Boot|System

    # Se normaliza ANTES de registrar en el ledger. Ver ConvertTo-ZenStartupType.
    $previousStart  = ConvertTo-ZenStartupType -StartMode $rawStart
    $previousStatus = [string]$svc.Status

    if ($previousStart -in @('Boot', 'System')) {
        Write-ZenSvcLog "RECHAZADO: '$Name' arranca en fase Boot/System (driver critico)." -Level ERROR
        return $false
    }

    # --- CAPA 2: dependencias en vivo ---------------------------------------
    $dependents = @($svc.DependentServices)
    foreach ($d in $dependents) {
        if (Test-ZenServiceBlocked -Name $d.Name) {
            Write-ZenSvcLog "RECHAZADO: '$($d.Name)' (protegido) depende de '$Name'." -Level ERROR
            return $false
        }
        $dw = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($d.Name)'" -ErrorAction SilentlyContinue
        if ($dw -and $dw.StartMode -eq 'Auto') {
            Write-ZenSvcLog "RECHAZADO: '$($d.Name)' arranca automaticamente y depende de '$Name'." -Level ERROR
            return $false
        }
    }
    if ($dependents.Count) {
        Write-ZenSvcLog ("'{0}': {1} dependiente(s) verificado(s), ninguno critico." -f $Name, $dependents.Count) -Level INFO
    }

    if ("$previousStart" -eq "$Mode") {
        Write-ZenSvcLog "'$Name' ya esta en $Mode. Sin cambios." -Level INFO
        return $true
    }

    if (-not $PSCmdlet.ShouldProcess($Name, "Cambiar arranque de $previousStart a $Mode")) { return $false }

    # --- Aplicar ------------------------------------------------------------
    $applied = $false
    try {
        Set-Service -Name $Name -StartupType $Mode -ErrorAction Stop
        Register-ZenChange -ChangeSet $ChangeSet -Kind 'Service' -Target $Name `
            -Name 'StartupType' -PreviousValue $previousStart -NewValue $Mode `
            -Extra @{ PreviousStatus = $previousStatus } -Reason $Reason
        $applied = $true
    } catch {
        Write-ZenSvcLog "Set-Service fallo en '$Name' ($($_.Exception.Message)). Probando via registro..." -Level WARN
        $startValue = if ($Mode -eq 'Disabled') { 4 } else { 3 }
        $keyPath = Join-Path $script:ServicesRoot $Name
        if (Test-Path -LiteralPath $keyPath) {
            try {
                Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $keyPath -Name 'Start' `
                    -Value $startValue -Type DWord -Reason $Reason
                $applied = $true
                Write-ZenSvcLog "'$Name' ajustado via registro (Start=$startValue). Requiere reinicio." -Level OK
            } catch {
                Write-ZenSvcLog "Tampoco se pudo por registro: $($_.Exception.Message)" -Level ERROR
            }
        }
    }

    if (-not $applied) { return $false }

    if ($StopNow -and $previousStatus -eq 'Running') {
        try {
            Stop-Service -Name $Name -Force -ErrorAction Stop
            Write-ZenSvcLog "'$Name' detenido." -Level OK
        } catch {
            Write-ZenSvcLog "'$Name' quedo en $Mode pero no se pudo detener ahora: $($_.Exception.Message)" -Level WARN
        }
    }

    Write-ZenSvcLog "'$Name': $previousStart -> $Mode" -Level OK
    return $true
}

#endregion

#region --- Candidatos --------------------------------------------------------

# Cada candidato declara su modo, su motivo y QUE SE PIERDE al aplicarlo.
$script:ServiceCandidates = @(
    [pscustomobject]@{
        Name    = 'DiagTrack'
        Display = 'Connected User Experiences and Telemetry'
        Mode    = 'Disabled'
        Reason  = 'Telemetria: sube datos de uso a Microsoft de forma continua'
        Impact  = 'Se pierde Desktop Analytics y los informes de Windows Update for Business (irrelevante fuera de un dominio corporativo).'
        Default = $true
    }
    [pscustomobject]@{
        Name    = 'MapsBroker'
        Display = 'Downloaded Maps Manager'
        Mode    = 'Manual'
        Reason  = 'Solo sirve para mapas sin conexion de la app Mapas'
        Impact  = 'Los mapas offline dejan de descargarse. La app Mapas ya no viene en las compilaciones recientes de Windows 11.'
        Default = $true
    }
    [pscustomobject]@{
        Name    = 'RetailDemo'
        Display = 'Retail Demo Service'
        Mode    = 'Disabled'
        Reason  = 'Modo demo de equipos en exhibicion; nunca se usa en un equipo personal'
        Impact  = 'Ninguno fuera de un local de venta.'
        Default = $true
    }
    # --- Requiere decision por medicion ---
    [pscustomobject]@{
        Name    = 'SysMain'
        Display = 'SysMain (ex Superfetch)'
        Mode    = 'Manual'
        Reason  = 'Precarga apps en RAM; puede generar I/O y CPU de fondo'
        Impact  = 'Los tiempos de apertura de apps frecuentes pueden empeorar. La guia habitual es desactivarlo SOLO si esta causando uso alto de disco o CPU.'
        Default = $false   # se decide midiendo, no por defecto
    }
    # --- Deliberadamente NO incluido por defecto ---
    [pscustomobject]@{
        Name    = 'WerSvc'
        Display = 'Windows Error Reporting'
        Mode    = 'Manual'
        Reason  = 'Solo arranca cuando algo falla: en reposo consume CERO CPU'
        Impact  = 'Se pierden los volcados de fallo. En un proyecto que modifica el kernel, es justo lo que sirve para diagnosticar un BSOD.'
        Default = $false
    }
)

<#
.SYNOPSIS
    Lista los candidatos con su estado actual en este equipo.
#>
function Get-ZenServiceCandidate {
    [CmdletBinding()]
    param()
    foreach ($c in $script:ServiceCandidates) {
        $wmi = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($c.Name)'" -ErrorAction SilentlyContinue

        $curStart = 'N/D'
        $curState = 'N/D'
        if ($wmi) {
            $curStart = [string]$wmi.StartMode
            $curState = [string]$wmi.State
        }

        [pscustomobject]@{
            Name         = $c.Name
            Display      = $c.Display
            Exists       = [bool]$wmi
            CurrentStart = $curStart
            CurrentState = $curState
            TargetMode   = $c.Mode
            InDefaultSet = $c.Default
            Reason       = $c.Reason
            Impact       = $c.Impact
        }
    }
}

#endregion

#region --- Orquestador --------------------------------------------------------

<#
.SYNOPSIS
    Aplica el paquete 'Clean System' de servicios.
.DESCRIPTION
    Por defecto toca solo DiagTrack, MapsBroker y RetailDemo.

    SysMain se decide MIDIENDO, no por presencia de SSD. La creencia comun es
    "si hay SSD, desactivalo", pero el problema documentado de SysMain es en
    HDD con poca RAM; en SSD con RAM suficiente suele aportar. Se mide su
    consumo real y solo se toca si supera los umbrales.

    WerSvc queda fuera a proposito: no corre en segundo plano, asi que
    desactivarlo no ahorra ciclos, y sin el se pierden los volcados de fallo.
    Se puede incluir explicitamente con -IncludeWerSvc.
.PARAMETER IncludeSysMain
    Evalua SysMain por medicion.
.PARAMETER SysMainCpuThreshold
    % de CPU sostenido a partir del cual se considera problematico. Default 1.0.
.PARAMETER SysMainIoThreshold
    MB/s de I/O sostenido a partir del cual se considera problematico. Default 5.
.EXAMPLE
    Invoke-ZenServiceCleanup -IncludeSysMain -WhatIf
#>
function Invoke-ZenServiceCleanup {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$IncludeSysMain,
        [switch]$IncludeWerSvc,
        [string[]]$AlsoDisable,
        [double]$SysMainCpuThreshold = 1.0,
        [double]$SysMainIoThreshold  = 5.0,
        [ValidateRange(2, 120)][int]$MeasureSeconds = 10,
        [switch]$ReportOnly
    )

    Write-ZenSvcLog '=== ZenOpti :: Clean System (servicios) ===' -Level INFO
    Write-ZenSvcLog ("Blocklist activa: {0} servicios protegidos." -f $script:NeverTouch.Count) -Level INFO

    $planned = @($script:ServiceCandidates | Where-Object { $_.Default })

    if ($IncludeWerSvc) {
        $planned += @($script:ServiceCandidates | Where-Object { $_.Name -eq 'WerSvc' })
    }

    # --- Lista extra del usuario: pasa por la blocklist igual ---------------
    foreach ($extra in @($AlsoDisable)) {
        if (-not $extra) { continue }
        if (Test-ZenServiceBlocked -Name $extra) {
            Write-ZenSvcLog "RECHAZADO '$extra': esta en la blocklist. $($script:NeverTouch[$extra])" -Level ERROR
            continue
        }
        $planned += [pscustomobject]@{
            Name = $extra; Display = $extra; Mode = 'Manual'
            Reason = 'Solicitado explicitamente por el usuario'
            Impact = 'Sin evaluar por ZenOpti.'; Default = $false
        }
    }

    # --- SysMain: decision por medicion -------------------------------------
    $sysMainMeasure = $null
    if ($IncludeSysMain) {
        Write-ZenSvcLog "Midiendo SysMain durante $MeasureSeconds s..." -Level INFO
        $sysMainMeasure = Measure-ZenServiceImpact -Name 'SysMain' -Seconds $MeasureSeconds

        if (-not $sysMainMeasure.Exists) {
            Write-ZenSvcLog 'SysMain no existe en este sistema.' -Level WARN
        }
        elseif (-not $sysMainMeasure.IsRunning) {
            Write-ZenSvcLog 'SysMain no esta corriendo: consume 0 CPU. No se toca.' -Level OK
        }
        elseif ($sysMainMeasure.CpuPercent -ge $SysMainCpuThreshold -or
                $sysMainMeasure.IoMBPerSec -ge $SysMainIoThreshold) {
            Write-ZenSvcLog ("SysMain SUPERA los umbrales (CPU {0}% / IO {1} MB/s). Se marca para desactivar." -f `
                $sysMainMeasure.CpuPercent, $sysMainMeasure.IoMBPerSec) -Level WARN
            $planned += @($script:ServiceCandidates | Where-Object { $_.Name -eq 'SysMain' })
        }
        else {
            Write-ZenSvcLog ("SysMain dentro de lo normal (CPU {0}% / IO {1} MB/s). Se DEJA activo." -f `
                $sysMainMeasure.CpuPercent, $sysMainMeasure.IoMBPerSec) -Level OK
        }
        if ($sysMainMeasure.Note) { Write-ZenSvcLog $sysMainMeasure.Note -Level INFO }
    }

    # --- Reporte previo ------------------------------------------------------
    Write-Host ''
    Write-Host '  Servicios a modificar:' -ForegroundColor Cyan
    foreach ($p in $planned) {
        $m = Measure-ZenServiceImpact -Name $p.Name -Seconds 2
        $estado = if (-not $m.Exists) { 'no existe' }
                  elseif (-not $m.IsRunning) { 'detenido (0 CPU)' }
                  else { "corriendo, CPU $($m.CpuPercent)%, $($m.WorkingSetMB) MB" }
        Write-Host ("   - {0,-22} {1,-9} [{2}]" -f $p.Name, $p.Mode, $estado) -ForegroundColor Gray
        Write-Host ("     {0}" -f $p.Impact) -ForegroundColor DarkGray
    }
    Write-Host ''

    if ($ReportOnly) {
        return [pscustomobject]@{
            Success = $true; ReportOnly = $true
            Planned = $planned; SysMain = $sysMainMeasure
            Changes = 0; LedgerPath = $null
        }
    }

    # --- Aplicar -------------------------------------------------------------
    $cs = New-ZenChangeSet -Name 'Services'
    $applied = 0
    foreach ($p in $planned) {
        $ok = Set-ZenServiceStartup -ChangeSet $cs -Name $p.Name -Mode $p.Mode -Reason $p.Reason -StopNow
        if ($ok) { $applied++ }
    }

    $ledgerPath = $null
    if ($cs.Entries.Count -gt 0) { $ledgerPath = Save-ZenChangeSet -ChangeSet $cs }
    else { Write-ZenSvcLog 'No se modifico ningun servicio.' -Level OK }

    [pscustomobject]@{
        Success     = $true
        ReportOnly  = $false
        Planned     = $planned
        Applied     = $applied
        SysMain     = $sysMainMeasure
        Changes     = $cs.Entries.Count
        LedgerPath  = $ledgerPath
        NeedsReboot = ($applied -gt 0)
    }
}

<#
.SYNOPSIS
    Auto-test: verifica que ningun candidato colisione con la blocklist.
.DESCRIPTION
    Debe ejecutarse tras cualquier edicion de las listas. Si falla, hay un bug
    de configuracion, no un problema del equipo.
#>
function Test-ZenServiceModule {
    [CmdletBinding()]
    param()

    $problems = New-Object System.Collections.Generic.List[string]

    foreach ($c in $script:ServiceCandidates) {
        if (Test-ZenServiceBlocked -Name $c.Name) {
            $problems.Add("El candidato '$($c.Name)' tambien esta en la blocklist. Contradiccion.")
        }
    }

    $seen = @{}
    foreach ($c in $script:ServiceCandidates) {
        if ($seen.ContainsKey($c.Name)) { $problems.Add("Candidato duplicado: $($c.Name)") }
        $seen[$c.Name] = $true
    }

    if ($problems.Count) {
        foreach ($p in $problems) { Write-ZenSvcLog $p -Level ERROR }
        return $false
    }

    Write-ZenSvcLog ("Auto-test OK: {0} candidatos, {1} protegidos, sin colisiones." -f `
        $script:ServiceCandidates.Count, $script:NeverTouch.Count) -Level OK
    return $true
}

#endregion

Export-ModuleMember -Function @(
    'ConvertTo-ZenStartupType'
    'Test-ZenServiceBlocked'
    'Get-ZenProtectedService'
    'Get-ZenServiceCandidate'
    'Measure-ZenServiceImpact'
    'Set-ZenServiceStartup'
    'Invoke-ZenServiceCleanup'
    'Test-ZenServiceModule'
)
