#Requires -Version 5.1
<#
    ZenOpti - Auditoria del sistema y plan de energia
    -------------------------------------------------
    Detecta ajustes que otras herramientas o guias de foro dejaron aplicados y
    que se apartan del default documentado de Windows.

    REGLA DE ESTE MODULO: no dicta veredictos. Cada hallazgo dice cual es el
    valor por defecto documentado, cual esta puesto ahora, y cual es la
    contrapartida. La decision es del usuario.

    Eso es deliberado: acusar de "placebo" a otros con una lista armada de oido
    seria el mismo error. Si una entrada no se puede sostener con documentacion,
    no entra.

    NOTA DE ENCODING: archivo en ASCII puro (ver ZenOpti.Safety.psm1).
#>

$ErrorActionPreference = 'Stop'

$script:MemMgmt   = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
$script:PrefetchP = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters'
$script:MMProfile = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
$script:FileSys   = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'
$script:DefPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender'
$script:DefRtPol  = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender\Real-Time Protection'
$script:DefFeat   = 'HKLM:\SOFTWARE\Microsoft\Windows Defender\Features'

# GUID del plan Ultimate Performance. Es fijo en todas las instalaciones.
$script:UltimateGuid = 'e9a42b02-d5df-448d-aa00-03f14749eb61'

function Write-ZenAuditLog {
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
    Ejecuta un comando nativo sin que su stderr se convierta en excepcion.
.DESCRIPTION
    Con $ErrorActionPreference='Stop', PowerShell 5.1 transforma el stderr de un
    ejecutable redirigido con 2>&1 en un error TERMINANTE (RemoteException),
    aunque el programa haya terminado bien. Herramientas como powercfg, bcdedit
    y dism escriben avisos por stderr de forma rutinaria.

    Este helper baja la preferencia solo alrededor de la llamada y devuelve
    salida y codigo de salida para decidir con datos, no con excepciones.
#>
function Invoke-ZenNative {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @()
    )

    $prev = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $salida = (& $FilePath @Arguments 2>&1 | Out-String)
        $codigo = $LASTEXITCODE
        return [pscustomobject]@{ Output = $salida; ExitCode = $codigo; Success = ($codigo -eq 0) }
    }
    catch {
        return [pscustomobject]@{ Output = $_.Exception.Message; ExitCode = -1; Success = $false }
    }
    finally {
        $ErrorActionPreference = $prev
    }
}

function New-ZenFinding {
    param(
        [string]$Id, [string]$Titulo,
        [ValidateSet('Alta', 'Media', 'Info')][string]$Severidad,
        [string]$Actual, [string]$PorDefecto, [string]$Detalle,
        [bool]$Fixable = $false, [string]$Fuente
    )
    [pscustomobject]@{
        Id = $Id; Titulo = $Titulo; Severidad = $Severidad
        Actual = $Actual; PorDefecto = $PorDefecto
        Detalle = $Detalle; Fixable = $Fixable; Fuente = $Fuente
    }
}

#region --- Lectores auxiliares -----------------------------------------------

function Get-ZenBcdValue {
    <#
    .SYNOPSIS
        Lee un valor del BCD de la entrada actual. Devuelve $null si no esta.
    .DESCRIPTION
        Se parsea la salida de bcdedit porque no hay API. La CLAVE (primera
        columna) no esta localizada, aunque el resto de la salida si lo este.
    #>
    param([Parameter(Mandatory)][string]$Name)

    try {
        $r = Invoke-ZenNative -FilePath (Join-Path $env:SystemRoot 'System32\bcdedit.exe') -Arguments @('/enum', '{current}')
        $out = $r.Output
        foreach ($linea in ($out -split "`r?`n")) {
            if ($linea -match "^\s*$([regex]::Escape($Name))\s+(.+?)\s*$") {
                return $Matches[1].Trim()
            }
        }
    } catch { }
    return $null
}

function Get-ZenRegValue {
    param([string]$Path, [string]$Name)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return (Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction SilentlyContinue).$Name
}

function Get-ZenRegInt {
    <#
    .SYNOPSIS
        Lee un valor de registro como numero, sin lanzar nunca.
    .DESCRIPTION
        NO se usa [int] directo a proposito. Get-ItemProperty devuelve un DWORD
        de 0xFFFFFFFF como 4294967295 (sin signo), y '[int]4294967295' lanza por
        desbordamiento. Justamente NetworkThrottlingIndex queda en ese valor
        cuando esta BIEN configurado, asi que el cast ingenuo rompia la
        auditoria en los equipos ya optimizados.

        Se parsea sobre Int64 y se devuelve $null si el valor no es numerico
        (algunos drivers devuelven cadenas como 'Unknown').
    #>
    param([string]$Path, [string]$Name)

    $v = Get-ZenRegValue -Path $Path -Name $Name
    if ($null -eq $v) { return $null }

    $out = 0L
    if ([int64]::TryParse("$v", [ref]$out)) { return $out }
    return $null
}

function Get-ZenActivePowerScheme {
    <#
    .SYNOPSIS
        Devuelve el GUID y el nombre del plan de energia activo.
    .DESCRIPTION
        Se extrae el GUID por regex: la DESCRIPCION que imprime powercfg esta
        localizada, pero el GUID no.
    #>
    try {
        $r = Invoke-ZenNative -FilePath (Join-Path $env:SystemRoot 'System32\powercfg.exe') -Arguments @('/getactivescheme')
        $out = $r.Output
        if ($out -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
            $guid = $Matches[1]
            $nombre = $guid
            if ($out -match '\(([^)]+)\)') { $nombre = $Matches[1] }
            return [pscustomobject]@{ Guid = $guid; Nombre = $nombre }
        }
    } catch { }
    return $null
}

function Test-ZenSystemDriveIsSsd {
    if (-not (Get-Command -Name 'Get-ZenStorageVolume' -ErrorAction SilentlyContinue)) { return $null }
    $letra = $env:SystemDrive.TrimEnd(':')
    $v = @(Get-ZenStorageVolume) | Where-Object { $_.DriveLetter -eq $letra } | Select-Object -First 1
    if (-not $v) { return $null }
    return [bool]$v.IsSSD
}

#endregion

#region --- Auditoria ---------------------------------------------------------

<#
.SYNOPSIS
    Detecta ajustes que se apartan del default documentado de Windows.
.DESCRIPTION
    Solo LEE. No modifica nada. Use Repair-ZenAuditFinding para corregir.
.EXAMPLE
    Get-ZenAuditReport | Format-Table Id, Severidad, Titulo
#>
function Get-ZenAuditReport {
    [CmdletBinding()]
    param()

    $f = New-Object System.Collections.Generic.List[object]

    # --- Reloj de plataforma forzado ------------------------------------
    # Windows elige TSC por si solo en hardware moderno y NO usa HPET salvo
    # que se lo fuercen. Forzarlo es una anulacion, no una optimizacion.
    foreach ($clave in @('useplatformclock', 'useplatformtick', 'disabledynamictick')) {
        $v = Get-ZenBcdValue -Name $clave
        if ($v -and $v -match '^(Yes|Si|Sí|true|1)$') {
            $f.Add((New-ZenFinding -Id "BCD_$clave" -Titulo "BCD: $clave forzado" -Severidad 'Media' `
                -Actual $v -PorDefecto '(sin definir)' -Fixable $true `
                -Detalle 'Windows selecciona la fuente de reloj automaticamente y usa TSC en hardware moderno. Forzar el reloj de plataforma la anula, y leer HPET suele ser mas lento que leer TSC. Si lo pusiste a proposito y mediste una mejora, dejalo.' `
                -Fuente 'Windows usa TSC por defecto; HPET solo si se fuerza.'))
        }
    }

    # --- Autotuning de TCP deshabilitado --------------------------------
    try {
        $tcp = Get-NetTCPSetting -SettingName 'Internet' -ErrorAction Stop
        $at = "$($tcp.AutoTuningLevelLocal)"
        if ($at -and $at -ne 'Normal') {
            $f.Add((New-ZenFinding -Id 'TCP_AutoTuning' -Titulo 'Autotuning de ventana TCP fuera del default' -Severidad 'Media' `
                -Actual $at -PorDefecto 'Normal' -Fixable $true `
                -Detalle 'Desactivar el autotuning es un consejo muy repetido y suele REDUCIR el rendimiento: limita el tamano de la ventana de recepcion y con eso el caudal en enlaces rapidos o con latencia alta. El default es Normal.' `
                -Fuente 'Get-NetTCPSetting / Set-NetTCPSetting'))
        }
    } catch { }

    # --- Pagefile completamente deshabilitado ---------------------------
    $pf = Get-ZenRegValue -Path $script:MemMgmt -Name 'PagingFiles'
    $pfTexto = "$pf".Trim()
    if ([string]::IsNullOrWhiteSpace($pfTexto)) {
        $f.Add((New-ZenFinding -Id 'Pagefile_Off' -Titulo 'Pagefile completamente deshabilitado' -Severidad 'Alta' `
            -Actual '(vacio)' -PorDefecto 'gestionado por el sistema' -Fixable $true `
            -Detalle 'Sin pagefile el limite de confirmacion queda en la RAM sola: aparecen errores de "memoria insuficiente" aunque sobre RAM libre, y NO se pueden generar volcados de fallo para diagnosticar un BSOD.' `
            -Fuente 'learn.microsoft.com/troubleshoot/windows-client/performance/introduction-to-the-page-file'))
    }

    # --- SystemResponsiveness en 0 --------------------------------------
    $sr = Get-ZenRegInt -Path $script:MMProfile -Name 'SystemResponsiveness'
    if ($null -ne $sr -and $sr -eq 0) {
        $f.Add((New-ZenFinding -Id 'MMCSS_SR0' -Titulo 'SystemResponsiveness en 0' -Severidad 'Media' `
            -Actual '0' -PorDefecto '20' -Fixable $true `
            -Detalle 'Windows trata el 0 como caso especial y en varios equipos produce cortes de audio. El piso practico seguro es 10.' `
            -Fuente 'MMCSS (Multimedia Class Scheduler Service)'))
    }

    # --- NetworkThrottlingIndex mal desactivado -------------------------
    # 0xFFFFFFFF (4294967295 sin signo, o -1 con signo) es el valor CORRECTO
    # para desactivar; el que se flaggea es el 0, que no desactiva nada.
    $nti = Get-ZenRegInt -Path $script:MMProfile -Name 'NetworkThrottlingIndex'
    if ($null -ne $nti -and $nti -eq 0) {
        $f.Add((New-ZenFinding -Id 'MMCSS_NTI0' -Titulo 'NetworkThrottlingIndex en 0' -Severidad 'Media' `
            -Actual '0' -PorDefecto '10' -Fixable $true `
            -Detalle 'El valor documentado para DESACTIVAR el limite es 0xFFFFFFFF, no 0. Muchas guias confunden los dos. Con 0 no se esta desactivando nada.' `
            -Fuente 'learn.microsoft.com/windows/win32/procthread/multimedia-class-scheduler-service'))
    }

    # --- Prefetcher deshabilitado ---------------------------------------
    $ep = Get-ZenRegInt -Path $script:PrefetchP -Name 'EnablePrefetcher'
    if ($null -ne $ep -and $ep -eq 0) {
        $f.Add((New-ZenFinding -Id 'Prefetch_Off' -Titulo 'Prefetcher deshabilitado' -Severidad 'Media' `
            -Actual '0' -PorDefecto '3' -Fixable $true `
            -Detalle 'Prefetch es lo que acelera el arranque y la apertura de aplicaciones. Desactivarlo es un consejo habitual de guias de optimizacion y hace lo contrario de lo que promete.' `
            -Fuente 'PrefetchParameters\EnablePrefetcher'))
    }

    # --- Servicios de mantenimiento -------------------------------------
    # WinDefend NO va aca: ver el bloque de antivirus mas abajo.
    $criticos = @(
        @{ N = 'wuauserv'; T = 'Windows Update deshabilitado'; D = 'El equipo deja de recibir parches de seguridad.' }
        @{ N = 'BITS';     T = 'BITS deshabilitado';           D = 'Windows Update y varias aplicaciones dependen de el para transferir en segundo plano.' }
    )
    foreach ($c in $criticos) {
        $w = Get-CimInstance -ClassName Win32_Service -Filter "Name='$($c.N)'" -ErrorAction SilentlyContinue
        if ($w -and $w.StartMode -eq 'Disabled') {
            $f.Add((New-ZenFinding -Id "Svc_$($c.N)" -Titulo $c.T -Severidad 'Alta' `
                -Actual 'Disabled' -PorDefecto 'Manual o Automatic' -Fixable $true `
                -Detalle $c.D -Fuente 'Win32_Service.StartMode'))
        }
    }

    # --- Antivirus: se evalua la PROTECCION, no el servicio --------------
    # Que WinDefend figure deshabilitado NO significa que el equipo este
    # desprotegido: al instalar otro antivirus, Windows pone Defender en modo
    # pasivo y eso es lo esperado. Mirar solo el StartMode da un falso positivo.
    #
    # Ademas Microsoft es explicito: "You should not disable, stop, or modify
    # associated services such as wscsvc, WinDefend, or MsMpEng". Por eso este
    # hallazgo NUNCA es auto-corregible: se deriva a Seguridad de Windows.
    $wd = Get-CimInstance -ClassName Win32_Service -Filter "Name='WinDefend'" -ErrorAction SilentlyContinue
    if ($wd -and $wd.StartMode -eq 'Disabled') {

        $productos = @()
        try {
            $productos = @(Get-CimInstance -Namespace 'root\SecurityCenter2' -ClassName 'AntiVirusProduct' -ErrorAction Stop)
        } catch { }

        # productState: el segundo byte del valor en hexadecimal indica si el
        # producto esta activo (0x10 o mas).
        $activosDeTerceros = @()
        foreach ($p in $productos) {
            if ("$($p.displayName)" -match 'Windows Defender|Microsoft Defender') { continue }
            $hex = '{0:x6}' -f [int]$p.productState
            $byteEstado = [Convert]::ToInt32($hex.Substring(2, 2), 16)
            if ($byteEstado -ge 0x10) { $activosDeTerceros += "$($p.displayName)" }
        }

        $modo = $null
        try {
            if (Get-Command -Name 'Get-MpComputerStatus' -ErrorAction SilentlyContinue) {
                $modo = "$((Get-MpComputerStatus -ErrorAction Stop).AMRunningMode)"
            }
        } catch { }

        if ($activosDeTerceros.Count -gt 0) {
            $f.Add((New-ZenFinding -Id 'AV_Passive' -Titulo 'Defender inactivo porque otro antivirus tomo el control' -Severidad 'Info' `
                -Actual ("protegido por: {0}" -f ($activosDeTerceros -join ', ')) -PorDefecto 'un antivirus activo' -Fixable $false `
                -Detalle ("Es el comportamiento NORMAL de Windows: al instalar otro antivirus, Defender pasa a modo pasivo. El equipo esta protegido{0}. No hay nada que corregir." -f `
                    $(if ($modo) { " (AMRunningMode: $modo)" } else { '' })) `
                -Fuente 'root\SecurityCenter2 AntiVirusProduct'))
        }
        else {
            $tamper = Get-ZenRegInt -Path $script:DefFeat -Name 'TamperProtection'
            $tamperTxt = if ($tamper -eq 5) { 'activada' } elseif ($null -ne $tamper) { 'desactivada' } else { 'desconocida' }

            $f.Add((New-ZenFinding -Id 'AV_None' -Titulo 'El equipo no tiene antivirus activo' -Severidad 'Alta' `
                -Actual 'WinDefend deshabilitado y ningun otro AV registrado' -PorDefecto 'Defender activo' -Fixable $false `
                -Detalle ("No se detecto ningun antivirus protegiendo el equipo. Causa habitual: se desinstalo un antivirus de terceros y Defender no se reactivo solo. ZenOpti NO lo corrige por script: Microsoft desaconseja modificar WinDefend y Tamper Protection lo bloquea (ahora esta {0}). Reactivalo desde Seguridad de Windows > Proteccion antivirus y contra amenazas." -f $tamperTxt) `
                -Fuente 'learn.microsoft.com/defender-endpoint/microsoft-defender-antivirus-compatibility'))
        }
    }

    # --- Directivas que BLOQUEAN reactivar Defender ---------------------
    # Se comprueban siempre, no solo cuando WinDefend esta deshabilitado: son
    # la razon por la que el boton de Seguridad de Windows aparece gris y el
    # usuario no entiende por que no puede reactivarlo. A diferencia del
    # servicio, estos SI son valores de registro que podemos revertir.
    $dis = Get-ZenRegInt -Path $script:DefPolicy -Name 'DisableAntiSpyware'
    if ($null -ne $dis -and $dis -eq 1) {
        $f.Add((New-ZenFinding -Id 'AV_PolicyDisable' -Titulo 'Directiva DisableAntiSpyware activa' -Severidad 'Alta' `
            -Actual '1' -PorDefecto '(sin definir)' -Fixable $true `
            -Detalle 'Esta directiva la escriben muchos scripts de debloat. Mientras este puesta, el interruptor de Defender en Seguridad de Windows queda deshabilitado y no se puede reactivar desde la interfaz. Quitarla es el primer paso para recuperar la proteccion.' `
            -Fuente 'Policies\Microsoft\Windows Defender\DisableAntiSpyware'))
    }

    $disRt = Get-ZenRegInt -Path $script:DefRtPol -Name 'DisableRealtimeMonitoring'
    if ($null -ne $disRt -and $disRt -eq 1) {
        $f.Add((New-ZenFinding -Id 'AV_PolicyRealtime' -Titulo 'Directiva DisableRealtimeMonitoring activa' -Severidad 'Alta' `
            -Actual '1' -PorDefecto '(sin definir)' -Fixable $true `
            -Detalle 'Desactiva la proteccion en tiempo real por directiva. Aunque el servicio arranque, no analiza nada mientras este puesta.' `
            -Fuente 'Policies\Microsoft\Windows Defender\Real-Time Protection'))
    }

    # --- SysMain deshabilitado con HDD de sistema -----------------------
    $esSsd = Test-ZenSystemDriveIsSsd
    $sm = Get-CimInstance -ClassName Win32_Service -Filter "Name='SysMain'" -ErrorAction SilentlyContinue
    if ($sm -and $sm.StartMode -eq 'Disabled' -and $esSsd -eq $false) {
        $f.Add((New-ZenFinding -Id 'SysMain_HDD' -Titulo 'SysMain deshabilitado en un disco mecanico' -Severidad 'Media' `
            -Actual 'Disabled' -PorDefecto 'Automatic' -Fixable $true `
            -Detalle 'La recomendacion de desactivar SysMain aplica a equipos donde causa uso alto de disco. En un HDD, que es justo donde la precarga mas ayuda, desactivarlo empeora la apertura de aplicaciones.' `
            -Fuente 'Medicion de consumo real, no presencia de SSD'))
    }

    # --- TRIM deshabilitado con SSD -------------------------------------
    $ddn = Get-ZenRegInt -Path $script:FileSys -Name 'DisableDeleteNotify'
    if ($null -ne $ddn -and $ddn -ne 0 -and $esSsd -eq $true) {
        $f.Add((New-ZenFinding -Id 'TRIM_Off' -Titulo 'TRIM deshabilitado con un SSD de sistema' -Severidad 'Alta' `
            -Actual "$ddn" -PorDefecto '0' -Fixable $true `
            -Detalle 'Sin TRIM el SSD degrada su velocidad de escritura con el tiempo y aumenta el desgaste.' `
            -Fuente 'fsutil behavior query DisableDeleteNotify'))
    }

    # --- Tarea de optimizacion de unidades deshabilitada ----------------
    try {
        $t = Get-ScheduledTask -TaskPath '\Microsoft\Windows\Defrag\' -TaskName 'ScheduledDefrag' -ErrorAction Stop
        if ($t.State -eq 'Disabled') {
            $f.Add((New-ZenFinding -Id 'Defrag_Task' -Titulo 'Tarea de optimizacion de unidades deshabilitada' -Severidad 'Media' `
                -Actual 'Disabled' -PorDefecto 'Ready' -Fixable $true `
                -Detalle 'Esa tarea es la que ejecuta el TRIM semanal en SSD. Se la suele desactivar creyendo que desfragmenta el SSD: no lo hace.' `
                -Fuente 'Optimize-Volume / ScheduledDefrag'))
        }
    } catch { }

    # --- Plan de energia -------------------------------------------------
    $plan = Get-ZenActivePowerScheme
    if ($plan) {
        $balanceado = '381b4222-f694-41f0-9685-ff5bb260df2e'
        if ($plan.Guid -eq $balanceado) {
            $f.Add((New-ZenFinding -Id 'Power_Balanced' -Titulo 'Plan de energia Equilibrado' -Severidad 'Info' `
                -Actual $plan.Nombre -PorDefecto 'Equilibrado' -Fixable $true `
                -Detalle 'Equilibrado estaciona nucleos y baja frecuencias para ahorrar energia, lo que agrega latencia de despertar. Alto rendimiento o Ultimate Performance la reducen a costa de mas consumo y temperatura. En un portatil con bateria la contrapartida es grande.' `
                -Fuente 'powercfg /getactivescheme'))
        }
    }

    $f.ToArray()
}

#endregion

#region --- Correccion --------------------------------------------------------

<#
.SYNOPSIS
    Corrige un hallazgo concreto, dejando el cambio en el ledger.
#>
function Repair-ZenAuditFinding {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [Parameter(Mandatory)][string]$Id
    )

    switch -Regex ($Id) {

        '^BCD_(.+)$' {
            $clave = $Matches[1]
            $previo = Get-ZenBcdValue -Name $clave
            if ($PSCmdlet.ShouldProcess("BCD/$clave", 'Eliminar el valor forzado')) {
                $del = Invoke-ZenNative -FilePath (Join-Path $env:SystemRoot 'System32\bcdedit.exe') -Arguments @('/deletevalue', $clave)
                if ($del.Success) {
                    Register-ZenChange -ChangeSet $ChangeSet -Kind 'SystemSetting' -Target 'BCD' `
                        -Name $clave -PreviousValue $(if ($previo) { $previo } else { '(ausente)' }) -NewValue '(ausente)' `
                        -Extra @{ Domain = 'Bcd' } `
                        -Reason 'Devuelve la seleccion de reloj a Windows'
                    Write-ZenAuditLog "BCD '$clave' eliminado. Requiere reinicio." -Level OK
                    return $true
                }
                Write-ZenAuditLog ("bcdedit devolvio codigo {0}: {1}" -f $del.ExitCode, $del.Output.Trim()) -Level ERROR
            }
            return $false
        }

        '^TCP_AutoTuning$' {
            $prev = "$((Get-NetTCPSetting -SettingName 'Internet').AutoTuningLevelLocal)"
            if ($PSCmdlet.ShouldProcess('TCP Internet', 'AutoTuningLevelLocal = Normal')) {
                Set-NetTCPSetting -SettingName 'Internet' -AutoTuningLevelLocal Normal -ErrorAction Stop
                Register-ZenChange -ChangeSet $ChangeSet -Kind 'SystemSetting' -Target 'NetTcp' `
                    -Name 'AutoTuningLevelLocal' -PreviousValue $prev -NewValue 'Normal' `
                    -Extra @{ Domain = 'NetTcp' } -Reason 'Restaura el default de Windows'
                Write-ZenAuditLog "Autotuning de TCP: $prev -> Normal" -Level OK
                return $true
            }
            return $false
        }

        '^MMCSS_SR0$' {
            Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:MMProfile `
                -Name 'SystemResponsiveness' -Value 10 -Type DWord `
                -Reason 'El 0 causa cortes de audio; 10 es el piso seguro'
            return $true
        }

        '^MMCSS_NTI0$' {
            # -1 es el patron de bits de 0xFFFFFFFF (ver ZenOpti.Network).
            Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:MMProfile `
                -Name 'NetworkThrottlingIndex' -Value (-1) -Type DWord `
                -Reason 'Valor documentado para desactivar el limite'
            return $true
        }

        '^Prefetch_Off$' {
            Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:PrefetchP `
                -Name 'EnablePrefetcher' -Value 3 -Type DWord -Reason 'Restaura el default de Windows'
            return $true
        }

        '^TRIM_Off$' {
            Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:FileSys `
                -Name 'DisableDeleteNotify' -Value 0 -Type DWord -Reason 'Rehabilita TRIM'
            try { & "$env:SystemRoot\System32\fsutil.exe" behavior set DisableDeleteNotify 0 | Out-Null } catch { }
            return $true
        }

        '^AV_PolicyDisable$' {
            # Esto SI se puede: es un valor de directiva, no el servicio
            # protegido. Quitarlo desbloquea el interruptor de la interfaz.
            Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:DefPolicy `
                -Name 'DisableAntiSpyware' -Value 0 -Type DWord `
                -Reason 'Desbloquea la reactivacion de Defender desde Seguridad de Windows'
            Write-ZenAuditLog 'Directiva quitada. Ahora reactiva Defender desde Seguridad de Windows y reinicia.' -Level OK
            return $true
        }

        '^AV_PolicyRealtime$' {
            Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:DefRtPol `
                -Name 'DisableRealtimeMonitoring' -Value 0 -Type DWord `
                -Reason 'Rehabilita la proteccion en tiempo real'
            return $true
        }

        '^AV_' {
            # El resto NO. Microsoft desaconseja modificar WinDefend y Tamper
            # Protection lo bloquea igual: intentarlo solo daria un Access
            # Denied y una falsa sensacion de haberlo resuelto.
            Write-ZenAuditLog 'El antivirus se gestiona desde Seguridad de Windows, no desde aca.' -Level WARN
            Write-ZenAuditLog 'Abri: Seguridad de Windows > Proteccion antivirus y contra amenazas.' -Level INFO
            return $false
        }

        '^Svc_(.+)$' {
            $svc = $Matches[1]
            if ($svc -eq 'WinDefend') {
                Write-ZenAuditLog 'WinDefend no se modifica por script. Usa Seguridad de Windows.' -Level WARN
                return $false
            }
            $w = Get-CimInstance -ClassName Win32_Service -Filter "Name='$svc'" -ErrorAction SilentlyContinue
            if (-not $w) { return $false }
            $prev = ConvertTo-ZenStartupType -StartMode ([string]$w.StartMode)
            $destino = if ($svc -eq 'wuauserv') { 'Manual' } else { 'Automatic' }
            if ($PSCmdlet.ShouldProcess($svc, "StartupType = $destino")) {
                Set-Service -Name $svc -StartupType $destino -ErrorAction Stop
                Register-ZenChange -ChangeSet $ChangeSet -Kind 'Service' -Target $svc `
                    -Name 'StartupType' -PreviousValue $prev -NewValue $destino `
                    -Extra @{ PreviousStatus = [string]$w.State } `
                    -Reason 'Servicio critico que estaba deshabilitado'
                Write-ZenAuditLog "Servicio '$svc': $prev -> $destino" -Level OK
                return $true
            }
            return $false
        }

        '^SysMain_HDD$' {
            $w = Get-CimInstance -ClassName Win32_Service -Filter "Name='SysMain'" -ErrorAction SilentlyContinue
            if (-not $w) { return $false }
            if ($PSCmdlet.ShouldProcess('SysMain', 'StartupType = Automatic')) {
                Set-Service -Name 'SysMain' -StartupType Automatic -ErrorAction Stop
                Register-ZenChange -ChangeSet $ChangeSet -Kind 'Service' -Target 'SysMain' `
                    -Name 'StartupType' -PreviousValue 'Disabled' -NewValue 'Automatic' `
                    -Extra @{ PreviousStatus = [string]$w.State } `
                    -Reason 'En HDD la precarga ayuda'
                return $true
            }
            return $false
        }

        '^Defrag_Task$' {
            if ($PSCmdlet.ShouldProcess('ScheduledDefrag', 'Habilitar')) {
                Enable-ScheduledTask -TaskPath '\Microsoft\Windows\Defrag\' -TaskName 'ScheduledDefrag' | Out-Null
                Register-ZenChange -ChangeSet $ChangeSet -Kind 'ScheduledTask' `
                    -Target '\Microsoft\Windows\Defrag\|ScheduledDefrag' -Name 'ScheduledDefrag' `
                    -PreviousValue 'Disabled' -NewValue 'Ready' -Reason 'Ejecuta el TRIM semanal'
                return $true
            }
            return $false
        }

        '^Power_Balanced$' {
            return (Set-ZenPowerPlan -ChangeSet $ChangeSet -Plan 'HighPerformance')
        }

        default {
            Write-ZenAuditLog "No hay correccion automatica para '$Id'." -Level WARN
            return $false
        }
    }
}

#endregion

#region --- Plan de energia ---------------------------------------------------

<#
.SYNOPSIS
    Cambia el plan de energia y opcionalmente desactiva el core parking.
.DESCRIPTION
    Ultimate Performance no viene visible por defecto: hay que duplicarlo desde
    su GUID conocido. No esta disponible en todas las ediciones ni en equipos a
    bateria, asi que si falla se cae a Alto rendimiento.

    CONTRAPARTIDA REAL: estos planes desactivan el ahorro de energia. En un
    portatil recortan la autonomia de forma notoria y suben la temperatura. La
    ganancia frente a "Alto rendimiento" suele ser chica.

    Core parking: con CPMINCORES en 100 Windows deja de estacionar nucleos. Eso
    elimina la latencia de despertarlos, a costa de mas consumo en reposo.
.PARAMETER Plan
    HighPerformance o Ultimate.
#>
function Set-ZenPowerPlan {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [ValidateSet('HighPerformance', 'Ultimate', 'Balanced')][string]$Plan = 'HighPerformance',
        [switch]$DisableCoreParking
    )

    $actual = Get-ZenActivePowerScheme
    if (-not $actual) {
        Write-ZenAuditLog 'No se pudo leer el plan de energia activo.' -Level ERROR
        return $false
    }

    $destino = switch ($Plan) {
        'Balanced'        { '381b4222-f694-41f0-9685-ff5bb260df2e' }
        'HighPerformance' { '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' }
        'Ultimate'        { $script:UltimateGuid }
    }

    $powercfg = Join-Path $env:SystemRoot 'System32\powercfg.exe'
    $altoRend = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'

    if ($Plan -eq 'Ultimate') {
        # OJO: '/duplicatescheme <guid>' NO activa el GUID de la plantilla: crea
        # un plan NUEVO con un GUID distinto, que imprime en su salida. Intentar
        # activar el GUID original devuelve "No se admite". Hay que quedarse con
        # el GUID que devuelve la duplicacion, o el que ya exista en la lista.
        $lista = Invoke-ZenNative -FilePath $powercfg -Arguments @('/list')
        $encontrado = $null

        # Si ya se duplico antes, aparece listado con su nombre.
        foreach ($linea in ($lista.Output -split "`r?`n")) {
            if ($linea -match 'Ultimate|Rendimiento (m[aá]ximo|definitivo)') {
                if ($linea -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
                    $encontrado = $Matches[1]
                    break
                }
            }
        }

        if (-not $encontrado) {
            $dup = Invoke-ZenNative -FilePath $powercfg -Arguments @('/duplicatescheme', $script:UltimateGuid)
            if ($dup.Success -and $dup.Output -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
                $encontrado = $Matches[1]
                Write-ZenAuditLog "Ultimate Performance creado con GUID $encontrado" -Level OK
            }
        }

        if ($encontrado) {
            $destino = $encontrado
        } else {
            Write-ZenAuditLog 'Ultimate Performance no esta disponible en este equipo (es normal en portatiles y algunas ediciones). Se usa Alto rendimiento.' -Level WARN
            $destino = $altoRend
            $Plan = 'HighPerformance'
        }
    }

    if ($PSCmdlet.ShouldProcess($Plan, 'Activar plan de energia')) {
        $act = Invoke-ZenNative -FilePath $powercfg -Arguments @('/setactive', $destino)

        if (-not $act.Success -and $destino -ne $altoRend) {
            Write-ZenAuditLog "No se pudo activar el plan (codigo $($act.ExitCode)). Se intenta con Alto rendimiento." -Level WARN
            $destino = $altoRend
            $act = Invoke-ZenNative -FilePath $powercfg -Arguments @('/setactive', $destino)
        }

        if (-not $act.Success) {
            Write-ZenAuditLog ("No se pudo cambiar el plan de energia (codigo {0}): {1}" -f `
                $act.ExitCode, $act.Output.Trim()) -Level ERROR
            return $false
        }

        # Verificar que el cambio ocurrio de verdad, no confiar en el codigo.
        $verif = Get-ZenActivePowerScheme
        if ($verif -and $verif.Guid -ne $destino) {
            Write-ZenAuditLog "powercfg dijo OK pero el plan activo sigue siendo '$($verif.Nombre)'." -Level ERROR
            return $false
        }
        Register-ZenChange -ChangeSet $ChangeSet -Kind 'SystemSetting' -Target 'PowerScheme' `
            -Name 'ActiveScheme' -PreviousValue $actual.Guid -NewValue $destino `
            -Extra @{ Domain = 'PowerScheme' } -Reason "Plan $Plan"
        Write-ZenAuditLog "Plan de energia: $($actual.Nombre) -> $Plan" -Level OK
    }

    if ($DisableCoreParking) {
        if ($PSCmdlet.ShouldProcess('Core parking', 'CPMINCORES = 100')) {
            # El texto de powercfg /q esta TRADUCIDO, asi que buscar
            # "Current AC Power Setting Index" falla en un Windows en espanol.
            # La ESTRUCTURA en cambio es fija: los dos ultimos valores 0x son
            # el indice actual de CA y el de CC, en ese orden.
            $prev = '0'
            $q = Invoke-ZenNative -FilePath $powercfg -Arguments @('/q', 'SCHEME_CURRENT', 'SUB_PROCESSOR', 'CPMINCORES')
            $hex = [regex]::Matches($q.Output, '0x([0-9a-fA-F]{8})')
            if ($hex.Count -ge 2) {
                try { $prev = [string]([Convert]::ToInt64($hex[$hex.Count - 2].Groups[1].Value, 16)) } catch { }
            }

            $null = Invoke-ZenNative -FilePath $powercfg -Arguments @('/setacvalueindex', 'SCHEME_CURRENT', 'SUB_PROCESSOR', 'CPMINCORES', '100')
            $null = Invoke-ZenNative -FilePath $powercfg -Arguments @('/setactive', 'SCHEME_CURRENT')

            Register-ZenChange -ChangeSet $ChangeSet -Kind 'SystemSetting' -Target 'PowerValue' `
                -Name 'SUB_PROCESSOR|CPMINCORES' -PreviousValue $prev -NewValue '100' `
                -Extra @{ Domain = 'PowerValue' } `
                -Reason 'Evita la latencia de despertar nucleos estacionados'
            Write-ZenAuditLog 'Core parking desactivado (CPMINCORES = 100).' -Level OK
        }
    }

    return $true
}

<#
.SYNOPSIS
    Corre la auditoria completa y corrige lo que se le indique.
.PARAMETER Fix
    Ids a corregir. Sin esto solo reporta.
.EXAMPLE
    Invoke-ZenAudit
.EXAMPLE
    Invoke-ZenAudit -Fix TCP_AutoTuning, Prefetch_Off
#>
function Invoke-ZenAudit {
    [CmdletBinding(SupportsShouldProcess)]
    param([string[]]$Fix)

    Write-ZenAuditLog '=== ZenOpti :: Auditoria del sistema ===' -Level INFO
    $hallazgos = @(Get-ZenAuditReport)

    if (-not $hallazgos.Count) {
        Write-ZenAuditLog 'Sin hallazgos: no se detectaron ajustes fuera del default documentado.' -Level OK
        return [pscustomobject]@{ Findings = @(); Fixed = 0; LedgerPath = $null }
    }

    Write-ZenAuditLog ("{0} hallazgo(s): {1} alta, {2} media, {3} informativo." -f $hallazgos.Count,
        @($hallazgos | Where-Object Severidad -eq 'Alta').Count,
        @($hallazgos | Where-Object Severidad -eq 'Media').Count,
        @($hallazgos | Where-Object Severidad -eq 'Info').Count) -Level WARN

    if (-not $Fix) {
        return [pscustomobject]@{ Findings = $hallazgos; Fixed = 0; LedgerPath = $null }
    }

    $cs = New-ZenChangeSet -Name 'Audit'
    $corregidos = 0
    foreach ($id in $Fix) {
        try {
            if (Repair-ZenAuditFinding -ChangeSet $cs -Id $id) { $corregidos++ }
        } catch {
            Write-ZenAuditLog "Fallo al corregir '$id': $($_.Exception.Message)" -Level ERROR
        }
    }

    $ledger = $null
    if ($cs.Entries.Count -gt 0) { $ledger = Save-ZenChangeSet -ChangeSet $cs }

    [pscustomobject]@{ Findings = $hallazgos; Fixed = $corregidos; LedgerPath = $ledger }
}

#endregion

Export-ModuleMember -Function @(
    'Invoke-ZenNative'
    'Get-ZenAuditReport'
    'Repair-ZenAuditFinding'
    'Set-ZenPowerPlan'
    'Invoke-ZenAudit'
    'Get-ZenActivePowerScheme'
)
