#Requires -Version 5.1
<#
    ZenOpti - Modulo de Seguridad y Respaldo
    ----------------------------------------
    Pilar de reversibilidad. Ninguna optimizacion debe ejecutarse si este
    modulo no confirma: (1) elevacion, (2) punto de restauracion, (3) export
    del registro.

    NOTA DE ENCODING: el archivo se mantiene en ASCII puro a proposito.
    PowerShell 5.1 interpreta .ps1/.psm1 sin BOM como ANSI, lo que corrompe
    acentos. Los caracteres no-ASCII que SI importan funcionalmente (el nombre
    del punto de restauracion) se construyen con [char] para ser inmunes al
    encoding del archivo.

    Referencias tecnicas:
      - SystemRestore WMI class (root\default):
        https://learn.microsoft.com/windows/win32/sr/systemrestore
      - SystemRestorePointCreationFrequency (throttle de 24h):
        https://learn.microsoft.com/windows/win32/sr/disabling-system-restore
      - reg.exe export/import:
        https://learn.microsoft.com/windows-server/administration/windows-commands/reg-export
#>

$ErrorActionPreference = 'Stop'

# "Optimizacion_Previa" con o-acute (U+00F3) inmune al encoding del archivo.
$script:ZenDefaultRestorePointName = 'Optimizaci' + [char]0xF3 + 'n_Previa'
$script:ZenRoot    = Join-Path $env:ProgramData 'ZenOpti'
$script:ZenLogPath = $null
$script:RegExe     = Join-Path $env:SystemRoot 'System32\reg.exe'

# Claves objetivo agrupadas por dominio. reg.exe export es recursivo:
# exportar la raiz cubre todas las subclaves.
$script:ZenRegistryTargets = [ordered]@{
    Multimedia = @(
        # MMCSS: SystemResponsiveness, NetworkThrottlingIndex, perfil Games
        'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
        # Win32PrioritySeparation (quantum del scheduler -> frame pacing)
        'HKLM\SYSTEM\CurrentControlSet\Control\PriorityControl'
        # Game Bar / Game DVR (captura en background = stutter).
        # OJO: son TRES claves distintas, no variantes de la misma. El modulo
        # Games escribe en la de Policies; si falta aca, ese cambio quedaria
        # fuera del respaldo.
        'HKCU\System\GameConfigStore'
        'HKCU\SOFTWARE\Microsoft\GameBar'
        'HKLM\SOFTWARE\Policies\Microsoft\Windows\GameDVR'
        'HKLM\SOFTWARE\Microsoft\PolicyManager\default\ApplicationManagement\AllowGameDVR'
    )
    Network = @(
        # Stack TCP/IP: TcpAckFrequency, TCPNoDelay, MTU, interfaces
        'HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
        'HKLM\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters'
        # Ancillary Function Driver (buffers de sockets Winsock)
        'HKLM\SYSTEM\CurrentControlSet\Services\AFD\Parameters'
        # QoS Packet Scheduler: NonBestEffortLimit (reserva del 20%)
        'HKLM\SYSTEM\CurrentControlSet\Services\Psched'
        'HKLM\SOFTWARE\Policies\Microsoft\Windows\Psched'
        # Cliente DNS: cache negativo, NetFailureCacheTime
        'HKLM\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters'
        # Clase de adaptadores de red: interrupt moderation, EEE, RSS, offloads
        'HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
    )
    Graphics = @(
        # HwSchMode (HAGS), TdrDelay, TdrLevel
        'HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'
    )
    Storage = @(
        # PagingFiles (REG_MULTI_SZ) y parametros de memoria virtual
        'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
        # CrashDumpEnabled: define el minimo de pagefile requerido
        'HKLM\SYSTEM\CurrentControlSet\Control\CrashControl'
        # DisableDeleteNotify (TRIM)
        'HKLM\SYSTEM\CurrentControlSet\Control\FileSystem'
    )
    Telemetry = @(
        'HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection'
        'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\DataCollection'
        'HKLM\SYSTEM\CurrentControlSet\Services\DiagTrack'
        'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\AdvertisingInfo'
        'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    )
}

#region --- Logging -----------------------------------------------------------

function Write-ZenLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '[{0}][{1,-5}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'OK'    { Write-Host $line -ForegroundColor Green }
        default { Write-Host $line -ForegroundColor Gray }
    }
    if ($script:ZenLogPath) {
        try { Add-Content -LiteralPath $script:ZenLogPath -Value $line -Encoding UTF8 } catch { }
    }
}

function Initialize-ZenLog {
    [CmdletBinding()]
    param([string]$Directory = (Join-Path $script:ZenRoot 'Logs'))

    if (-not (Test-Path -LiteralPath $Directory)) {
        New-Item -Path $Directory -ItemType Directory -Force | Out-Null
    }
    $script:ZenLogPath = Join-Path $Directory ('ZenOpti_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    $script:ZenLogPath
}

#endregion

#region --- 1. Verificacion de privilegios ------------------------------------

<#
.SYNOPSIS
    Verifica si la sesion actual corre con privilegios de Administrador.
.DESCRIPTION
    Consulta el token del proceso via WindowsPrincipal. Devuelve $true/$false.
    Con -Enforce lanza una excepcion terminante en vez de devolver $false,
    para usar como guarda al inicio de cualquier rutina destructiva.
.PARAMETER Enforce
    Aborta la ejecucion si no hay elevacion.
.PARAMETER Relaunch
    Relanza el script indicado (o el que invoco a esta funcion) elevado via UAC.
.PARAMETER ScriptPath
    Ruta explicita a relanzar. Si se omite se deduce del llamador.
.EXAMPLE
    Test-ZenAdministrator -Enforce
.EXAMPLE
    Test-ZenAdministrator -Relaunch -ScriptPath $PSCommandPath
#>
function Test-ZenAdministrator {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [switch]$Enforce,
        [switch]$Relaunch,
        [string]$ScriptPath
    )

    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    $isAdmin   = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    if ($isAdmin) {
        Write-ZenLog "Elevacion confirmada. Usuario: $($identity.Name)" -Level OK
        return $true
    }

    Write-ZenLog "Sesion SIN privilegios de Administrador. Usuario: $($identity.Name)" -Level WARN

    if ($Relaunch) {
        $invocation = $ScriptPath
        if ([string]::IsNullOrWhiteSpace($invocation)) {
            $invocation = $PSCmdlet.MyInvocation.PSCommandPath
        }
        if (-not [string]::IsNullOrWhiteSpace($invocation)) {
            Write-ZenLog "Relanzando elevado via UAC: $invocation" -Level INFO
            $psExe = (Get-Process -Id $PID).Path
            Start-Process -FilePath $psExe -Verb RunAs `
                -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$invocation`"")
            exit 0
        }
        Write-ZenLog 'No se pudo determinar la ruta del script para relanzar.' -Level ERROR
    }

    if ($Enforce) {
        throw 'ZenOpti requiere privilegios de Administrador. Abra PowerShell con "Ejecutar como administrador".'
    }

    return $false
}

#endregion

#region --- 2. Punto de restauracion ------------------------------------------

function Test-ZenRestoreCapability {
    <#
    .SYNOPSIS
        Diagnostica si System Restore puede usarse en este equipo.
    #>
    [CmdletBinding()]
    param()

    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $result = [pscustomobject]@{
        IsClientSku   = ($os.ProductType -eq 1)
        SystemDrive   = $env:SystemDrive
        VssStartMode  = $null
        SwprvStartMode= $null
        Blocked       = $false
        Reason        = $null
    }

    if (-not $result.IsClientSku) {
        $result.Blocked = $true
        $result.Reason  = 'System Restore no esta disponible en ediciones Server.'
        return $result
    }

    foreach ($svc in 'VSS', 'swprv') {
        $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
        if (-not $s) {
            $result.Blocked = $true
            $result.Reason  = "El servicio '$svc' no existe en este sistema."
            return $result
        }
        $mode = (Get-CimInstance -ClassName Win32_Service -Filter "Name='$svc'").StartMode
        if ($svc -eq 'VSS') { $result.VssStartMode = $mode } else { $result.SwprvStartMode = $mode }
    }

    # Politica de grupo que deshabilita System Restore por completo.
    $policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\SystemRestore'
    if (Test-Path -LiteralPath $policy) {
        $dc = (Get-ItemProperty -LiteralPath $policy -ErrorAction SilentlyContinue).DisableConfig
        $dsr = (Get-ItemProperty -LiteralPath $policy -ErrorAction SilentlyContinue).DisableSR
        if ($dc -eq 1 -or $dsr -eq 1) {
            $result.Blocked = $true
            $result.Reason  = 'System Restore esta deshabilitado por directiva de grupo (DisableSR/DisableConfig).'
        }
    }
    return $result
}

<#
.SYNOPSIS
    Crea un Punto de Restauracion del Sistema llamado "Optimizacion_Previa".
.DESCRIPTION
    Usa la clase WMI/CIM SystemRestore (root\default), compatible con
    PowerShell 5.1 y 7.x (Checkpoint-Computer solo existe en 5.1).

    Maneja los tres motivos reales por los que un punto de restauracion falla
    silenciosamente en Windows 10/11:
      1. Proteccion del sistema desactivada en C: (default de fabrica).
      2. Throttle de 24 horas -> SystemRestorePointCreationFrequency.
      3. Servicios VSS / swprv en modo Disabled.

    Todo cambio colateral (frecuencia, StartMode de servicios) se registra en
    el objeto devuelto para poder revertirlo.
.PARAMETER Name
    Descripcion del punto. Default: "Optimizacion_Previa".
.PARAMETER BypassFrequencyLimit
    Pone temporalmente SystemRestorePointCreationFrequency=0 y restaura el
    valor original al terminar. Default: $true.
.PARAMETER TimeoutSeconds
    Espera maxima para que VSS materialice el punto. Default: 180.
.EXAMPLE
    $rp = New-ZenRestorePoint -Verbose
#>
function New-ZenRestorePoint {
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    [OutputType([pscustomobject])]
    param(
        [ValidateNotNullOrEmpty()]
        [string]$Name = $script:ZenDefaultRestorePointName,

        [bool]$BypassFrequencyLimit = $true,

        [ValidateRange(30, 900)]
        [int]$TimeoutSeconds = 180
    )

    Test-ZenAdministrator -Enforce | Out-Null

    $report = [pscustomobject]@{
        Success               = $false
        Name                  = $Name
        SequenceNumber        = $null
        CreationTime          = $null
        ProtectionWasEnabled  = $null
        OriginalFrequency     = $null   # $null = valor ausente (default 1440 min)
        ServicesChanged       = @()     # para revertir StartMode
        Message               = $null
    }

    $srKey     = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
    $freqName  = 'SystemRestorePointCreationFrequency'
    $freqTouched = $false

    try {
        $cap = Test-ZenRestoreCapability
        if ($cap.Blocked) {
            $report.Message = $cap.Reason
            Write-ZenLog $cap.Reason -Level ERROR
            return $report
        }

        # --- Servicios requeridos por VSS -----------------------------------
        foreach ($svc in 'VSS', 'swprv') {
            $mode = (Get-CimInstance -ClassName Win32_Service -Filter "Name='$svc'").StartMode
            if ($mode -eq 'Disabled') {
                if ($PSCmdlet.ShouldProcess($svc, 'Cambiar StartMode de Disabled a Manual')) {
                    Set-Service -Name $svc -StartupType Manual
                    $report.ServicesChanged += [pscustomobject]@{ Name = $svc; PreviousStartMode = 'Disabled' }
                    Write-ZenLog "Servicio '$svc' estaba Disabled -> cambiado a Manual (reversible)." -Level WARN
                }
            }
        }

        # --- Proteccion del sistema en la unidad de sistema ------------------
        # Firma real: uint32 Enable([in] String Drive) -- un solo parametro.
        # Ver: learn.microsoft.com/windows/win32/sr/enable-systemrestore
        $drive = "$env:SystemDrive\"
        $enabled = $false

        if (Get-Command -Name 'Enable-ComputerRestore' -ErrorAction SilentlyContinue) {
            # Ruta preferida en Windows PowerShell 5.1.
            try {
                Enable-ComputerRestore -Drive $drive -ErrorAction Stop
                $enabled = $true
            } catch {
                Write-ZenLog "Enable-ComputerRestore fallo: $($_.Exception.Message)" -Level WARN
            }
        }

        if (-not $enabled) {
            # Fallback WMI/CIM (PowerShell 7.x no incluye Enable-ComputerRestore).
            $enableResult = Invoke-CimMethod -Namespace 'root/default' -ClassName 'SystemRestore' `
                -MethodName 'Enable' -Arguments @{ Drive = $drive } -ErrorAction SilentlyContinue
            if ($enableResult -and $enableResult.ReturnValue -eq 0) { $enabled = $true }
            else {
                $rv = if ($enableResult) { $enableResult.ReturnValue } else { 'N/D' }
                Write-ZenLog "SystemRestore.Enable devolvio $rv. Se intenta crear el punto igualmente." -Level WARN
            }
        }

        $report.ProtectionWasEnabled = $enabled
        if ($enabled) { Write-ZenLog "Proteccion del sistema habilitada/confirmada en $drive" -Level OK }

        # --- Bypass del throttle de 24 horas ---------------------------------
        if ($BypassFrequencyLimit) {
            if (-not (Test-Path -LiteralPath $srKey)) {
                New-Item -Path $srKey -Force | Out-Null
            }
            $existing = Get-ItemProperty -LiteralPath $srKey -Name $freqName -ErrorAction SilentlyContinue
            if ($existing) { $report.OriginalFrequency = $existing.$freqName }
            Set-ItemProperty -LiteralPath $srKey -Name $freqName -Value 0 -Type DWord
            $freqTouched = $true
            Write-ZenLog "Throttle de 24h desactivado temporalmente (valor previo: $(if ($null -eq $report.OriginalFrequency) { 'ausente/1440' } else { $report.OriginalFrequency }))." -Level INFO
        }

        # --- Snapshot previo para verificar la creacion real -----------------
        $before = @(Get-CimInstance -Namespace 'root/default' -ClassName 'SystemRestore' -ErrorAction SilentlyContinue)
        $maxSeqBefore = if ($before.Count) { ($before | Measure-Object -Property SequenceNumber -Maximum).Maximum } else { 0 }

        if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Crear punto de restauracion '$Name'")) {
            $report.Message = 'Operacion cancelada por -WhatIf.'
            return $report
        }

        Write-ZenLog "Creando punto de restauracion '$Name'... (puede tardar hasta $TimeoutSeconds s)" -Level INFO

        # RestorePointType 12 = MODIFY_SETTINGS ; EventType 100 = BEGIN_SYSTEM_CHANGE
        $create = Invoke-CimMethod -Namespace 'root/default' -ClassName 'SystemRestore' `
            -MethodName 'CreateRestorePoint' -Arguments @{
                Description      = $Name
                RestorePointType = [uint32]12
                EventType        = [uint32]100
            }

        if ($create.ReturnValue -ne 0) {
            $hint = switch ($create.ReturnValue) {
                1058 { 'El servicio de restauracion esta deshabilitado (ERROR_SERVICE_DISABLED).' }
                1359 { 'Error interno de VSS. Reinicie el servicio Volume Shadow Copy.' }
                default { 'Consulte el codigo en la documentacion de SystemRestore.' }
            }
            $report.Message = "CreateRestorePoint fallo con codigo $($create.ReturnValue). $hint"
            Write-ZenLog $report.Message -Level ERROR
            return $report
        }

        # --- Verificacion: no confiar en el codigo de retorno ----------------
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        $newPoint = $null
        do {
            Start-Sleep -Seconds 2
            $after = @(Get-CimInstance -Namespace 'root/default' -ClassName 'SystemRestore' -ErrorAction SilentlyContinue)
            $newPoint = $after | Where-Object { $_.SequenceNumber -gt $maxSeqBefore } |
                        Sort-Object SequenceNumber -Descending | Select-Object -First 1
        } while (-not $newPoint -and (Get-Date) -lt $deadline)

        if (-not $newPoint) {
            $report.Message = "El sistema reporto exito pero no aparecio ningun punto nuevo en $TimeoutSeconds s. NO continue con las optimizaciones."
            Write-ZenLog $report.Message -Level ERROR
            return $report
        }

        # Get-CimInstance ya devuelve [DateTime]; Get-WmiObject devolvia el
        # string CIM DATETIME (yyyyMMddHHmmss.ffffff+UUU). Se cubren ambos.
        $created = Get-Date
        if ($newPoint.CreationTime -is [datetime]) {
            $created = $newPoint.CreationTime
        } elseif ($newPoint.CreationTime) {
            try {
                $created = [System.Management.ManagementDateTimeConverter]::ToDateTime([string]$newPoint.CreationTime)
            } catch {
                Write-ZenLog 'No se pudo convertir CreationTime; se usa la hora actual.' -Level WARN
            }
        }

        $report.Success        = $true
        $report.SequenceNumber = $newPoint.SequenceNumber
        $report.CreationTime   = $created
        $report.Message        = 'Punto de restauracion creado y verificado.'
        Write-ZenLog "Punto creado y VERIFICADO. Secuencia #$($newPoint.SequenceNumber) - $created" -Level OK

        return $report
    }
    catch {
        $report.Message = "Excepcion: $($_.Exception.Message)"
        Write-ZenLog $report.Message -Level ERROR
        return $report
    }
    finally {
        # Restaurar SIEMPRE la frecuencia original, aun si hubo excepcion.
        if ($freqTouched) {
            try {
                if ($null -eq $report.OriginalFrequency) {
                    Remove-ItemProperty -LiteralPath $srKey -Name $freqName -ErrorAction SilentlyContinue
                } else {
                    Set-ItemProperty -LiteralPath $srKey -Name $freqName -Value $report.OriginalFrequency -Type DWord
                }
                Write-ZenLog 'Throttle de creacion de puntos restaurado a su valor original.' -Level INFO
            } catch {
                Write-ZenLog "No se pudo restaurar '$freqName': $($_.Exception.Message)" -Level WARN
            }
        }
    }
}

#endregion

#region --- 3. Export del registro --------------------------------------------

function ConvertTo-ZenProviderPath {
    param([Parameter(Mandatory)][string]$RegPath)
    $map = @{ 'HKLM' = 'HKLM:'; 'HKCU' = 'HKCU:'; 'HKCR' = 'HKCR:'; 'HKU' = 'HKU:'; 'HKCC' = 'HKCC:' }
    $parts = $RegPath.Split('\', 2)
    if ($map.ContainsKey($parts[0])) {
        if ($parts.Count -eq 2) { return ('{0}\{1}' -f $map[$parts[0]], $parts[1]) }
        return $map[$parts[0]]
    }
    return $RegPath
}

<#
.SYNOPSIS
    Exporta a .reg las claves de registro que ZenOpti va a modificar.
.DESCRIPTION
    Usa reg.exe export (formato REGEDIT5, recursivo). Genera una carpeta
    con marca de tiempo que contiene:
      - un .reg por clave
      - manifest.json con SHA256 de cada archivo
      - Restore-ZenOptiBackup.ps1 para reimportar todo con doble clic

    LIMITACION HONESTA: 'reg import' fusiona, no sincroniza. Restaura los
    valores que existian, pero NO elimina valores nuevos creados despues del
    backup. Para una reversion total use el punto de restauracion.
.PARAMETER Scope
    Multimedia, Network, Graphics, Telemetry o All. Default: Multimedia, Network.
.PARAMETER Path
    Carpeta raiz de backups. Default: %ProgramData%\ZenOpti\Backups
.EXAMPLE
    Backup-ZenRegistry -Scope Multimedia, Network
#>
function Backup-ZenRegistry {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [ValidateSet('Multimedia', 'Network', 'Graphics', 'Storage', 'Telemetry', 'All')]
        [string[]]$Scope = @('Multimedia', 'Network'),

        [string]$Path = (Join-Path $script:ZenRoot 'Backups')
    )

    Test-ZenAdministrator -Enforce | Out-Null

    if (-not (Test-Path -LiteralPath $script:RegExe)) {
        throw "No se encontro reg.exe en $($script:RegExe)."
    }

    $scopes = if ($Scope -contains 'All') { @($script:ZenRegistryTargets.Keys) } else { $Scope }
    $stamp  = Get-Date -Format 'yyyyMMdd_HHmmss'
    $dest   = Join-Path $Path $stamp

    if (-not $PSCmdlet.ShouldProcess($dest, 'Exportar claves de registro')) {
        return
    }

    New-Item -Path $dest -ItemType Directory -Force | Out-Null
    Write-ZenLog "Destino del respaldo: $dest" -Level INFO

    $entries = New-Object System.Collections.Generic.List[object]

    foreach ($scopeName in $scopes) {
        foreach ($key in $script:ZenRegistryTargets[$scopeName]) {

            $providerPath = ConvertTo-ZenProviderPath -RegPath $key
            if (-not (Test-Path -LiteralPath $providerPath)) {
                Write-ZenLog "OMITIDA (no existe): $key" -Level WARN
                $entries.Add([pscustomobject]@{
                    Scope = $scopeName; Key = $key; File = $null
                    Status = 'NotFound'; SizeBytes = 0; Sha256 = $null
                })
                continue
            }

            $safeName = ($key -replace '^HK(LM|CU|CR|U|CC)\\', '' -replace '[\\/:*?"<>|{}]', '_' -replace '\s+', '')
            if ($safeName.Length -gt 110) { $safeName = $safeName.Substring($safeName.Length - 110) }
            $fileName = '{0}__{1}.reg' -f $scopeName, $safeName
            $filePath = Join-Path $dest $fileName

            # NOTA: con $ErrorActionPreference='Stop', PowerShell 5.1 convierte
            # stderr de un comando nativo redirigido con 2>&1 en error terminante.
            # Se baja la preferencia solo alrededor de la llamada nativa.
            $output = $null
            $code   = -1
            try {
                $prevEap = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                $output = & $script:RegExe export $key $filePath /y 2>&1
                $code   = $LASTEXITCODE
            } catch {
                $output = $_.Exception.Message
            } finally {
                $ErrorActionPreference = $prevEap
            }

            if ($code -ne 0 -or -not (Test-Path -LiteralPath $filePath)) {
                Write-ZenLog "FALLO export (codigo $code): $key -- $output" -Level ERROR
                $entries.Add([pscustomobject]@{
                    Scope = $scopeName; Key = $key; File = $fileName
                    Status = 'Failed'; SizeBytes = 0; Sha256 = $null
                })
                continue
            }

            $item = Get-Item -LiteralPath $filePath
            $hash = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash
            $entries.Add([pscustomobject]@{
                Scope = $scopeName; Key = $key; File = $fileName
                Status = 'OK'; SizeBytes = $item.Length; Sha256 = $hash
            })
            Write-ZenLog ('OK  {0,-10} {1} ({2:N0} bytes)' -f $scopeName, $key, $item.Length) -Level OK
        }
    }

    # --- Estado del sistema no representable en .reg -------------------------
    $sysStatePath = Join-Path $dest 'system-state.txt'
    $sysState = New-Object System.Collections.Generic.List[string]

    $snapshots = [ordered]@{
        'netsh int tcp show global'     = { & netsh.exe int tcp show global 2>&1 }
        'netsh int ip show offload'     = { & netsh.exe int ip show offload 2>&1 }
        'powercfg /getactivescheme'     = { & powercfg.exe /getactivescheme 2>&1 }
        'bcdedit /enum {current}'       = { & bcdedit.exe /enum '{current}' 2>&1 }
    }
    foreach ($label in @($snapshots.Keys)) {
        $sysState.Add("=== $label ===")
        $block = $snapshots[$label]
        try {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            $out = (& $block | Out-String)
            foreach ($l in ($out -split "`r?`n")) { $sysState.Add([string]$l) }
        } catch {
            $sysState.Add("(fallo: $($_.Exception.Message))")
        } finally {
            $ErrorActionPreference = $prevEap
        }
        $sysState.Add('')
    }
    Set-Content -LiteralPath $sysStatePath -Value $sysState.ToArray() -Encoding UTF8
    Write-ZenLog 'Estado de TCP/energia/arranque guardado en system-state.txt' -Level OK

    # --- Manifest ------------------------------------------------------------
    # OJO: '@($lista)' sobre un System.Collections.Generic.List[object] usado
    # como valor dentro de un literal [pscustomobject]@{...} lanza
    # "ArgumentException: los tipos de argumentos no coinciden". Se aplana con un
    # foreach, que funciona igual sobre List, array o $null y no depende del tipo.
    $entriesArray = @()
    foreach ($e in $entries) { $entriesArray += $e }

    $scopesArray = @()
    foreach ($s in $scopes) { $scopesArray += [string]$s }

    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $manifest = [pscustomobject]@{
        Tool          = 'ZenOpti.Safety'
        SchemaVersion = 1
        CreatedUtc    = (Get-Date).ToUniversalTime().ToString('o')
        ComputerName  = $env:COMPUTERNAME
        UserName      = $env:USERNAME
        OSCaption     = $os.Caption
        OSBuild       = $os.BuildNumber
        Scopes        = $scopesArray
        Entries       = $entriesArray
    }
    $manifestPath = Join-Path $dest 'manifest.json'
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

    # --- Script de reversion (here-string literal: nada se expande) ----------
    $restoreScript = @'
#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
    ZenOpti - Reversion de respaldo de registro.
    Reimporta todos los .reg de esta carpeta verificando su integridad SHA256.

    Nota: 'reg import' fusiona claves. Restaura los valores originales, pero no
    elimina valores creados despues del respaldo. Para una reversion completa
    use el Punto de Restauracion del Sistema (rstrui.exe).
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSCommandPath
$manifestPath = Join-Path $root 'manifest.json'

if (-not (Test-Path -LiteralPath $manifestPath)) { throw "No se encontro manifest.json en $root" }
$manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json

Write-Host "Respaldo del $($manifest.CreatedUtc) - equipo $($manifest.ComputerName)" -ForegroundColor Cyan
if ($manifest.ComputerName -ne $env:COMPUTERNAME) {
    Write-Warning "Este respaldo se genero en OTRO equipo ($($manifest.ComputerName)). Abortando por seguridad."
    return
}

$ok = 0; $fail = 0
foreach ($e in $manifest.Entries) {
    if ($e.Status -ne 'OK') { continue }
    $file = Join-Path $root $e.File
    if (-not (Test-Path -LiteralPath $file)) { Write-Warning "Falta $($e.File)"; $fail++; continue }

    $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    if ($hash -ne $e.Sha256) { Write-Warning "SHA256 no coincide en $($e.File). Omitido."; $fail++; continue }

    $null = & "$env:SystemRoot\System32\reg.exe" import $file 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  restaurado: $($e.Key)" -ForegroundColor Green; $ok++
    } else {
        Write-Warning "  fallo (codigo $LASTEXITCODE): $($e.Key)"; $fail++
    }
}

Write-Host ""
Write-Host "Claves restauradas: $ok   Fallos/omitidas: $fail" -ForegroundColor Cyan
Write-Host "Reinicie el equipo para aplicar los cambios." -ForegroundColor Yellow
'@
    $restorePath = Join-Path $dest 'Restore-ZenOptiBackup.ps1'
    Set-Content -LiteralPath $restorePath -Value $restoreScript -Encoding UTF8

    $okCount = @($entries | Where-Object Status -eq 'OK').Count
    Write-ZenLog "Respaldo finalizado: $okCount clave(s) exportada(s)." -Level OK

    # '@($entries | Where-Object ...)' es seguro: el @() se aplica a la salida de
    # un PIPELINE, que ya viene enumerada. Lo que rompe es '@($entries)' directo
    # sobre la List, asi que ahi se usa el array ya aplanado.
    $failedCount  = @($entries | Where-Object Status -eq 'Failed').Count
    $skippedCount = @($entries | Where-Object Status -eq 'NotFound').Count

    [pscustomobject]@{
        Success       = ($okCount -gt 0 -and $failedCount -eq 0)
        BackupPath    = $dest
        ManifestPath  = $manifestPath
        RestoreScript = $restorePath
        Exported      = $okCount
        Failed        = $failedCount
        Skipped       = $skippedCount
        Entries       = $entriesArray
    }
}

#endregion

#region --- Orquestador --------------------------------------------------------

<#
.SYNOPSIS
    Ejecuta la secuencia completa de seguridad antes de cualquier optimizacion.
.DESCRIPTION
    1. Verifica elevacion  2. Crea punto de restauracion  3. Exporta el registro.
    Devuelve un objeto con .SafeToProceed. Si es $false, el motor de
    optimizaciones DEBE abortar.
.PARAMETER AllowNoRestorePoint
    Permite continuar aunque el punto de restauracion falle. Uso bajo su
    propio riesgo (equipos con System Protection bloqueado por directiva).
.EXAMPLE
    $g = Invoke-ZenSafetyCheckpoint -Scope All
    if (-not $g.SafeToProceed) { return }
#>
function Invoke-ZenSafetyCheckpoint {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('Multimedia', 'Network', 'Graphics', 'Storage', 'Telemetry', 'All')]
        [string[]]$Scope = @('Multimedia', 'Network'),

        [switch]$AllowNoRestorePoint
    )

    Initialize-ZenLog | Out-Null
    Write-ZenLog '=== ZenOpti :: Modulo de Seguridad y Respaldo ===' -Level INFO

    $result = [pscustomobject]@{
        SafeToProceed = $false
        IsAdmin       = $false
        RestorePoint  = $null
        RegistryBackup= $null
        LogPath       = $script:ZenLogPath
    }

    # 1 -------------------------------------------------------------------
    $result.IsAdmin = Test-ZenAdministrator
    if (-not $result.IsAdmin) {
        Write-ZenLog 'Abortado: se requieren privilegios de Administrador.' -Level ERROR
        return $result
    }

    # 2 -------------------------------------------------------------------
    $result.RestorePoint = New-ZenRestorePoint
    if (-not $result.RestorePoint.Success -and -not $AllowNoRestorePoint) {
        Write-ZenLog 'Abortado: sin punto de restauracion no se aplica ninguna optimizacion. Use -AllowNoRestorePoint para forzar.' -Level ERROR
        return $result
    }

    # 3 -------------------------------------------------------------------
    $result.RegistryBackup = Backup-ZenRegistry -Scope $Scope
    if (-not $result.RegistryBackup -or $result.RegistryBackup.Exported -eq 0) {
        Write-ZenLog 'Abortado: no se pudo respaldar ninguna clave de registro.' -Level ERROR
        return $result
    }

    # Persistir cambios colaterales de servicios junto al respaldo.
    if ($result.RestorePoint.ServicesChanged.Count) {
        $svcPath = Join-Path $result.RegistryBackup.BackupPath 'services-changed.json'
        $result.RestorePoint.ServicesChanged | ConvertTo-Json -Depth 4 |
            Set-Content -LiteralPath $svcPath -Encoding UTF8
    }

    $result.SafeToProceed = $true
    Write-ZenLog 'Sistema respaldado. Es seguro continuar con las optimizaciones.' -Level OK
    return $result
}

#endregion

Export-ModuleMember -Function @(
    'Test-ZenAdministrator'
    'Test-ZenRestoreCapability'
    'New-ZenRestorePoint'
    'Backup-ZenRegistry'
    'Invoke-ZenSafetyCheckpoint'
    'Write-ZenLog'
    'Initialize-ZenLog'
)
