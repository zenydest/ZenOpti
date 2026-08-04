#Requires -Version 5.1
<#
    ZenOpti - Diagnostico y comparacion antes/despues
    -------------------------------------------------
    Mide el estado del equipo para poder demostrar (o desmentir) que las
    optimizaciones sirvieron. Sin esto, el resto del programa es fe.

    NOTA DE ENCODING: archivo en ASCII puro (ver ZenOpti.Safety.psm1).
#>

$ErrorActionPreference = 'Stop'

$script:ZenRoot      = Join-Path $env:ProgramData 'ZenOpti'
$script:SnapshotDir  = Join-Path $script:ZenRoot 'Snapshots'

# Endpoints de carga. Se prueban en orden hasta que uno responda con HEAD.
# El segundo es de tamano FIJO y no lleva {0}: el operador -f ignora los
# argumentos sobrantes, asi que la misma plantilla sirve para ambos casos.
# Como el trozo de OVH es menor que MaxChunkMB, usar el fallback consume MENOS
# datos que el tope pedido, que es el lado seguro del error.
$script:LoadUrls = @(
    'https://speed.cloudflare.com/__down?bytes={0}'
    'https://proof.ovh.net/files/100Mb.dat'
)

# WebClient NO manda User-Agent por defecto y Cloudflare responde 403 a las
# descargas grandes sin el. Hay que fijarlo siempre.
$script:UserAgent = 'ZenOpti/1.0 (Windows PowerShell; bufferbloat test)'

# El endpoint de Cloudflare rechaza pedidos muy grandes (100 MB da 403/vacio),
# pero acepta 10-25 MB sin problema. La carga sostenida se logra encadenando
# trozos en paralelo, no pidiendo un archivo gigante de una sola vez.
$script:MaxChunkMB = 25

function Write-ZenDiagLog {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO')
    if (Get-Command -Name 'Write-ZenLog' -ErrorAction SilentlyContinue) {
        Write-ZenLog -Message $Message -Level $Level
    } else {
        $color = @{ INFO = 'Gray'; OK = 'Green'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
        Write-Host ('[{0,-5}] {1}' -f $Level, $Message) -ForegroundColor $color
    }
}

#region --- Ping, jitter y perdida --------------------------------------------

<#
.SYNOPSIS
    Mide latencia, jitter y perdida de paquetes.
.DESCRIPTION
    Usa System.Net.NetworkInformation.Ping en vez de Test-Connection: es mas
    rapido, no depende del formato localizado de salida y devuelve el RTT como
    entero de milisegundos directo del stack.

    Jitter se reporta de dos formas porque miden cosas distintas:
      - JitterStdDev : desviacion estandar de todas las muestras (dispersion).
      - JitterMeanDelta : media de |RTT(n) - RTT(n-1)|, que es la definicion
        estilo RFC 3550 y la que importa para audio/juego en tiempo real.

    LIMITACION: ICMP suele tener menor prioridad que el trafico real en routers
    y proveedores. Un ping alto es señal fiable, pero un ping bajo no garantiza
    que el trafico UDP del juego tenga la misma suerte.
.EXAMPLE
    Measure-ZenLatency -Target 1.1.1.1 -Count 30
#>
function Measure-ZenLatency {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$Target = '1.1.1.1',
        [ValidateRange(4, 500)][int]$Count = 30,
        [ValidateRange(100, 5000)][int]$TimeoutMs = 1000,
        [ValidateRange(0, 1000)][int]$IntervalMs = 100,
        [switch]$Quiet
    )

    $ping    = New-Object System.Net.NetworkInformation.Ping
    $samples = New-Object System.Collections.Generic.List[double]
    $lost    = 0

    if (-not $Quiet) { Write-ZenDiagLog "Midiendo latencia a $Target ($Count paquetes)..." -Level INFO }

    for ($i = 0; $i -lt $Count; $i++) {
        try {
            $r = $ping.Send($Target, $TimeoutMs)
            if ($r.Status -eq 'Success') { $samples.Add([double]$r.RoundtripTime) }
            else { $lost++ }
        } catch {
            $lost++
        }
        if ($IntervalMs -gt 0) { Start-Sleep -Milliseconds $IntervalMs }
    }
    $ping.Dispose()

    $result = [pscustomobject]@{
        Target          = $Target
        Sent            = $Count
        Received        = $samples.Count
        LossPercent     = [Math]::Round((($lost / [double]$Count) * 100), 1)
        MinMs           = 0.0
        AvgMs           = 0.0
        MaxMs           = 0.0
        MedianMs        = 0.0
        JitterStdDev    = 0.0
        JitterMeanDelta = 0.0
        TimestampUtc    = (Get-Date).ToUniversalTime().ToString('o')
    }

    if ($samples.Count -eq 0) {
        Write-ZenDiagLog "Sin respuesta de $Target. Verifique conectividad o si el destino filtra ICMP." -Level ERROR
        return $result
    }

    $arr = $samples.ToArray()
    $stats = $arr | Measure-Object -Average -Minimum -Maximum
    $result.MinMs = [Math]::Round($stats.Minimum, 2)
    $result.AvgMs = [Math]::Round($stats.Average, 2)
    $result.MaxMs = [Math]::Round($stats.Maximum, 2)

    $sorted = @($arr | Sort-Object)
    $mid = [int][Math]::Floor($sorted.Count / 2)
    $result.MedianMs = if ($sorted.Count % 2 -eq 0) {
        [Math]::Round((($sorted[$mid - 1] + $sorted[$mid]) / 2), 2)
    } else {
        [Math]::Round($sorted[$mid], 2)
    }

    if ($arr.Count -gt 1) {
        $avg = $stats.Average
        $sumSq = 0.0
        foreach ($s in $arr) { $sumSq += [Math]::Pow(($s - $avg), 2) }
        $result.JitterStdDev = [Math]::Round([Math]::Sqrt($sumSq / ($arr.Count - 1)), 2)

        $sumDelta = 0.0
        for ($i = 1; $i -lt $arr.Count; $i++) { $sumDelta += [Math]::Abs($arr[$i] - $arr[$i - 1]) }
        $result.JitterMeanDelta = [Math]::Round(($sumDelta / ($arr.Count - 1)), 2)
    }

    if (-not $Quiet) {
        Write-ZenDiagLog ("Latencia: min {0} / avg {1} / max {2} ms | jitter {3} ms | perdida {4}%" -f `
            $result.MinMs, $result.AvgMs, $result.MaxMs, $result.JitterMeanDelta, $result.LossPercent) -Level OK
    }

    return $result
}

#endregion

#region --- Bufferbloat --------------------------------------------------------

<#
.SYNOPSIS
    Mide bufferbloat: cuanto sube la latencia cuando el enlace esta saturado.
.DESCRIPTION
    Bufferbloat es latencia BAJO CARGA. Un equipo con 15 ms en reposo que salta
    a 400 ms mientras alguien descarga algo es injugable, y ningun tweak de
    registro lo arregla: se corrige con AQM (fq_codel/CAKE) en el ROUTER.

    Metodo: mide latencia en reposo, arranca una descarga contra Cloudflare en
    segundo plano, mide latencia durante la descarga, y compara.

    Escala de notas (la misma que usan Waveform y DSLReports):
      A+ < 5 ms | A < 30 ms | B < 60 ms | C < 200 ms | D < 400 ms | F >= 400 ms

    La carga se genera con varias conexiones en paralelo que encadenan trozos
    de 25 MB. Encadenar en vez de pedir un archivo unico y gigante resuelve
    tres cosas a la vez: el endpoint de Cloudflare rechaza pedidos de 100 MB,
    varias conexiones si saturan fibra donde una sola no llega, y la carga se
    mantiene durante toda la ventana sin importar la velocidad del enlace.

    LIMITACIONES HONESTAS:
      - Solo satura la BAJADA. El bufferbloat de subida suele ser peor y este
        test no lo ve.
      - Consume datos reales: hasta -MaxDataMB (default 500 MB). En un enlace
        de 1 Gbps hacen falta cientos de MB para saturar 15 segundos; no hay
        forma de evitarlo. Si se alcanza el tope antes de tiempo, se avisa.
      - Depende de un tercero (Cloudflare / OVH). Si ambos fallan, el test
        aborta con el error real en vez de inventar una nota.
    Para un diagnostico serio, contrastar con waveform.com/tools/bufferbloat.
.PARAMETER Connections
    Descargas en paralelo. Una sola conexion TCP no satura un enlace rapido.
.PARAMETER MaxDataMB
    Tope duro de datos a consumir. La carga se corta al alcanzarlo aunque no
    haya terminado la ventana de medicion.
.EXAMPLE
    Test-ZenBufferbloat -Connections 4 -MaxDataMB 500
#>
function Test-ZenBufferbloat {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$Target = '1.1.1.1',
        # 3 y no 4: con 4 conexiones Cloudflare empieza a devolver 429.
        [ValidateRange(1, 16)][int]$Connections = 3,
        [ValidateRange(50, 5000)][int]$MaxDataMB = 500,
        [ValidateRange(5, 120)][int]$LoadSeconds = 15
    )

    $result = [pscustomobject]@{
        IdleAvgMs     = 0.0
        IdleMedianMs  = 0.0
        LoadedAvgMs   = 0.0
        LoadedMaxMs   = 0.0
        IncreaseMs    = 0.0
        Grade         = 'N/D'
        DownloadMbps  = 0.0
        Saturated     = $false
        Completed     = $false
        Note          = $null
        TimestampUtc  = (Get-Date).ToUniversalTime().ToString('o')
    }

    Write-ZenDiagLog 'Bufferbloat - fase 1: latencia en reposo...' -Level INFO
    $idle = Measure-ZenLatency -Target $Target -Count 20 -IntervalMs 100 -Quiet
    if ($idle.Received -eq 0) {
        $result.Note = 'No hay respuesta ICMP del destino; no se puede medir bufferbloat.'
        Write-ZenDiagLog $result.Note -Level ERROR
        return $result
    }
    $result.IdleAvgMs    = $idle.AvgMs
    $result.IdleMedianMs = $idle.MedianMs
    Write-ZenDiagLog ("  reposo: {0} ms (mediana {1} ms)" -f $idle.AvgMs, $idle.MedianMs) -Level OK

    # --- Pre-flight: validar el endpoint ANTES de gastar 15 s ---------------
    # Si el endpoint rechaza el pedido, conviene enterarse ahora y con un
    # mensaje accionable, no despues de una ventana de medicion perdida.
    $chunkBytes = [int64]$script:MaxChunkMB * 1MB
    $workUrl    = $null
    $preflightError = $null

    foreach ($tpl in $script:LoadUrls) {
        $candidate = $tpl -f $chunkBytes
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $req = [System.Net.HttpWebRequest]::Create($candidate)
            $req.Method    = 'HEAD'
            $req.UserAgent = $script:UserAgent
            $req.Timeout   = 8000
            $resp = $req.GetResponse()
            $resp.Close()
            $workUrl = $tpl
            break
        } catch {
            $preflightError = $_.Exception.Message
            Write-ZenDiagLog "Endpoint no disponible ($candidate): $preflightError" -Level WARN
        }
    }

    if (-not $workUrl) {
        $result.Note = "Ningun endpoint de carga respondio. Ultimo error: $preflightError"
        Write-ZenDiagLog $result.Note -Level ERROR
        Write-ZenDiagLog 'Si estas detras de un proxy o firewall corporativo, usa -Connections 1 o mide con waveform.com/tools/bufferbloat.' -Level INFO
        return $result
    }

    # --- Carga sostenida en paralelo ----------------------------------------
    # Una sola conexion TCP no satura fibra. Ademas, encadenar trozos garantiza
    # carga durante TODA la ventana, sin importar la velocidad del enlace.
    $chunksPerWorker = [int][Math]::Max(1, [Math]::Floor($MaxDataMB / [double]($Connections * $script:MaxChunkMB)))
    $capMB = $chunksPerWorker * $Connections * $script:MaxChunkMB

    Write-ZenDiagLog ("Bufferbloat - fase 2: {0} conexiones x {1} trozos de {2} MB (tope {3} MB)..." -f `
        $Connections, $chunksPerWorker, $script:MaxChunkMB, $capMB) -Level INFO

    $worker = {
        param($UrlTemplate, $ChunkBytes, $MaxChunks, $Seconds, $Ua)
        # Cada job es un proceso aparte: TLS y limite de conexiones se fijan aca.
        [Net.ServicePointManager]::SecurityProtocol      = [Net.SecurityProtocolType]::Tls12
        [Net.ServicePointManager]::DefaultConnectionLimit = 100

        $total = 0L; $errors = 0; $last = $null; $done = 0; $attempts = 0
        $backoffMs = 250
        $deadline  = (Get-Date).AddSeconds($Seconds)
        $url       = $UrlTemplate -f $ChunkBytes

        # Un solo WebClient reutilizado: crear uno por trozo abre una conexion
        # nueva cada vez y ayuda a disparar el rate limit del servidor.
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', $Ua)

        # Se cuentan INTENTOS, no solo exitos. Si solo se contaran los exitos,
        # una racha de 429 haria girar el bucle sin limite durante toda la
        # ventana: una tormenta de reintentos que agrava el propio rate limit.
        $maxAttempts = $MaxChunks * 3

        while ((Get-Date) -lt $deadline -and $done -lt $MaxChunks -and $attempts -lt $maxAttempts) {
            $attempts++
            try {
                $data = $wc.DownloadData($url)
                $total += $data.Length
                $done++
                $backoffMs = 250          # exito: se reinicia la espera
            } catch {
                $errors++
                $last = $_.Exception.Message
                # Backoff exponencial, mas agresivo ante 429 (Too Many Requests).
                if ($last -match '429') { $backoffMs = [Math]::Min(($backoffMs * 3), 5000) }
                else                    { $backoffMs = [Math]::Min(($backoffMs * 2), 2000) }
                Start-Sleep -Milliseconds $backoffMs
            }
        }
        $wc.Dispose()

        [pscustomobject]@{
            Bytes = $total; Errors = $errors; LastError = $last
            Chunks = $done; Attempts = $attempts
        }
    }

    $jobs = @()
    for ($i = 0; $i -lt $Connections; $i++) {
        $jobs += Start-Job -ScriptBlock $worker `
            -ArgumentList $workUrl, $chunkBytes, $chunksPerWorker, ($LoadSeconds + 5), $script:UserAgent
    }

    # Esperar a que los workers arranquen de verdad. Start-Job tarda cerca de un
    # segundo en levantar el runspace; medir antes daria la latencia en reposo
    # disfrazada de latencia bajo carga.
    $spinUp = (Get-Date).AddSeconds(15)
    while ((@($jobs | Where-Object { $_.State -eq 'Running' }).Count -lt 1) -and (Get-Date) -lt $spinUp) {
        Start-Sleep -Milliseconds 250
    }
    Start-Sleep -Seconds 2   # margen para que TCP llegue a velocidad de crucero

    $swLoad = [System.Diagnostics.Stopwatch]::StartNew()
    $loaded = $null
    if (@($jobs | Where-Object { $_.State -eq 'Running' }).Count -gt 0) {
        $pings = [int](($LoadSeconds * 1000) / 100)
        $loaded = Measure-ZenLatency -Target $Target -Count $pings -IntervalMs 100 -Quiet
    } else {
        $result.Note = 'Los generadores de carga no llegaron a arrancar.'
    }
    $swLoad.Stop()

    $totalBytes = 0L; $totalErrors = 0; $totalAttempts = 0; $lastError = $null
    foreach ($j in $jobs) {
        try {
            $null = Wait-Job -Job $j -Timeout 60
            $r = Receive-Job -Job $j -ErrorAction SilentlyContinue
            if ($r) {
                $totalBytes    += [int64]$r.Bytes
                $totalErrors   += [int]$r.Errors
                $totalAttempts += [int]$r.Attempts
                if ($r.LastError) { $lastError = $r.LastError }
            }
        } catch { }
        finally { Remove-Job -Job $j -Force -ErrorAction SilentlyContinue }
    }

    if ($totalBytes -eq 0) {
        $result.Note = if ($lastError) { "La carga no descargo nada. Ultimo error: $lastError" }
                       else { 'La carga no descargo nada.' }
        Write-ZenDiagLog $result.Note -Level ERROR
        return $result
    }

    if ($swLoad.Elapsed.TotalSeconds -gt 0) {
        $result.DownloadMbps = [Math]::Round((($totalBytes * 8) / $swLoad.Elapsed.TotalSeconds / 1000000), 1)
    }
    $result.Completed = $true

    # Saturacion: con muchos errores la carga fue INTERMITENTE, no sostenida, y
    # una carga intermitente subestima el bufferbloat -- da una nota mejor que
    # la real. Por eso los errores invalidan la saturacion aunque se hayan
    # descargado bastantes bytes.
    $errorRate = 0.0
    if ($totalAttempts -gt 0) { $errorRate = $totalErrors / [double]$totalAttempts }
    $result.Saturated = ($totalErrors -eq 0) -or ($errorRate -lt 0.15)

    if ($totalErrors -gt 0) {
        Write-ZenDiagLog ("{0} de {1} descargas fallaron ({2:P0}). Ultimo error: {3}" -f `
            $totalErrors, $totalAttempts, $errorRate, $lastError) -Level WARN

        if ($lastError -match '429') {
            $result.Note = 'El servidor limito la tasa de descargas (429): la carga fue intermitente y la nota sale MEJOR que la real. Reduci -Connections o repeti en un rato.'
            Write-ZenDiagLog $result.Note -Level WARN
        }
    }

    if (-not $loaded -or $loaded.Received -eq 0) {
        if (-not $result.Note) { $result.Note = 'No se obtuvieron muestras bajo carga.' }
        return $result
    }

    $result.LoadedAvgMs = $loaded.AvgMs
    $result.LoadedMaxMs = $loaded.MaxMs
    $result.IncreaseMs  = [Math]::Round(($loaded.AvgMs - $idle.MedianMs), 2)
    if ($result.IncreaseMs -lt 0) { $result.IncreaseMs = 0.0 }

    $result.Grade = if     ($result.IncreaseMs -lt 5)   { 'A+' }
                    elseif ($result.IncreaseMs -lt 30)  { 'A'  }
                    elseif ($result.IncreaseMs -lt 60)  { 'B'  }
                    elseif ($result.IncreaseMs -lt 200) { 'C'  }
                    elseif ($result.IncreaseMs -lt 400) { 'D'  }
                    else                                { 'F'  }

    if (-not $result.Saturated -and -not $result.Note) {
        $result.Note = 'El enlace pudo no haberse saturado: la nota puede ser optimista. Suba -Connections o -MaxDataMB.'
    }

    $lvl = if ($result.Grade -in @('A+', 'A', 'B')) { 'OK' } else { 'WARN' }
    Write-ZenDiagLog ("Bufferbloat: {0} ms de aumento -> nota {1} ({2} Mbps)" -f `
        $result.IncreaseMs, $result.Grade, $result.DownloadMbps) -Level $lvl

    if ($result.Grade -in @('C', 'D', 'F')) {
        Write-ZenDiagLog 'Bufferbloat alto: esto se corrige con AQM (fq_codel/CAKE) en el ROUTER, no con tweaks de Windows.' -Level WARN
    }

    return $result
}

#endregion

#region --- Estado de servicios y del sistema ---------------------------------

<#
.SYNOPSIS
    Reporta el estado de los servicios que ZenOpti puede tocar, mas los protegidos.
#>
function Get-ZenServiceReport {
    [CmdletBinding()]
    param()

    $rows = New-Object System.Collections.Generic.List[object]

    if (Get-Command -Name 'Get-ZenServiceCandidate' -ErrorAction SilentlyContinue) {
        foreach ($c in Get-ZenServiceCandidate) {
            $rows.Add([pscustomobject]@{
                Name    = $c.Name
                Display = $c.Display
                Start   = $c.CurrentStart
                State   = $c.CurrentState
                Class   = 'Candidato'
            })
        }
    }

    # Muestra tambien algunos protegidos para dejar claro que estan intactos.
    foreach ($n in 'RpcSs', 'ProfSvc', 'Dhcp', 'Dnscache', 'Audiosrv') {
        $w = Get-CimInstance -ClassName Win32_Service -Filter "Name='$n'" -ErrorAction SilentlyContinue
        if ($w) {
            $rows.Add([pscustomobject]@{
                Name    = $n
                Display = $w.DisplayName
                Start   = $w.StartMode
                State   = $w.State
                Class   = 'PROTEGIDO'
            })
        }
    }

    $rows
}

#endregion

#region --- Snapshot y comparacion --------------------------------------------

# Valores que se capturan para comparar antes/despues.
$script:TrackedRegistry = @(
    @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'; Name = 'NetworkThrottlingIndex'; Label = 'NetworkThrottlingIndex' }
    @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'; Name = 'SystemResponsiveness';   Label = 'SystemResponsiveness' }
    @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management';    Name = 'PagingFiles';            Label = 'PagingFiles' }
    @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem';                           Name = 'DisableDeleteNotify';    Label = 'TRIM habilitado (0=si)' }
    @{ Path = 'HKLM:\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters';                 Name = 'MaxNegativeCacheTtl';    Label = 'MaxNegativeCacheTtl' }
)

<#
.SYNOPSIS
    Captura el estado completo del equipo en un archivo JSON.
.PARAMETER Label
    'before' o 'after' (o cualquier etiqueta).
.PARAMETER IncludeBufferbloat
    Incluye el test de bufferbloat (descarga datos y tarda ~30 s).
#>
function New-ZenSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Label,
        [string]$Target = '1.1.1.1',
        [switch]$IncludeBufferbloat,
        [ValidateRange(1, 16)][int]$Connections = 3,
        [ValidateRange(50, 5000)][int]$MaxDataMB = 500,
        [ValidateRange(4, 500)][int]$PingCount = 30
    )

    if (-not (Test-Path -LiteralPath $script:SnapshotDir)) {
        New-Item -Path $script:SnapshotDir -ItemType Directory -Force | Out-Null
    }

    Write-ZenDiagLog "Capturando snapshot '$Label'..." -Level INFO

    # --- Red -----------------------------------------------------------------
    $adapter = $null
    if (Get-Command -Name 'Get-ZenActiveAdapter' -ErrorAction SilentlyContinue) {
        $adapter = Get-ZenActiveAdapter
    }

    $dns = @()
    if ($adapter) {
        try {
            $dns = @(Get-DnsClientServerAddress -InterfaceIndex $adapter.InterfaceIndex -ErrorAction Stop |
                     Select-Object -ExpandProperty ServerAddresses | Where-Object { $_ })
        } catch { }
    }

    # --- Registro ------------------------------------------------------------
    $reg = New-Object System.Collections.Generic.List[object]
    foreach ($t in $script:TrackedRegistry) {
        $val = $null
        if (Test-Path -LiteralPath $t.Path) {
            $val = (Get-ItemProperty -LiteralPath $t.Path -Name $t.Name -ErrorAction SilentlyContinue).$($t.Name)
        }
        # El valor se calcula ANTES del literal. Un 'if' como valor dentro de un
        # hashtable es fragil: si no es la ultima clave, el parser se pierde y
        # lanza un ArgumentException que no indica nada.
        $valText = if ($null -eq $val) { '(ausente)' } else { ($val -join ' | ') }

        $reg.Add([pscustomobject]@{
            Label = $t.Label
            Path  = $t.Path
            Name  = $t.Name
            Value = $valText
        })
    }

    # --- Servicios -----------------------------------------------------------
    $services = @(Get-ZenServiceReport | Where-Object { $_.Class -eq 'Candidato' } |
                  ForEach-Object { [pscustomobject]@{ Name = $_.Name; Start = $_.Start; State = $_.State } })

    # --- Metricas ------------------------------------------------------------
    $latency = Measure-ZenLatency -Target $Target -Count $PingCount
    $bloat   = $null
    if ($IncludeBufferbloat) {
        $bloat = Test-ZenBufferbloat -Target $Target -Connections $Connections -MaxDataMB $MaxDataMB
    }

    $adapterName = $null
    if ($adapter) { $adapterName = [string]$adapter.Name }

    # ---------------------------------------------------------------------
    # Armado del snapshot: se evitan A PROPOSITO tres construcciones que
    # fallaron con "los tipos de argumentos no coinciden" (ArgumentException):
    #
    #   1. [pscustomobject]@{ ... }        cast de hashtable literal
    #   2. $dict['clave'] = $unArray      asignacion por indexador; el
    #      OrderedDictionary expone Item[int] e Item[object], y al asignar un
    #      ARRAY la resolucion de sobrecarga se rompe. Con [string[]] paso y
    #      con [object[]] fallo, que es justamente el sintoma.
    #   3. @($lista) / [object[]]$lista   conversiones implicitas de coleccion
    #
    # En su lugar: .Add(clave, valor) por metodo -- sin indexador -- y
    # .ToArray() sobre la List, que devuelve Object[] sin conversion implicita.
    # ---------------------------------------------------------------------
    # .ToArray() devuelve Object[] sin conversion implicita de por medio.
    $regArray = $reg.ToArray()

    # Arrays planos armados con un bucle: nada de casts ni @() sobre colecciones.
    $dnsArray = @()
    foreach ($d in $dns) { $dnsArray += [string]$d }

    $snapshot = New-Object -TypeName System.Collections.Specialized.OrderedDictionary

    # Add() secuencial con una variable de rastreo. NO se usa un array de pares
    # @(@('clave',$valor), ...) porque PowerShell aplana los arrays anidados y
    # $pair[1] devolveria solo el primer elemento de un valor que sea array.
    $campo = ''
    try {
        $campo = 'SchemaVersion'; $snapshot.Add($campo, 1)
        $campo = 'Label';         $snapshot.Add($campo, [string]$Label)
        $campo = 'CreatedUtc';    $snapshot.Add($campo, (Get-Date).ToUniversalTime().ToString('o'))
        $campo = 'ComputerName';  $snapshot.Add($campo, [string]$env:COMPUTERNAME)
        $campo = 'AdapterName';   $snapshot.Add($campo, $adapterName)
        $campo = 'DnsServers';    $snapshot.Add($campo, $dnsArray)
        $campo = 'Registry';      $snapshot.Add($campo, $regArray)
        $campo = 'Services';      $snapshot.Add($campo, $services)
        $campo = 'Latency';       $snapshot.Add($campo, $latency)
        $campo = 'Bufferbloat';   $snapshot.Add($campo, $bloat)
    }
    catch {
        throw ("No se pudo agregar '{0}' al snapshot: {1}" -f $campo, $_.Exception.Message)
    }

    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $path  = Join-Path $script:SnapshotDir ("{0}_{1}.json" -f $Label, $stamp)

    try {
        $snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding UTF8
        Write-ZenDiagLog "Snapshot guardado: $path" -Level OK
    } catch {
        # Las mediciones ya estan hechas: seria absurdo tirarlas porque fallo el
        # guardado. Se devuelve el snapshot en memoria y se avisa.
        Write-ZenDiagLog "No se pudo guardar el snapshot en disco: $($_.Exception.Message)" -Level ERROR
        Write-ZenDiagLog 'Las mediciones siguen disponibles en memoria para esta sesion.' -Level WARN
        $path = $null
    }

    # $snapshot ahora es un OrderedDictionary, no un PSObject: 'Path' se agrega
    # como CLAVE, no con Add-Member (que agregaria un miembro al objeto
    # diccionario en si y no aparecerian en el acceso por punto).
    if ($snapshot.Contains('Path')) { $snapshot.Remove('Path') }
    $snapshot.Add('Path', $path)

    return $snapshot
}

<#
.SYNOPSIS
    Lista los snapshots guardados, del mas reciente al mas antiguo.
#>
function Get-ZenSnapshot {
    [CmdletBinding()]
    param()
    if (-not (Test-Path -LiteralPath $script:SnapshotDir)) { return @() }

    Get-ChildItem -LiteralPath $script:SnapshotDir -Filter '*.json' |
        Sort-Object LastWriteTime -Descending |
        ForEach-Object {
            $j = $null
            try { $j = Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }

            $sLabel   = $_.BaseName
            $sCreated = $null
            if ($j) {
                $sLabel   = $j.Label
                $sCreated = $j.CreatedUtc
            }

            [pscustomobject]@{
                Label      = $sLabel
                CreatedUtc = $sCreated
                Path       = $_.FullName
                Data       = $j
            }
        }
}

<#
.SYNOPSIS
    Compara dos snapshots y produce el informe antes/despues.
.DESCRIPTION
    Marca como MEJORA / EMPEORA solo lo que puede compararse numericamente.
    En latencia se usa la MEDIANA, no el promedio: un solo pico aislado
    distorsiona el promedio y haria parecer que algo cambio cuando no cambio.

    ADVERTENCIA DE INTERPRETACION: la latencia de internet varia sola por hora
    del dia, congestion del proveedor y ruta. Una diferencia de pocos ms entre
    dos mediciones NO prueba que los tweaks funcionaron. Para concluir algo hay
    que repetir la medicion varias veces.
#>
function Compare-ZenSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Before,
        [Parameter(Mandatory)]$After
    )

    $b = if ($Before.Data) { $Before.Data } else { $Before }
    $a = if ($After.Data)  { $After.Data }  else { $After }

    $rows = New-Object System.Collections.Generic.List[object]

    function Add-Row {
        param($Section, $Item, $B, $A, $Better = 'lower')
        $verdict = 'sin cambio'
        if ("$B" -ne "$A") {
            $nb = 0.0; $na = 0.0
            if ([double]::TryParse("$B", [ref]$nb) -and [double]::TryParse("$A", [ref]$na)) {
                if ($Better -eq 'lower') { $verdict = if ($na -lt $nb) { 'MEJORA' } else { 'EMPEORA' } }
                else                     { $verdict = if ($na -gt $nb) { 'MEJORA' } else { 'EMPEORA' } }
            } else {
                $verdict = 'cambiado'
            }
        }
        $rows.Add([pscustomobject]@{
            Seccion = $Section; Item = $Item
            Antes = "$B"; Despues = "$A"; Resultado = $verdict
        })
    }

    # --- Latencia (mediana, no promedio) ------------------------------------
    if ($b.Latency -and $a.Latency) {
        Add-Row 'Latencia' 'Mediana (ms)'    $b.Latency.MedianMs        $a.Latency.MedianMs
        Add-Row 'Latencia' 'Jitter (ms)'     $b.Latency.JitterMeanDelta $a.Latency.JitterMeanDelta
        Add-Row 'Latencia' 'Perdida (%)'     $b.Latency.LossPercent     $a.Latency.LossPercent
    }

    # --- Bufferbloat ---------------------------------------------------------
    if ($b.Bufferbloat -and $a.Bufferbloat) {
        Add-Row 'Bufferbloat' 'Aumento (ms)' $b.Bufferbloat.IncreaseMs  $a.Bufferbloat.IncreaseMs

        $gb = "$($b.Bufferbloat.Grade)"
        $ga = "$($a.Bufferbloat.Grade)"
        $gVerdict = 'sin cambio'
        if ($gb -ne $ga) { $gVerdict = 'cambiado' }

        $rows.Add([pscustomobject]@{
            Seccion = 'Bufferbloat'; Item = 'Nota'
            Antes = $gb; Despues = $ga; Resultado = $gVerdict
        })
    }

    # --- Registro ------------------------------------------------------------
    foreach ($rb in @($b.Registry)) {
        $ra = @($a.Registry) | Where-Object { $_.Name -eq $rb.Name -and $_.Path -eq $rb.Path } | Select-Object -First 1
        if ($ra) {
            $vb = "$($rb.Value)"
            $va = "$($ra.Value)"
            $rVerdict = 'sin cambio'
            if ($vb -ne $va) { $rVerdict = 'aplicado' }

            $rows.Add([pscustomobject]@{
                Seccion = 'Registro'; Item = $rb.Label
                Antes = $vb; Despues = $va; Resultado = $rVerdict
            })
        }
    }

    # --- DNS -----------------------------------------------------------------
    $dnsB = (@($b.DnsServers) -join ', ')
    $dnsA = (@($a.DnsServers) -join ', ')
    $dnsVerdict = 'sin cambio'
    if ($dnsB -ne $dnsA) { $dnsVerdict = 'aplicado' }

    $rows.Add([pscustomobject]@{
        Seccion = 'Red'; Item = 'Servidores DNS'
        Antes = $dnsB; Despues = $dnsA; Resultado = $dnsVerdict
    })

    # --- Servicios -----------------------------------------------------------
    foreach ($sb in @($b.Services)) {
        $sa = @($a.Services) | Where-Object { $_.Name -eq $sb.Name } | Select-Object -First 1
        if ($sa -and "$($sb.Start)" -ne "$($sa.Start)") {
            $rows.Add([pscustomobject]@{
                Seccion = 'Servicios'; Item = $sb.Name
                Antes = "$($sb.Start)"; Despues = "$($sa.Start)"; Resultado = 'aplicado'
            })
        }
    }

    $rows
}

#endregion

Export-ModuleMember -Function @(
    'Measure-ZenLatency'
    'Test-ZenBufferbloat'
    'Get-ZenServiceReport'
    'New-ZenSnapshot'
    'Get-ZenSnapshot'
    'Compare-ZenSnapshot'
)
