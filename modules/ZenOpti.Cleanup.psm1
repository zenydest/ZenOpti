#Requires -Version 5.1
<#
    ZenOpti - Limpieza de disco
    ---------------------------
    ADVERTENCIA DE ARQUITECTURA: este es el UNICO modulo donde el ledger no
    puede salvarte del todo. Un valor de registro se restaura; un archivo
    borrado no vuelve. El punto de restauracion tampoco cubre archivos de
    usuario.

    Por eso aca el orden es al reves que en el resto de ZenOpti:
      1. SIEMPRE se reporta primero (que, cuanto, y con que riesgo).
      2. Lo chico y dudoso va a CUARENTENA, que el ledger si puede revertir.
      3. Lo grande y demostrablemente regenerable se borra directo, porque
         moverlo exigiria tanto espacio libre como el que se quiere liberar.

    QUE NO HACE ESTE MODULO Y POR QUE:
      - NO borra C:\Windows\Prefetch. Es un clasico de las guias de
        optimizacion y es contraproducente: Prefetch es lo que acelera el
        arranque y la apertura de aplicaciones, Windows lo administra solo, y
        borrarlo deja el equipo mas lento hasta que se reconstruye.
      - NO "limpia el registro". Sin beneficio medible y con riesgo real.
      - NO toca Descargas. Son datos del usuario, no basura.
      - NO borra pagefile.sys ni hiberfil.sys a mano (para hibernacion se usa
        'powercfg -h off', que es lo soportado).

    Nota: Windows ya trae Storage Sense, que automatiza parte de esto.

    NOTA DE ENCODING: archivo en ASCII puro (ver ZenOpti.Safety.psm1).
#>

$ErrorActionPreference = 'Stop'

$script:ZenRoot       = Join-Path $env:ProgramData 'ZenOpti'
$script:QuarantineDir = Join-Path $script:ZenRoot 'Quarantine'

function Write-ZenCleanLog {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO')
    if (Get-Command -Name 'Write-ZenLog' -ErrorAction SilentlyContinue) {
        Write-ZenLog -Message $Message -Level $Level
    } else {
        $color = @{ INFO = 'Gray'; OK = 'Green'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
        Write-Host ('[{0,-5}] {1}' -f $Level, $Message) -ForegroundColor $color
    }
}

function Format-ZenBytes {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    return ('{0:N0} KB' -f ($Bytes / 1KB))
}

#region --- Catalogo de categorias --------------------------------------------

<#
    Riesgo:
      Safe     - se regenera solo, sin perdida funcional
      Caution  - libera mucho pero saca capacidad de volver atras
      UserData - son datos tuyos; nunca por defecto

    Method:
      Files    - barrido de rutas
      Command  - ejecuta una herramienta (DISM, cmdlet), no se puede poner en cuarentena
#>
function Get-ZenCleanupCatalog {
    [CmdletBinding()]
    param()

    $local = $env:LOCALAPPDATA
    $win   = $env:SystemRoot

    @(
        [pscustomobject]@{
            Id = 'UserTemp'; Nombre = 'Temporales del usuario'
            Riesgo = 'Safe'; Method = 'Files'; Quarantine = $true; Default = $true
            MinAgeDays = 2
            Paths = @($env:TEMP)
            Detalle = 'Solo archivos sin modificar hace mas de 2 dias: borrar temporales recientes rompe instaladores en curso.'
        }
        [pscustomobject]@{
            Id = 'WindowsTemp'; Nombre = 'Temporales de Windows'
            Riesgo = 'Safe'; Method = 'Files'; Quarantine = $true; Default = $true
            MinAgeDays = 2
            Paths = @((Join-Path $win 'Temp'))
            Detalle = 'Mismo criterio de antiguedad. Los archivos en uso quedan bloqueados y se omiten.'
        }
        [pscustomobject]@{
            Id = 'ThumbCache'; Nombre = 'Cache de miniaturas e iconos'
            Riesgo = 'Safe'; Method = 'Files'; Quarantine = $true; Default = $true
            MinAgeDays = 0
            Paths = @((Join-Path $local 'Microsoft\Windows\Explorer'))
            Filter = 'thumbcache_*.db', 'iconcache_*.db'
            Detalle = 'Se reconstruye sola al navegar carpetas. Explorer puede tener alguna en uso.'
        }
        [pscustomobject]@{
            Id = 'CrashDumps'; Nombre = 'Volcados de fallo antiguos'
            Riesgo = 'Safe'; Method = 'Files'; Quarantine = $true; Default = $true
            MinAgeDays = 7
            Paths = @(
                (Join-Path $local 'CrashDumps')
                (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportArchive')
                (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportQueue')
            )
            Detalle = 'Solo de mas de 7 dias. Los recientes sirven para diagnosticar un BSOD, por eso dejamos WerSvc activo.'
        }
        [pscustomobject]@{
            Id = 'DeliveryOpt'; Nombre = 'Cache de Delivery Optimization'
            Riesgo = 'Safe'; Method = 'Command'; Quarantine = $false; Default = $true
            Detalle = 'Trozos de actualizaciones compartidos en red local. Se descargan de nuevo si hacen falta.'
        }
        [pscustomobject]@{
            Id = 'WuCache'; Nombre = 'Cache de Windows Update'
            Riesgo = 'Safe'; Method = 'Command'; Quarantine = $false; Default = $true
            Detalle = 'SoftwareDistribution\Download. Detiene wuauserv y BITS, limpia, y los vuelve a levantar.'
        }
        [pscustomobject]@{
            Id = 'ShaderCache'; Nombre = 'Cache de shaders (DirectX / NVIDIA)'
            Riesgo = 'Caution'; Method = 'Files'; Quarantine = $true; Default = $false
            MinAgeDays = 0
            Paths = @(
                (Join-Path $local 'D3DSCache')
                (Join-Path $local 'NVIDIA\DXCache')
                (Join-Path $local 'NVIDIA\GLCache')
                (Join-Path $local 'AMD\DxCache')
            )
            Detalle = 'Fuerza recompilar shaders: stutter temporal y despues normal. Sirve tras actualizar drivers, NO como limpieza de rutina.'
        }
        [pscustomobject]@{
            Id = 'ComponentCleanup'; Nombre = 'WinSxS: componentes reemplazados'
            Riesgo = 'Caution'; Method = 'Command'; Quarantine = $false; Default = $false
            Detalle = 'DISM /StartComponentCleanup. Suele liberar varios GB. Podes seguir desinstalando actualizaciones. Tarda entre 5 y 20 minutos.'
        }
        [pscustomobject]@{
            Id = 'ComponentResetBase'; Nombre = 'WinSxS con /ResetBase'
            Riesgo = 'Caution'; Method = 'Command'; Quarantine = $false; Default = $false
            Detalle = 'Libera mas que el anterior, pero DEJA DE PODER DESINSTALAR las actualizaciones ya instaladas. Irreversible.'
        }
        [pscustomobject]@{
            Id = 'WindowsOld'; Nombre = 'Windows.old'
            Riesgo = 'Caution'; Method = 'Command'; Quarantine = $false; Default = $false
            Detalle = 'De 10 a 30 GB. Es lo que permite volver a la version anterior de Windows. Windows lo borra solo a los 10 dias.'
        }
        [pscustomobject]@{
            Id = 'RecycleBin'; Nombre = 'Papelera de reciclaje'
            Riesgo = 'UserData'; Method = 'Command'; Quarantine = $false; Default = $false
            Detalle = 'Son archivos TUYOS que borraste pero todavia podes recuperar. Nunca se incluye por defecto.'
        }
    )
}

#endregion

#region --- Medicion (sin tocar nada) -----------------------------------------

function Get-ZenFolderStats {
    <#
    .SYNOPSIS
        Suma tamano y cantidad de archivos elegibles de una ruta.
    .DESCRIPTION
        Omite puntos de reanalisis (junctions y symlinks) A PROPOSITO: un
        recorrido recursivo que los siga puede salirse de la carpeta objetivo y
        borrar en otro lado. Es la diferencia entre limpiar %TEMP% y limpiar lo
        que %TEMP% apunte.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$MinAgeDays = 0,
        [string[]]$Filter
    )

    $stats = [pscustomobject]@{ Path = $Path; Bytes = 0L; Files = 0; Exists = $false }
    if (-not (Test-Path -LiteralPath $Path)) { return $stats }
    $stats.Exists = $true

    $limite = (Get-Date).AddDays(-$MinAgeDays)

    try {
        $items = Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue |
                 Where-Object {
                     -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                     ($MinAgeDays -le 0 -or $_.LastWriteTime -lt $limite)
                 }

        if ($Filter) {
            $items = $items | Where-Object {
                $nombre = $_.Name
                $coincide = $false
                foreach ($f in $Filter) { if ($nombre -like $f) { $coincide = $true; break } }
                $coincide
            }
        }

        foreach ($i in @($items)) {
            $stats.Bytes += [int64]$i.Length
            $stats.Files++
        }
    } catch { }

    return $stats
}

<#
.SYNOPSIS
    Reporta cuanto espacio libera cada categoria, SIN borrar nada.
.EXAMPLE
    Get-ZenCleanupReport | Format-Table
#>
function Get-ZenCleanupReport {
    [CmdletBinding()]
    param([string[]]$Id)

    $catalogo = Get-ZenCleanupCatalog
    if ($Id) { $catalogo = $catalogo | Where-Object { $Id -contains $_.Id } }

    $filas = New-Object System.Collections.Generic.List[object]

    foreach ($c in $catalogo) {
        $bytes = 0L
        $files = 0
        $nota  = ''

        if ($c.Method -eq 'Files') {
            foreach ($p in $c.Paths) {
                $s = Get-ZenFolderStats -Path $p -MinAgeDays $c.MinAgeDays -Filter $c.Filter
                $bytes += $s.Bytes
                $files += $s.Files
            }
        }
        else {
            # Las categorias de comando no se pueden medir sin ejecutarlas,
            # salvo Windows.old, que es una carpeta concreta.
            switch ($c.Id) {
                'WindowsOld' {
                    $wo = Join-Path $env:SystemDrive 'Windows.old'
                    if (Test-Path -LiteralPath $wo) {
                        $s = Get-ZenFolderStats -Path $wo
                        $bytes = $s.Bytes; $files = $s.Files
                    } else { $nota = 'no existe' }
                }
                'WuCache' {
                    $sd = Join-Path $env:SystemRoot 'SoftwareDistribution\Download'
                    $s = Get-ZenFolderStats -Path $sd
                    $bytes = $s.Bytes; $files = $s.Files
                }
                default { $nota = 'se mide al ejecutar' }
            }
        }

        $filas.Add([pscustomobject]@{
            Id       = $c.Id
            Categoria= $c.Nombre
            Riesgo   = $c.Riesgo
            PorDefecto = $c.Default
            Archivos = $files
            Espacio  = $(if ($bytes -gt 0) { Format-ZenBytes $bytes } elseif ($nota) { $nota } else { '-' })
            Bytes    = $bytes
            Detalle  = $c.Detalle
        })
    }

    $filas.ToArray()
}

#endregion

#region --- Ejecucion ----------------------------------------------------------

function Invoke-ZenFileSweep {
    <#
    .SYNOPSIS
        Mueve a cuarentena o elimina los archivos elegibles de una categoria.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$Category,
        [Parameter(Mandatory)][string]$QuarantineRoot,
        [bool]$UseQuarantine = $true
    )

    $movidos   = New-Object System.Collections.Generic.List[object]
    $bytes     = 0L
    $borrados  = 0
    $bloqueados= 0

    $limite = (Get-Date).AddDays(-$Category.MinAgeDays)
    $destinoCat = Join-Path $QuarantineRoot $Category.Id

    foreach ($p in $Category.Paths) {
        if (-not (Test-Path -LiteralPath $p)) { continue }

        $items = Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction SilentlyContinue |
                 Where-Object {
                     -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                     ($Category.MinAgeDays -le 0 -or $_.LastWriteTime -lt $limite)
                 }

        if ($Category.Filter) {
            $items = $items | Where-Object {
                $nombre = $_.Name
                $coincide = $false
                foreach ($f in $Category.Filter) { if ($nombre -like $f) { $coincide = $true; break } }
                $coincide
            }
        }

        foreach ($i in @($items)) {
            if (-not $PSCmdlet.ShouldProcess($i.FullName, $(if ($UseQuarantine) { 'Mover a cuarentena' } else { 'Eliminar' }))) { continue }
            try {
                $len = [int64]$i.Length
                if ($UseQuarantine) {
                    # Se replica la estructura relativa para poder volver atras.
                    $rel = $i.FullName.Substring($p.Length).TrimStart('\')
                    $dst = Join-Path $destinoCat $rel
                    $dstDir = Split-Path -Parent $dst
                    if ($dstDir -and -not (Test-Path -LiteralPath $dstDir)) {
                        New-Item -Path $dstDir -ItemType Directory -Force | Out-Null
                    }
                    Move-Item -LiteralPath $i.FullName -Destination $dst -Force -ErrorAction Stop
                    $movidos.Add([pscustomobject]@{ Original = $i.FullName; Quarantined = $dst })
                } else {
                    Remove-Item -LiteralPath $i.FullName -Force -ErrorAction Stop
                }
                $bytes += $len
                $borrados++
            } catch {
                # Tipico: archivo en uso. No es un error del script.
                $bloqueados++
            }
        }
    }

    [pscustomobject]@{
        Procesados = $borrados
        Bloqueados = $bloqueados
        Bytes      = $bytes
        Movidos    = $movidos.ToArray()
        Quarantined= $UseQuarantine
        Folder     = $destinoCat
    }
}

function Invoke-ZenCommandCleanup {
    <#
    .SYNOPSIS
        Ejecuta las limpiezas que son comandos y no barridos de archivos.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)]$Category)

    $ok = $false
    $detalle = ''

    switch ($Category.Id) {

        'DeliveryOpt' {
            if (-not (Get-Command -Name 'Delete-DeliveryOptimizationCache' -ErrorAction SilentlyContinue)) {
                return [pscustomobject]@{ Success = $false; Detalle = 'El cmdlet no existe en esta version de Windows.' }
            }
            # El cmdlet habla por COM con DoSvc: si el servicio esta deshabilitado
            # lanza una COMException con un mensaje que no menciona a DoSvc. Se
            # verifica antes para poder decir de que se trata.
            $doSvc = Get-Service -Name 'DoSvc' -ErrorAction SilentlyContinue
            if (-not $doSvc) {
                return [pscustomobject]@{ Success = $false; Detalle = 'El servicio DoSvc no existe en este sistema.' }
            }
            $doMode = (Get-CimInstance -ClassName Win32_Service -Filter "Name='DoSvc'" -ErrorAction SilentlyContinue).StartMode
            if ($doMode -eq 'Disabled') {
                return [pscustomobject]@{
                    Success = $false
                    Detalle = 'DoSvc esta deshabilitado, asi que no hay cache que vaciar. Nada que hacer.'
                }
            }
            if ($PSCmdlet.ShouldProcess('Delivery Optimization', 'Vaciar cache')) {
                Delete-DeliveryOptimizationCache -Force -ErrorAction Stop
                $ok = $true; $detalle = 'Cache vaciada.'
            }
        }

        'WuCache' {
            if ($PSCmdlet.ShouldProcess('SoftwareDistribution\Download', 'Vaciar cache de Windows Update')) {
                $servicios = @('wuauserv', 'bits')
                $estados = @{}
                foreach ($s in $servicios) {
                    $svc = Get-Service -Name $s -ErrorAction SilentlyContinue
                    if ($svc) {
                        $estados[$s] = $svc.Status
                        if ($svc.Status -eq 'Running') { Stop-Service -Name $s -Force -ErrorAction SilentlyContinue }
                    }
                }
                try {
                    $dl = Join-Path $env:SystemRoot 'SoftwareDistribution\Download'
                    if (Test-Path -LiteralPath $dl) {
                        Get-ChildItem -LiteralPath $dl -Force -ErrorAction SilentlyContinue |
                            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
                    }
                    $ok = $true; $detalle = 'Cache de Windows Update vaciada.'
                } finally {
                    # Los servicios se relevantan SIEMPRE, aunque la limpieza falle.
                    foreach ($s in $servicios) {
                        if ($estados[$s] -eq 'Running') { Start-Service -Name $s -ErrorAction SilentlyContinue }
                    }
                }
            }
        }

        'ComponentCleanup' {
            if ($PSCmdlet.ShouldProcess('WinSxS', 'DISM /StartComponentCleanup')) {
                Write-ZenCleanLog 'DISM en curso. Puede tardar entre 5 y 20 minutos...' -Level INFO
                # Invoke-ZenNative evita que el stderr de DISM se convierta en
                # excepcion terminante con $ErrorActionPreference='Stop'.
                $d = Invoke-ZenNative -FilePath (Join-Path $env:SystemRoot 'System32\dism.exe') `
                        -Arguments @('/Online', '/Cleanup-Image', '/StartComponentCleanup')
                $ok = $d.Success
                $detalle = "DISM devolvio codigo $($d.ExitCode)."
            }
        }

        'ComponentResetBase' {
            if ($PSCmdlet.ShouldProcess('WinSxS', 'DISM /StartComponentCleanup /ResetBase')) {
                Write-ZenCleanLog 'DISM /ResetBase en curso. IRREVERSIBLE. Puede tardar 20 minutos...' -Level WARN
                $d = Invoke-ZenNative -FilePath (Join-Path $env:SystemRoot 'System32\dism.exe') `
                        -Arguments @('/Online', '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase')
                $ok = $d.Success
                $detalle = "DISM devolvio codigo $($d.ExitCode). Ya no se pueden desinstalar las actualizaciones previas."
            }
        }

        'WindowsOld' {
            $wo = Join-Path $env:SystemDrive 'Windows.old'
            if (-not (Test-Path -LiteralPath $wo)) {
                return [pscustomobject]@{ Success = $false; Detalle = 'Windows.old no existe.' }
            }
            if ($PSCmdlet.ShouldProcess($wo, 'Eliminar (se pierde el rollback de Windows)')) {
                # takeown/icacls: la carpeta pertenece a TrustedInstaller.
                $null = Invoke-ZenNative -FilePath (Join-Path $env:SystemRoot 'System32\takeown.exe') -Arguments @('/F', $wo, '/R', '/A', '/D', 'S')
                $null = Invoke-ZenNative -FilePath (Join-Path $env:SystemRoot 'System32\icacls.exe') -Arguments @($wo, '/grant', '*S-1-5-32-544:F', '/T', '/C')
                Remove-Item -LiteralPath $wo -Recurse -Force -ErrorAction SilentlyContinue
                $ok = -not (Test-Path -LiteralPath $wo)
                $detalle = $(if ($ok) { 'Windows.old eliminado.' } else { 'Quedaron archivos: puede requerir reinicio.' })
            }
        }

        'RecycleBin' {
            if ($PSCmdlet.ShouldProcess('Papelera de reciclaje', 'Vaciar')) {
                Clear-RecycleBin -Force -ErrorAction SilentlyContinue
                $ok = $true; $detalle = 'Papelera vaciada.'
            }
        }
    }

    [pscustomobject]@{ Success = $ok; Detalle = $detalle }
}

<#
.SYNOPSIS
    Ejecuta la limpieza de las categorias indicadas.
.DESCRIPTION
    Sin -Id aplica solo las categorias marcadas por defecto (todas 'Safe').
    Las de riesgo 'Caution' y 'UserData' exigen nombrarlas explicitamente.
.PARAMETER QuarantineMaxMB
    Tope absoluto por categoria para usar cuarentena. Ademas del tope, nunca se
    pone en cuarentena mas del 10% del espacio libre: mover archivos NO libera
    disco hasta que se purga, y llenar el disco "limpiandolo" seria absurdo.
.EXAMPLE
    Invoke-ZenCleanup -WhatIf
.EXAMPLE
    Invoke-ZenCleanup -Id UserTemp, WindowsTemp, ShaderCache
#>
function Invoke-ZenCleanup {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string[]]$Id,
        [int]$QuarantineMaxMB = 4096,
        [switch]$NoQuarantine
    )

    Test-ZenAdministrator -Enforce | Out-Null
    Write-ZenCleanLog '=== ZenOpti :: Limpieza de disco ===' -Level INFO

    $catalogo = Get-ZenCleanupCatalog
    $sel = if ($Id) { $catalogo | Where-Object { $Id -contains $_.Id } }
           else     { $catalogo | Where-Object { $_.Default } }
    $sel = @($sel)

    if (-not $sel.Count) {
        Write-ZenCleanLog 'No hay categorias seleccionadas.' -Level WARN
        return [pscustomobject]@{ Success = $false; FreedBytes = 0; LedgerPath = $null }
    }

    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $qRoot = Join-Path $script:QuarantineDir $stamp

    $cs = New-ZenChangeSet -Name 'Cleanup'
    $bytesBorrados    = 0L   # espacio liberado DE VERDAD
    $bytesCuarentena  = 0L   # movido: no libera hasta purgar
    $totalBloq        = 0
    $resultados = New-Object System.Collections.Generic.List[object]
    $manifiestoItems = New-Object System.Collections.Generic.List[object]

    # Espacio libre de la unidad de sistema, para no llenar el disco con la
    # propia cuarentena.
    $libre = 0L
    try {
        $libre = [int64](Get-Volume -DriveLetter ($env:SystemDrive.TrimEnd(':')) -ErrorAction Stop).SizeRemaining
    } catch { }
    $topeLibre = [int64]($libre * 0.10)

    foreach ($c in $sel) {
        Write-ZenCleanLog ("[{0}] {1}" -f $c.Riesgo, $c.Nombre) -Level INFO

        # Cada categoria en su propio try/catch: si una falla, las demas siguen.
        # Sin esto, un DoSvc deshabilitado abortaba la limpieza entera y las
        # categorias posteriores no llegaban a ejecutarse.
        try {
            if ($c.Method -eq 'Command') {
                $r = Invoke-ZenCommandCleanup -Category $c
                $resultados.Add([pscustomobject]@{ Id = $c.Id; Nombre = $c.Nombre; Bytes = 0; Detalle = $r.Detalle })
                if ($r.Detalle) { Write-ZenCleanLog ('  ' + $r.Detalle) -Level $(if ($r.Success) { 'OK' } else { 'WARN' }) }
                continue
            }

            # Decidir cuarentena vs borrado directo.
            $medido = 0L
            foreach ($p in $c.Paths) {
                $medido += (Get-ZenFolderStats -Path $p -MinAgeDays $c.MinAgeDays -Filter $c.Filter).Bytes
            }
            $tope  = [Math]::Min([int64]($QuarantineMaxMB * 1MB), $topeLibre)
            $usarQ = $c.Quarantine -and -not $NoQuarantine -and ($medido -le $tope)

            if ($c.Quarantine -and -not $usarQ -and -not $NoQuarantine) {
                Write-ZenCleanLog ("  {0} supera el tope de cuarentena ({1}): se elimina directo, NO reversible." -f `
                    (Format-ZenBytes $medido), (Format-ZenBytes $tope)) -Level WARN
            }

            $r = Invoke-ZenFileSweep -Category $c -QuarantineRoot $qRoot -UseQuarantine $usarQ
            $totalBloq += $r.Bloqueados
            if ($usarQ) { $bytesCuarentena += $r.Bytes } else { $bytesBorrados += $r.Bytes }

            foreach ($m in $r.Movidos) { $manifiestoItems.Add($m) }

            $destino = if ($usarQ) { 'a cuarentena' } else { 'eliminado' }
            $texto = ("{0} archivo(s) {1}, {2}{3}" -f $r.Procesados, $destino, (Format-ZenBytes $r.Bytes),
                        $(if ($r.Bloqueados) { ", $($r.Bloqueados) en uso omitido(s)" } else { '' }))

            $resultados.Add([pscustomobject]@{ Id = $c.Id; Nombre = $c.Nombre; Bytes = $r.Bytes; Detalle = $texto })
            Write-ZenCleanLog ('  ' + $texto) -Level OK
        }
        catch {
            Write-ZenCleanLog ("  Fallo la categoria '{0}': {1}" -f $c.Id, $_.Exception.Message) -Level ERROR
            Write-ZenCleanLog '  Se continua con las demas categorias.' -Level INFO
            $resultados.Add([pscustomobject]@{
                Id = $c.Id; Nombre = $c.Nombre; Bytes = 0
                Detalle = "FALLO: $($_.Exception.Message)"
            })
        }
    }

    # --- Manifiesto de cuarentena + entrada en el ledger --------------------
    $ledgerPath = $null
    if ($manifiestoItems.Count -gt 0) {
        if (-not (Test-Path -LiteralPath $qRoot)) { New-Item -Path $qRoot -ItemType Directory -Force | Out-Null }

        $items = @()
        foreach ($m in $manifiestoItems) { $items += $m }

        $manifiesto = [pscustomobject]@{
            CreatedUtc = (Get-Date).ToUniversalTime().ToString('o')
            Items      = $items
        }
        $mPath = Join-Path $qRoot 'quarantine-manifest.json'
        $manifiesto | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $mPath -Encoding UTF8

        Register-ZenChange -ChangeSet $cs -Kind 'FileQuarantine' -Target $qRoot `
            -Name 'Cleanup' -PreviousValue $items.Count -NewValue 0 `
            -Reason ("{0} archivo(s) en cuarentena, reversibles" -f $items.Count)

        $ledgerPath = Save-ZenChangeSet -ChangeSet $cs
        Write-ZenCleanLog ("Cuarentena: {0} archivo(s) en {1}" -f $items.Count, $qRoot) -Level OK
    }

    # Distincion IMPORTANTE: lo que se movio a cuarentena NO libero espacio
    # todavia. Sumarlo al total seria mentir sobre el resultado.
    Write-ZenCleanLog ("Espacio liberado: {0}" -f (Format-ZenBytes $bytesBorrados)) -Level OK
    if ($bytesCuarentena -gt 0) {
        Write-ZenCleanLog ("En cuarentena: {0} -- reversible, pero NO libera disco hasta purgarla." -f `
            (Format-ZenBytes $bytesCuarentena)) -Level WARN
    }
    if ($totalBloq -gt 0) {
        Write-ZenCleanLog ("{0} archivo(s) en uso omitidos. Es normal, no es un error." -f $totalBloq) -Level INFO
    }

    [pscustomobject]@{
        Success          = $true
        FreedBytes       = $bytesBorrados
        FreedText        = (Format-ZenBytes $bytesBorrados)
        QuarantinedBytes = $bytesCuarentena
        QuarantinedText  = (Format-ZenBytes $bytesCuarentena)
        PotentialBytes   = ($bytesBorrados + $bytesCuarentena)
        Blocked          = $totalBloq
        Results          = $resultados.ToArray()
        QuarantinePath   = $(if ($manifiestoItems.Count) { $qRoot } else { $null })
        LedgerPath       = $ledgerPath
    }
}

<#
.SYNOPSIS
    Elimina definitivamente las cuarentenas de mas de N dias.
.DESCRIPTION
    La cuarentena ocupa espacio. Esto la vacia cuando ya no tiene sentido
    conservarla. Al purgar, esos cambios dejan de ser reversibles.
#>
function Clear-ZenQuarantine {
    [CmdletBinding(SupportsShouldProcess)]
    param([ValidateRange(0, 365)][int]$OlderThanDays = 7)

    if (-not (Test-Path -LiteralPath $script:QuarantineDir)) {
        Write-ZenCleanLog 'No hay cuarentenas.' -Level INFO
        return
    }

    $limite = (Get-Date).AddDays(-$OlderThanDays)
    $liberado = 0L
    $purgadas = 0

    foreach ($d in (Get-ChildItem -LiteralPath $script:QuarantineDir -Directory -ErrorAction SilentlyContinue)) {
        if ($d.CreationTime -ge $limite) { continue }
        $s = Get-ZenFolderStats -Path $d.FullName
        if ($PSCmdlet.ShouldProcess($d.FullName, 'Purgar cuarentena (deja de ser reversible)')) {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
            $liberado += $s.Bytes
            $purgadas++
        }
    }

    Write-ZenCleanLog ("Cuarentenas purgadas: {0} ({1})" -f $purgadas, (Format-ZenBytes $liberado)) -Level OK
    [pscustomobject]@{ Purged = $purgadas; FreedBytes = $liberado }
}

#endregion

Export-ModuleMember -Function @(
    'Get-ZenCleanupCatalog'
    'Get-ZenCleanupReport'
    'Invoke-ZenCleanup'
    'Clear-ZenQuarantine'
)
