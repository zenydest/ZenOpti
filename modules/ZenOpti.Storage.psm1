#Requires -Version 5.1
<#
    ZenOpti - Memoria Virtual y Almacenamiento
    ------------------------------------------
    1. Pagefile dimensionado por evidencia (commit charge + volcado), fijo
       (inicial = maximo) para evitar fragmentacion y crecimiento en caliente.
    2. TRIM (ReTrim) en SSD, sin desfragmentar nunca un SSD.

    POR QUE NO SE USA LA REGLA 1.5x / 3x RAM:
    Microsoft es explicito: "page file sizing is also unique to each system and
    can't be generalized". El dimensionado depende del tipo de volcado y del
    pico de commit charge, no de un multiplo de la RAM.
    Ademas, 3 x RAM no es un objetivo: es el TECHO de crecimiento de emergencia
    del pagefile gestionado por Windows, y el propio Windows lo limita a
    (tamano del volumen / 8). En un equipo de 32 GB, la regla vieja pediria
    96 GB de SSD para algo que en la practica usa entre 8 y 16 GB.
    Ref: https://learn.microsoft.com/troubleshoot/windows-client/performance/how-to-determine-the-appropriate-page-file-size-for-64-bit-versions-of-windows

    Lo que SI se conserva de la idea original: fijar inicial = maximo. Eso
    elimina la fragmentacion del pagefile y evita que Windows lo agrande en
    plena partida (el crecimiento es una rafaga de I/O que causa stutter).

    NOTA DE ENCODING: archivo en ASCII puro (ver ZenOpti.Safety.psm1).
#>

$ErrorActionPreference = 'Stop'

$script:MemMgmt      = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
$script:CrashControl = 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl'
$script:FileSystem   = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'
$script:DefragTask   = @{ TaskPath = '\Microsoft\Windows\Defrag\'; TaskName = 'ScheduledDefrag' }

$script:GB = 1073741824L
$script:MB = 1048576L

function Write-ZenStoreLog {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO')
    if (Get-Command -Name 'Write-ZenLog' -ErrorAction SilentlyContinue) {
        Write-ZenLog -Message $Message -Level $Level
    } else {
        $color = @{ INFO = 'Gray'; OK = 'Green'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
        Write-Host ('[{0,-5}] {1}' -f $Level, $Message) -ForegroundColor $color
    }
}

function Format-ZenSize {
    param([double]$Bytes)
    if ($Bytes -ge $script:GB) { return ('{0:N1} GB' -f ($Bytes / $script:GB)) }
    return ('{0:N0} MB' -f ($Bytes / $script:MB))
}

#region --- 1. Pagefile: diagnostico y calculo --------------------------------

<#
.SYNOPSIS
    Calcula el tamano recomendado del pagefile a partir de datos reales del equipo.
.DESCRIPTION
    Toma el maximo de cuatro requisitos y lo acota entre un piso y un techo:

      A. Commit charge   : CommitLimit debe superar el pico de commit en 10%
                           (recomendacion explicita de Microsoft).
      B. Derrame historico: PeakUsage del pagefile x 1.5. Es la evidencia mas
                           directa de cuanto llego a necesitar este equipo.
      C. Volcado de fallo : segun CrashDumpEnabled. Complete exige RAM + 257 MB.
      D. Piso            : RAM/8 (la misma logica del minimo que usa Windows),
                           topeado en 32 GB.

      Techo: min(3 x RAM, volumen/8, espacio libre - 15 GB de reserva).

    LIMITACION HONESTA: Windows no expone un contador de "pico historico de
    commit charge". Se usa el commit actual mas el PeakUsage del pagefile como
    aproximacion. Para un numero fiable, ejecutar esta funcion DESPUES de una
    sesion pesada (juego, compilacion, edicion de video), no en un arranque
    limpio. El parametro -SampleMinutes permite muestrear en vivo.
.PARAMETER SampleMinutes
    Muestrea el commit charge durante N minutos y usa el pico observado.
.EXAMPLE
    Get-ZenPagefileRecommendation | Format-List
#>
function Get-ZenPagefileRecommendation {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$DriveLetter = $env:SystemDrive.TrimEnd(':'),
        [ValidateRange(0, 120)][int]$SampleMinutes = 0
    )

    $cs  = Get-CimInstance -ClassName Win32_ComputerSystem
    $ram = [int64]$cs.TotalPhysicalMemory

    # Clases Win32_PerfRawData_* en vez de Get-Counter: los nombres de contador
    # estan LOCALIZADOS ('\Memoria\Bytes confirmados' en Windows en espanol) y
    # romperian el script; los nombres de clase WMI no se traducen.
    $perf = Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Memory
    $committed   = [int64]$perf.CommittedBytes
    $commitLimit = [int64]$perf.CommitLimit

    if ($SampleMinutes -gt 0) {
        Write-ZenStoreLog "Muestreando commit charge durante $SampleMinutes minuto(s)..." -Level INFO
        $deadline = (Get-Date).AddMinutes($SampleMinutes)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 5
            $c = [int64](Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Memory).CommittedBytes
            if ($c -gt $committed) { $committed = $c }
        }
        Write-ZenStoreLog ("Pico de commit observado: {0}" -f (Format-ZenSize $committed)) -Level OK
    }

    # Derrame historico real al pagefile.
    $peakPagefile = 0L
    foreach ($u in @(Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction SilentlyContinue)) {
        $peakPagefile += ([int64]$u.PeakUsage * $script:MB)
    }

    # Requisito de volcado de fallo.
    $dumpEnabled = 3
    if (Test-Path -LiteralPath $script:CrashControl) {
        $v = (Get-ItemProperty -LiteralPath $script:CrashControl -Name 'CrashDumpEnabled' -ErrorAction SilentlyContinue).CrashDumpEnabled
        if ($null -ne $v) {
            $tmp = 0L
            if ([int64]::TryParse("$v", [ref]$tmp)) { $dumpEnabled = [int]$tmp }
        }
    }
    $dumpName = switch ($dumpEnabled) {
        0 { 'Ninguno' }
        1 { 'Completo (Complete memory dump)' }
        2 { 'Kernel' }
        3 { 'Pequeno (minidump)' }
        7 { 'Automatico' }
        default { "Desconocido ($dumpEnabled)" }
    }
    # OJO: [Math]::Min/Max no resuelve sobrecarga si se mezcla double con int64
    # ("Cannot find an overload"). Se castea cada argumento a [int64] o [double]
    # de forma explicita en todos los casos.
    #
    # Kernel/Automatico: MS solo dice "depends on kernel virtual memory usage",
    # sin formula. RAM/4 topeado en 8 GB es una heuristica conservadora propia,
    # no un valor documentado.
    $dumpNeed = switch ($dumpEnabled) {
        0 { 0L }
        1 { [int64]($ram + (257L * $script:MB)) }   # RAM + 257 MB, documentado
        2 { [int64][Math]::Min([int64]($ram / 4), [int64](8L * $script:GB)) }
        3 { [int64](1L * $script:MB) }
        7 { [int64][Math]::Min([int64]($ram / 4), [int64](8L * $script:GB)) }
        default { 0L }
    }

    # --- Los cuatro requisitos ---------------------------------------------
    $needCommit = [int64][Math]::Max([double]0, ([double]$committed * 1.10) - [double]$ram)
    $needSpill  = [int64]([double]$peakPagefile * 1.5)
    $floor      = [int64][Math]::Min([int64]($ram / 8), [int64](32L * $script:GB))

    $recommended = @($needCommit, $needSpill, $dumpNeed, $floor) |
                   Measure-Object -Maximum | Select-Object -ExpandProperty Maximum
    $recommended = [int64]$recommended

    # --- Techo: guardas de disco -------------------------------------------
    $vol = Get-Volume -DriveLetter $DriveLetter -ErrorAction Stop
    $volumeCap = [int64]($vol.Size / 8)                       # el propio limite de Windows
    $freeCap   = [int64]($vol.SizeRemaining - (15L * $script:GB))
    $ramCap    = [int64]($ram * 3)

    $ceiling = @($volumeCap, $freeCap, $ramCap) | Measure-Object -Minimum | Select-Object -ExpandProperty Minimum
    $ceiling = [int64]$ceiling

    $capped = $false
    if ($recommended -gt $ceiling) { $recommended = $ceiling; $capped = $true }
    if ($recommended -lt (1L * $script:GB)) { $recommended = 1L * $script:GB }

    # Redondeo hacia arriba al GB.
    $recommended = [int64]([Math]::Ceiling($recommended / [double]$script:GB) * $script:GB)

    # Comparacion con la regla obsoleta, solo informativa.
    $legacyInitial = [int64]($ram * 1.5)
    $legacyMax     = [int64]($ram * 3)

    # Fijar el pagefile elimina la capacidad de Windows de agrandarlo bajo
    # presion (hasta 3xRAM). Si el commit charge ya esta alto respecto de la RAM,
    # ese colchon importaba, y quitarlo puede producir justo el error de
    # "insufficient memory" que se buscaba evitar. Se avisa explicitamente.
    $commitRatio = 0.0
    if ($ram -gt 0) { $commitRatio = [Math]::Round(($committed / [double]$ram), 2) }

    $aviso = $null
    if ($commitRatio -ge 0.70) {
        $aviso = ("El commit charge esta al {0:P0} de la RAM. Al fijar el pagefile se pierde el crecimiento automatico que Windows usaba como colchon. " +
                  "Si trabajas con cargas pesadas, valida con -SampleMinutes 30 durante uso real o fija un tamano mayor a mano.") -f $commitRatio
    }

    [pscustomobject]@{
        DriveLetter        = $DriveLetter
        TotalRam           = $ram
        TotalRamText       = (Format-ZenSize $ram)
        CommittedNow       = $committed
        CommittedNowText   = (Format-ZenSize $committed)
        CommitLimit        = $commitLimit
        CommitRatio        = $commitRatio
        Warning            = $aviso
        PeakPagefileUsage  = $peakPagefile
        PeakPagefileText   = (Format-ZenSize $peakPagefile)
        DumpSetting        = $dumpName
        VolumeFree         = [int64]$vol.SizeRemaining
        VolumeFreeText     = (Format-ZenSize $vol.SizeRemaining)
        NeedForCommit      = $needCommit
        NeedForSpill       = $needSpill
        NeedForDump        = $dumpNeed
        Floor              = $floor
        Ceiling            = $ceiling
        WasCappedByDisk    = $capped
        RecommendedBytes   = $recommended
        RecommendedMB      = [int]($recommended / $script:MB)
        RecommendedText    = (Format-ZenSize $recommended)
        LegacyRuleInitial  = (Format-ZenSize $legacyInitial)
        LegacyRuleMaximum  = (Format-ZenSize $legacyMax)
    }
}

<#
.SYNOPSIS
    Muestra por consola el razonamiento del calculo del pagefile.
#>
function Show-ZenPagefilePlan {
    [CmdletBinding()]
    param($Recommendation)

    $r = if ($Recommendation) { $Recommendation } else { Get-ZenPagefileRecommendation }

    Write-Host ''
    Write-Host '  PAGEFILE - datos del equipo' -ForegroundColor Cyan
    Write-Host ('   RAM instalada          : {0}' -f $r.TotalRamText)
    Write-Host ('   Commit charge actual   : {0} ({1:P0} de la RAM)' -f $r.CommittedNowText, $r.CommitRatio)
    Write-Host ('   Pico de uso historico  : {0}' -f $r.PeakPagefileText)
    Write-Host ('   Tipo de volcado        : {0}' -f $r.DumpSetting)
    Write-Host ('   Libre en {0}:            {1}' -f $r.DriveLetter, $r.VolumeFreeText)
    Write-Host ''
    Write-Host '  Requisitos evaluados (se toma el mayor)' -ForegroundColor Cyan
    Write-Host ('   A. Commit + 10%        : {0}' -f (Format-ZenSize $r.NeedForCommit))
    Write-Host ('   B. Derrame x1.5        : {0}' -f (Format-ZenSize $r.NeedForSpill))
    Write-Host ('   C. Volcado de fallo    : {0}' -f (Format-ZenSize $r.NeedForDump))
    Write-Host ('   D. Piso (RAM/8)        : {0}' -f (Format-ZenSize $r.Floor))
    Write-Host ('   Techo (disco/3xRAM)    : {0}' -f (Format-ZenSize $r.Ceiling))
    Write-Host ''
    Write-Host ('   >> RECOMENDADO: {0} fijo (inicial = maximo)' -f $r.RecommendedText) -ForegroundColor Green
    if ($r.WasCappedByDisk) {
        Write-Host '      (recortado por espacio en disco)' -ForegroundColor Yellow
    }
    if ($r.Warning) {
        Write-Host ''
        Write-Host '   ATENCION' -ForegroundColor Yellow
        foreach ($linea in ($r.Warning -split '(?<=\.) ')) {
            if ($linea.Trim()) { Write-Host ("     {0}" -f $linea.Trim()) -ForegroundColor Yellow }
        }
    }
    Write-Host ('   Regla obsoleta 1.5x/3x habria pedido: {0} / {1}' -f $r.LegacyRuleInitial, $r.LegacyRuleMaximum) -ForegroundColor DarkGray
    Write-Host ''
}

<#
.SYNOPSIS
    Fija el pagefile en un tamano estatico (inicial = maximo).
.DESCRIPTION
    Escribe PagingFiles (REG_MULTI_SZ) en Memory Management y desactiva la
    gestion automatica. Ambos cambios quedan en el ledger, asi que -Undo
    devuelve el equipo a su estado exacto anterior.

    Formato de PagingFiles: "C:\pagefile.sys <inicial> <maximo>" en MB.
    Requiere REINICIO para tomar efecto.
.PARAMETER SizeMB
    Tamano explicito. Si se omite, usa Get-ZenPagefileRecommendation.
.EXAMPLE
    Set-ZenPagefile -ChangeSet $cs
#>
function Set-ZenPagefile {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [string]$DriveLetter = $env:SystemDrive.TrimEnd(':'),
        [int]$SizeMB,
        $Recommendation
    )

    $r = $null
    if (-not $SizeMB) {
        $r = if ($Recommendation) { $Recommendation } else { Get-ZenPagefileRecommendation -DriveLetter $DriveLetter }
        $SizeMB = $r.RecommendedMB
    }

    if ($SizeMB -lt 512) {
        Write-ZenStoreLog "Tamano calculado sospechosamente bajo ($SizeMB MB). Se aborta por seguridad." -Level ERROR
        return $false
    }

    # --- Guarda de espacio libre real --------------------------------------
    $vol = Get-Volume -DriveLetter $DriveLetter -ErrorAction Stop
    $currentPfBytes = 0L
    foreach ($u in @(Get-CimInstance -ClassName Win32_PageFileUsage -ErrorAction SilentlyContinue)) {
        if ($u.Name -like "$DriveLetter`:*") { $currentPfBytes += ([int64]$u.AllocatedBaseSize * $script:MB) }
    }
    $needed = ([int64]$SizeMB * $script:MB) - $currentPfBytes
    if ($needed -gt ($vol.SizeRemaining - (5L * $script:GB))) {
        Write-ZenStoreLog ("No hay espacio suficiente en {0}: hacen falta {1} adicionales y solo quedan {2}." -f `
            $DriveLetter, (Format-ZenSize $needed), (Format-ZenSize $vol.SizeRemaining)) -Level ERROR
        return $false
    }

    $pagefilePath = "$DriveLetter`:\pagefile.sys"
    $newEntry     = "$pagefilePath $SizeMB $SizeMB"

    # --- Estado previo de la gestion automatica ----------------------------
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    $wasAutomatic = [bool]$cs.AutomaticManagedPagefile

    if ($wasAutomatic) {
        if ($PSCmdlet.ShouldProcess('Win32_ComputerSystem', 'Desactivar gestion automatica del pagefile')) {
            Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $false } -ErrorAction Stop
            Register-ZenChange -ChangeSet $ChangeSet -Kind 'PagefileAuto' -Target 'Win32_ComputerSystem' `
                -Name 'AutomaticManagedPagefile' -PreviousValue $true -NewValue $false `
                -Reason 'Necesario para fijar un tamano estatico'
            Write-ZenStoreLog 'Gestion automatica del pagefile desactivada.' -Level OK
        }
    }

    # --- PagingFiles (REG_MULTI_SZ), ledgeado ------------------------------
    # Se conservan las entradas de OTRAS unidades y se reemplaza solo la de esta.
    $existing = @()
    if (Test-Path -LiteralPath $script:MemMgmt) {
        $existing = @((Get-ItemProperty -LiteralPath $script:MemMgmt -Name 'PagingFiles' -ErrorAction SilentlyContinue).PagingFiles)
    }
    $others = @($existing | Where-Object { $_ -and ($_ -notlike "$pagefilePath*") })
    $newValue = @($newEntry) + $others

    Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:MemMgmt -Name 'PagingFiles' `
        -Value $newValue -Type MultiString `
        -Reason "Pagefile fijo de $SizeMB MB (inicial = maximo, sin fragmentacion ni crecimiento en caliente)"

    Write-ZenStoreLog ("Pagefile fijado en {0} MB en {1}. REQUIERE REINICIO." -f $SizeMB, $pagefilePath) -Level OK
    return $true
}

#endregion

#region --- 2. TRIM en SSD -----------------------------------------------------

<#
.SYNOPSIS
    Enumera volumenes y clasifica su disco fisico como SSD o HDD.
.DESCRIPTION
    Deteccion robusta: MediaType='SSD' es lo ideal, pero muchos NVMe reportan
    'Unspecified'. En ese caso se usa BusType='NVMe' o SpindleSpeed=0, que solo
    puede darse en un medio sin platos.
    Se excluyen unidades removibles, de red y sistemas de archivos que no
    soportan TRIM.
#>
function Get-ZenStorageVolume {
    [CmdletBinding()]
    param()

    $result = New-Object System.Collections.Generic.List[object]

    foreach ($vol in Get-Volume -ErrorAction SilentlyContinue) {
        if (-not $vol.DriveLetter) { continue }
        if ($vol.DriveType -ne 'Fixed') { continue }
        if ($vol.FileSystemType -notin @('NTFS', 'ReFS')) { continue }

        $mediaType   = 'Unknown'
        $busType     = 'Unknown'
        $friendly    = 'Desconocido'
        $isSsd       = $false

        $pd = $null
        try {
            $part = Get-Partition -DriveLetter $vol.DriveLetter -ErrorAction Stop
            $pd   = Get-PhysicalDisk -ErrorAction Stop |
                    Where-Object { "$($_.DeviceId)" -eq "$($part.DiskNumber)" } |
                    Select-Object -First 1
        } catch {
            Write-ZenStoreLog "No se pudo identificar el disco de $($vol.DriveLetter): $($_.Exception.Message)" -Level WARN
        }

        if ($pd) {
            $mediaType = [string]$pd.MediaType
            $busType   = [string]$pd.BusType
            $friendly  = [string]$pd.FriendlyName

            # SpindleSpeed NO siempre es numerico: muchos discos devuelven la
            # cadena 'Unknown', y algunos 4294967295. Castear con [int] directo
            # lanza, y si esa excepcion se atrapa junto a la identificacion del
            # disco, un SSD SATA que reporte MediaType='Unspecified' termina
            # clasificado como HDD y se le saltea el TRIM. Se parsea con
            # TryParse sobre Int64 y solo un 0 real cuenta como sin platos.
            $spindle = -1L
            $parsed  = 0L
            if ([int64]::TryParse("$($pd.SpindleSpeed)", [ref]$parsed)) { $spindle = $parsed }

            $isSsd = ($mediaType -eq 'SSD') -or
                     ($busType -eq 'NVMe') -or
                     ($spindle -eq 0 -and $mediaType -ne 'HDD')
        }

        $result.Add([pscustomobject]@{
            DriveLetter  = $vol.DriveLetter
            Label        = $vol.FileSystemLabel
            FileSystem   = $vol.FileSystemType
            SizeText     = (Format-ZenSize $vol.Size)
            FreeText     = (Format-ZenSize $vol.SizeRemaining)
            MediaType    = $mediaType
            BusType      = $busType
            Model        = $friendly
            IsSSD        = $isSsd
        })
    }

    $result
}

<#
.SYNOPSIS
    Verifica (y corrige) la configuracion de TRIM del sistema.
.DESCRIPTION
    - DisableDeleteNotify debe ser 0 para que Windows emita TRIM. Se corrige por
      registro (queda en el ledger) y se aplica en caliente con fsutil.
    - La tarea programada '\Microsoft\Windows\Defrag\ScheduledDefrag' es la que
      ejecuta el TRIM semanal en SSD. Mucha guia de "optimizacion" la desactiva
      creyendo que desfragmenta el SSD: es falso, y desactivarla degrada el SSD
      con el tiempo. Si esta deshabilitada, se reactiva.
#>
function Repair-ZenTrimConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)]$ChangeSet)

    $changed = 0

    # --- DisableDeleteNotify ------------------------------------------------
    $current = $null
    if (Test-Path -LiteralPath $script:FileSystem) {
        $current = (Get-ItemProperty -LiteralPath $script:FileSystem -Name 'DisableDeleteNotify' -ErrorAction SilentlyContinue).DisableDeleteNotify
    }

    # Mismo criterio que en ZenOpti.Audit: NO castear con [int] un valor de
    # registro que no controlamos. Un DWORD grande desborda Int32 y lanza.
    $currentNum = $null
    if ($null -ne $current) {
        $tmp = 0L
        if ([int64]::TryParse("$current", [ref]$tmp)) { $currentNum = $tmp }
    }

    if ($null -ne $currentNum -and $currentNum -ne 0) {
        Write-ZenStoreLog "TRIM estaba DESACTIVADO (DisableDeleteNotify=$current). Activando..." -Level WARN
        Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:FileSystem `
            -Name 'DisableDeleteNotify' -Value 0 -Type DWord `
            -Reason 'Habilita las notificaciones TRIM del sistema de archivos'
        try {
            & "$env:SystemRoot\System32\fsutil.exe" behavior set DisableDeleteNotify 0 | Out-Null
            Write-ZenStoreLog 'TRIM activado en caliente via fsutil.' -Level OK
        } catch {
            Write-ZenStoreLog 'Registro actualizado; requiere reinicio para aplicar.' -Level WARN
        }
        $changed++
    } else {
        Write-ZenStoreLog 'TRIM ya esta habilitado (DisableDeleteNotify=0).' -Level OK
    }

    # --- Tarea programada de optimizacion -----------------------------------
    try {
        $task = Get-ScheduledTask -TaskPath $script:DefragTask.TaskPath -TaskName $script:DefragTask.TaskName -ErrorAction Stop
        if ($task.State -eq 'Disabled') {
            Write-ZenStoreLog "La tarea 'ScheduledDefrag' estaba DESHABILITADA. Es la que corre TRIM semanal en SSD." -Level WARN
            if ($PSCmdlet.ShouldProcess('ScheduledDefrag', 'Habilitar tarea programada')) {
                Enable-ScheduledTask -TaskPath $script:DefragTask.TaskPath -TaskName $script:DefragTask.TaskName | Out-Null
                Register-ZenChange -ChangeSet $ChangeSet -Kind 'ScheduledTask' `
                    -Target ("{0}|{1}" -f $script:DefragTask.TaskPath, $script:DefragTask.TaskName) `
                    -Name 'ScheduledDefrag' -PreviousValue 'Disabled' -NewValue 'Ready' `
                    -Reason 'Ejecuta el TRIM semanal; desactivarla degrada el SSD con el tiempo'
                Write-ZenStoreLog "Tarea 'ScheduledDefrag' reactivada." -Level OK
                $changed++
            }
        } else {
            Write-ZenStoreLog "Tarea 'ScheduledDefrag' activa ($($task.State)). Correcto." -Level OK
        }
    } catch {
        Write-ZenStoreLog "No se pudo consultar la tarea ScheduledDefrag: $($_.Exception.Message)" -Level WARN
    }

    return $changed
}

<#
.SYNOPSIS
    Ejecuta TRIM (ReTrim) sobre los SSD detectados.
.DESCRIPTION
    Usa Optimize-Volume -ReTrim, que emite los comandos TRIM al SSD y NO
    desfragmenta. Los HDD se omiten deliberadamente: desfragmentar no es tarea
    de este modulo y hacerlo sobre un SSD reduce su vida util sin ganancia.

    ALCANCE REALISTA: esto es MANTENIMIENTO, no un tweak. Windows ya corre TRIM
    semanalmente por tarea programada. Un ReTrim manual sirve despues de borrar
    muchos datos o si la tarea estuvo deshabilitada; no acelera un equipo sano.
.PARAMETER SystemDriveOnly
    Solo procesa la unidad del sistema.
#>
function Invoke-ZenTrim {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$SystemDriveOnly,
        [string[]]$DriveLetter
    )

    $volumes = @(Get-ZenStorageVolume)
    $sysLetter = $env:SystemDrive.TrimEnd(':')

    $targets = $volumes | Where-Object { $_.IsSSD }
    if ($SystemDriveOnly) { $targets = $targets | Where-Object { $_.DriveLetter -eq $sysLetter } }
    if ($DriveLetter)     { $targets = $targets | Where-Object { $DriveLetter -contains $_.DriveLetter } }
    $targets = @($targets)

    foreach ($hdd in ($volumes | Where-Object { -not $_.IsSSD })) {
        Write-ZenStoreLog ("{0}: se omite, no es SSD ({1} / {2})." -f $hdd.DriveLetter, $hdd.MediaType, $hdd.Model) -Level INFO
    }

    if (-not $targets.Count) {
        Write-ZenStoreLog 'No se detectaron SSD elegibles para TRIM.' -Level WARN
        return @()
    }

    $results = New-Object System.Collections.Generic.List[object]

    foreach ($t in $targets) {
        if (-not $PSCmdlet.ShouldProcess("$($t.DriveLetter):", 'Ejecutar TRIM (ReTrim)')) { continue }

        Write-ZenStoreLog ("TRIM en {0}: [{1}] {2} ({3} libre de {4})" -f `
            $t.DriveLetter, $t.BusType, $t.Model, $t.FreeText, $t.SizeText) -Level INFO

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $ok = $true
        $err = $null
        try {
            Optimize-Volume -DriveLetter $t.DriveLetter -ReTrim -ErrorAction Stop
        } catch {
            $ok = $false
            $err = $_.Exception.Message
            Write-ZenStoreLog "Fallo el TRIM en $($t.DriveLetter): $err" -Level ERROR
        }
        $sw.Stop()

        if ($ok) {
            Write-ZenStoreLog ("TRIM completado en {0}: en {1:N1} s." -f $t.DriveLetter, $sw.Elapsed.TotalSeconds) -Level OK
        }

        $results.Add([pscustomobject]@{
            DriveLetter = $t.DriveLetter
            Model       = $t.Model
            BusType     = $t.BusType
            Success     = $ok
            Seconds     = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
            Error       = $err
        })
    }

    $results
}

#endregion

#region --- Orquestador --------------------------------------------------------

<#
.SYNOPSIS
    Aplica el modulo completo de memoria virtual y almacenamiento.
.PARAMETER PlanOnly
    Muestra el calculo del pagefile sin aplicarlo ni tocar el disco.
.EXAMPLE
    Invoke-ZenStorageOptimization -PlanOnly
#>
function Invoke-ZenStorageOptimization {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$PlanOnly,
        [switch]$SkipPagefile,
        [switch]$SkipTrim,
        [switch]$SystemDriveOnly,
        [int]$PagefileSizeMB,
        [ValidateRange(0, 120)][int]$SampleMinutes = 0
    )

    Write-ZenStoreLog '=== ZenOpti :: Memoria virtual y almacenamiento ===' -Level INFO

    $rec = Get-ZenPagefileRecommendation -SampleMinutes $SampleMinutes
    Show-ZenPagefilePlan -Recommendation $rec

    if ($PlanOnly) {
        return [pscustomobject]@{
            Success = $true; PlanOnly = $true
            Recommendation = $rec; LedgerPath = $null; TrimResults = @()
        }
    }

    $cs = New-ZenChangeSet -Name 'Storage'
    $pagefileSet = $false
    $trimResults = @()

    if (-not $SkipPagefile) {
        $pfParams = @{ ChangeSet = $cs; Recommendation = $rec }
        if ($PagefileSizeMB) { $pfParams.SizeMB = $PagefileSizeMB }
        $pagefileSet = Set-ZenPagefile @pfParams
    }

    if (-not $SkipTrim) {
        Repair-ZenTrimConfiguration -ChangeSet $cs | Out-Null
        $trimResults = @(Invoke-ZenTrim -SystemDriveOnly:$SystemDriveOnly)
    }

    $ledgerPath = $null
    if ($cs.Entries.Count -gt 0) {
        $ledgerPath = Save-ZenChangeSet -ChangeSet $cs
    } else {
        Write-ZenStoreLog 'No se registro ningun cambio persistente.' -Level OK
    }

    [pscustomobject]@{
        Success        = $true
        PlanOnly       = $false
        Recommendation = $rec
        PagefileSet    = $pagefileSet
        TrimResults    = $trimResults
        Changes        = $cs.Entries.Count
        LedgerPath     = $ledgerPath
        NeedsReboot    = $pagefileSet
    }
}

#endregion

Export-ModuleMember -Function @(
    'Get-ZenPagefileRecommendation'
    'Show-ZenPagefilePlan'
    'Set-ZenPagefile'
    'Get-ZenStorageVolume'
    'Repair-ZenTrimConfiguration'
    'Invoke-ZenTrim'
    'Invoke-ZenStorageOptimization'
)
