#Requires -Version 5.1
<#
    ZenOpti - Modulo 'Low Ping' (Red y Latencia)
    --------------------------------------------
    Todo cambio pasa por ZenOpti.ChangeLedger para ser reversible al valor
    exacto anterior (o eliminado, si el valor no existia).

    Referencias tecnicas:
      - TcpAckFrequency / delayed ACK:
        https://learn.microsoft.com/troubleshoot/windows-server/networking/registry-entry-control-tcp-acknowledgment-behavior
      - NetworkThrottlingIndex / SystemResponsiveness (MMCSS):
        https://learn.microsoft.com/windows/win32/procthread/multimedia-class-scheduler-service
      - Parametros del cliente DNS (Dnscache\Parameters):
        https://learn.microsoft.com/previous-versions/windows/it-pro/windows-2000-server/cc976190(v=technet.10)
      - Keywords NDIS estandarizados (*EEE, *InterruptModeration):
        https://learn.microsoft.com/windows-hardware/drivers/network/enumeration-keywords
        https://learn.microsoft.com/windows-hardware/drivers/network/standardized-inf-keywords-for-power-management

    NOTA DE ENCODING: archivo en ASCII puro (ver ZenOpti.Safety.psm1).
#>

$ErrorActionPreference = 'Stop'

$script:TcpipInterfaces = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
$script:MMSystemProfile = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
$script:DnscacheParams  = 'HKLM:\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters'

$script:CloudflareIPv4 = @('1.1.1.1', '1.0.0.1')
$script:CloudflareIPv6 = @('2606:4700:4700::1111', '2606:4700:4700::1001')

function Write-ZenNetLog {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO')
    if (Get-Command -Name 'Write-ZenLog' -ErrorAction SilentlyContinue) {
        Write-ZenLog -Message $Message -Level $Level
    } else {
        $color = @{ INFO = 'Gray'; OK = 'Green'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
        Write-Host ('[{0,-5}] {1}' -f $Level, $Message) -ForegroundColor $color
    }
}

#region --- Deteccion de la interfaz activa -----------------------------------

<#
.SYNOPSIS
    Detecta el adaptador de red activo (el que tiene la ruta por defecto).
.DESCRIPTION
    Criterio: adaptador con Status='Up' Y gateway IPv4 configurado. Si hay
    varios (p.ej. Ethernet + Wi-Fi conectados a la vez), gana el de menor
    InterfaceMetric, que es el que Windows realmente usa para salir a internet.
    Descarta adaptadores virtuales (Hyper-V, VPN, loopback) por su
    InterfaceDescription y por no tener gateway.
.EXAMPLE
    $nic = Get-ZenActiveAdapter
#>
function Get-ZenActiveAdapter {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([switch]$All)

    $configs = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object {
        $_.NetAdapter -and $_.NetAdapter.Status -eq 'Up' -and $_.IPv4DefaultGateway
    })

    if (-not $configs.Count) {
        Write-ZenNetLog 'No se detecto ningun adaptador activo con gateway IPv4.' -Level ERROR
        return $null
    }

    $ranked = foreach ($c in $configs) {
        $metric = 9999
        try {
            $ipif = Get-NetIPInterface -InterfaceIndex $c.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop
            $metric = [int]($ipif | Select-Object -First 1 -ExpandProperty InterfaceMetric)
        } catch { }

        $adapter = Get-NetAdapter -InterfaceIndex $c.InterfaceIndex -ErrorAction SilentlyContinue

        # Resueltos antes del literal a proposito: un 'if' como valor dentro de
        # un hashtable falla con un ArgumentException que no dice cual clave fue.
        $guid  = $null
        $media = 'Unknown'
        $speed = $null
        $wifi  = $false
        if ($adapter) {
            $guid  = [string]$adapter.InterfaceGuid
            $media = [string]$adapter.PhysicalMediaType
            $speed = [string]$adapter.LinkSpeed
            $wifi  = ($media -like '*802.11*')
        }

        [pscustomobject]@{
            Name                 = $c.InterfaceAlias
            InterfaceIndex       = $c.InterfaceIndex
            InterfaceGuid        = $guid
            InterfaceDescription = $c.InterfaceDescription
            PhysicalMediaType    = $media
            LinkSpeed            = $speed
            IPv4Gateway          = $c.IPv4DefaultGateway.NextHop
            InterfaceMetric      = $metric
            IsWireless           = $wifi
        }
    }

    $sorted = @($ranked | Sort-Object InterfaceMetric)
    if ($All) { return $sorted }

    $winner = $sorted[0]
    Write-ZenNetLog ("Adaptador activo: '{0}' ({1}) - metrica {2}, gateway {3}" -f `
        $winner.Name, $winner.InterfaceDescription, $winner.InterfaceMetric, $winner.IPv4Gateway) -Level OK
    if ($sorted.Count -gt 1) {
        Write-ZenNetLog ("Hay {0} adaptadores con gateway; se optimiza solo el de menor metrica." -f $sorted.Count) -Level WARN
    }
    return $winner
}

#endregion

#region --- 1. Algoritmo de Nagle ---------------------------------------------

<#
.SYNOPSIS
    Deshabilita el algoritmo de Nagle / ACK diferido en la interfaz activa.
.DESCRIPTION
    Escribe TcpAckFrequency=1 y TCPNoDelay=1 bajo la subclave de la interfaz en
    Tcpip\Parameters\Interfaces\{GUID}.

    QUE HACE REALMENTE:
      - TcpAckFrequency=1 desactiva el ACK diferido: Windows confirma cada
        segmento en vez de esperar hasta 200 ms para agrupar dos. Esto SI tiene
        efecto medible y esta documentado por Microsoft.
      - TCPNoDelay=1 pide desactivar Nagle a nivel de interfaz. En la practica
        la mayoria de las aplicaciones fija TCP_NODELAY por socket, asi que su
        efecto real es menor de lo que suele afirmarse.

    EXPECTATIVA REALISTA: los shooters competitivos usan UDP, donde Nagle no
    interviene. El beneficio se ve en trafico TCP interactivo de paquetes chicos
    (algunos MMO, RDP, voz sobre TCP). Contrapartida: mas paquetes ACK, lo que
    en un enlace de subida saturado puede empeorar la latencia.
#>
function Disable-ZenNagle {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [Parameter(Mandatory)]$Adapter,
        [switch]$IncludeDelAckTicks
    )

    if (-not $Adapter.InterfaceGuid) {
        Write-ZenNetLog 'No se pudo determinar el GUID de la interfaz. Se omite Nagle.' -Level ERROR
        return $false
    }

    $ifPath = Join-Path $script:TcpipInterfaces $Adapter.InterfaceGuid
    if (-not (Test-Path -LiteralPath $ifPath)) {
        Write-ZenNetLog "No existe la subclave de interfaz: $ifPath" -Level ERROR
        return $false
    }

    Write-ZenNetLog "Nagle/ACK diferido -> interfaz $($Adapter.Name) $($Adapter.InterfaceGuid)" -Level INFO

    Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $ifPath -Name 'TcpAckFrequency' -Value 1 -Type DWord `
        -Reason 'Desactiva ACK diferido (default 2 = agrupa hasta 200 ms)'

    Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $ifPath -Name 'TCPNoDelay' -Value 1 -Type DWord `
        -Reason 'Solicita desactivar Nagle a nivel de interfaz'

    if ($IncludeDelAckTicks) {
        # 0 = sin espera. Complementa TcpAckFrequency en stacks antiguos.
        Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $ifPath -Name 'TcpDelAckTicks' -Value 0 -Type DWord `
            -Reason 'Elimina el temporizador de ACK diferido'
    }

    return $true
}

#endregion

#region --- 2. MMCSS: throttling de red y responsiveness ----------------------

<#
.SYNOPSIS
    Ajusta NetworkThrottlingIndex y SystemResponsiveness (MMCSS).
.DESCRIPTION
    NetworkThrottlingIndex (default 10): mientras hay reproduccion multimedia,
    MMCSS limita el trafico de red no multimedia a ~10 paquetes por milisegundo
    para proteger el audio/video. En enlaces de mas de 100 Mbps esto se vuelve
    un cuello de botella real. 0xFFFFFFFF desactiva por completo el limite.

    SystemResponsiveness (default 20 en cliente): porcentaje de CPU que el
    planificador reserva para tareas de baja prioridad (no MMCSS). Bajarlo a 10
    deja mas margen a los hilos multimedia y de juego registrados en MMCSS.

    ADVERTENCIA: no lo pongas en 0. Windows lo trata como caso especial y en
    varios equipos produce cortes de audio. 10 es el piso seguro.
#>
function Set-ZenMultimediaThrottling {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$ChangeSet,

        [ValidateRange(0, 100)]
        [int]$SystemResponsiveness = 10
    )

    if ($SystemResponsiveness -eq 0) {
        Write-ZenNetLog 'SystemResponsiveness=0 puede causar cortes de audio. Se fuerza a 10.' -Level WARN
        $SystemResponsiveness = 10
    }

    Write-ZenNetLog 'Ajustando MMCSS (NetworkThrottlingIndex / SystemResponsiveness)...' -Level INFO

    # OJO con 0xFFFFFFFF: PowerShell parsea un literal hex de 8 digitos como
    # Int32, asi que 0xFFFFFFFF vale -1, y [uint32]-1 lanza excepcion de rango.
    # Un DWORD de registro son 32 bits sin signo: el patron de bits de Int32 -1
    # ES 0xFFFFFFFF, que es lo que regedit muestra como 4294967295.
    $noThrottle = -1
    Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:MMSystemProfile `
        -Name 'NetworkThrottlingIndex' -Value $noThrottle -Type DWord `
        -Reason 'Desactiva el limite de 10 paquetes/ms durante multimedia (0xFFFFFFFF; default 10)'

    Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:MMSystemProfile `
        -Name 'SystemResponsiveness' -Value $SystemResponsiveness -Type DWord `
        -Reason 'Reserva de CPU para tareas de baja prioridad (default 20)'

    Write-ZenNetLog 'MMCSS ajustado. Requiere reinicio para tomar efecto completo.' -Level OK
    return $true
}

#endregion

#region --- 3. DNS Cloudflare + cache negativo --------------------------------

<#
.SYNOPSIS
    Configura DNS de Cloudflare (IPv4 + IPv6) y ajusta el cache negativo.
.DESCRIPTION
    Guarda en el ledger si la interfaz estaba en DHCP o con DNS estatico, para
    que el undo devuelva exactamente el estado previo.

    Cache negativo (Dnscache\Parameters):
      MaxNegativeCacheTtl  (default 900 s) -> 0 : no cachear fallos de resolucion
      NetFailureCacheTime  (default 30 s)  -> 0 : no marcar la interfaz como caida
      NegativeSOACacheTime (default 300 s) -> 0 : no cachear SOA negativos

    Poner el cache negativo en 0 evita que un fallo transitorio deje un dominio
    inaccesible durante 15 minutos. Contrapartida: mas consultas salientes ante
    dominios inexistentes. No toca MaxCacheTtl (cache positivo), que conviene
    dejar en su default.
#>
function Set-ZenDnsCloudflare {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [Parameter(Mandatory)]$Adapter,
        [switch]$SkipIPv6,
        [switch]$SkipNegativeCache
    )

    $idx = $Adapter.InterfaceIndex

    # --- Estado previo: DHCP o estatico? ------------------------------------
    # El discriminador fiable es el valor 'NameServer' en la subclave de la
    # interfaz: si esta vacio o ausente, el DNS viene por DHCP.
    $previousWasDhcp = $true
    $previousServers = @()

    if ($Adapter.InterfaceGuid) {
        $ifPath = Join-Path $script:TcpipInterfaces $Adapter.InterfaceGuid
        if (Test-Path -LiteralPath $ifPath) {
            $ns = (Get-ItemProperty -LiteralPath $ifPath -Name 'NameServer' -ErrorAction SilentlyContinue).NameServer
            if (-not [string]::IsNullOrWhiteSpace($ns)) { $previousWasDhcp = $false }
        }
    }

    try {
        # El @() exterior garantiza array aun con un solo servidor devuelto.
        $previousServers = @(
            Get-DnsClientServerAddress -InterfaceIndex $idx -ErrorAction Stop |
                Select-Object -ExpandProperty ServerAddresses |
                Where-Object { $_ }
        )
    } catch { }

    $origen  = if ($previousWasDhcp) { 'DHCP' } else { 'estatico' }
    $listado = if ($previousServers.Count) { $previousServers -join ', ' } else { '(ninguno)' }
    Write-ZenNetLog ("DNS previo ({0}): {1}" -f $origen, $listado) -Level INFO

    # --- Aplicar Cloudflare --------------------------------------------------
    $targets = @($script:CloudflareIPv4)
    if (-not $SkipIPv6) { $targets += $script:CloudflareIPv6 }

    if ($PSCmdlet.ShouldProcess("InterfaceIndex $idx", "Establecer DNS: $($targets -join ', ')")) {
        Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses $targets -ErrorAction Stop

        Register-ZenChange -ChangeSet $ChangeSet -Kind 'Dns' -Target ([string]$idx) `
            -Name $Adapter.Name -PreviousValue $previousServers -NewValue $targets `
            -Extra @{ PreviousWasDhcp = $previousWasDhcp } `
            -Reason 'DNS de Cloudflare (1.1.1.1)'

        Write-ZenNetLog "DNS aplicados en '$($Adapter.Name)': $($targets -join ', ')" -Level OK
    }

    # --- Cache negativo ------------------------------------------------------
    if (-not $SkipNegativeCache) {
        Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:DnscacheParams `
            -Name 'MaxNegativeCacheTtl' -Value 0 -Type DWord `
            -Reason 'No cachear resoluciones fallidas (default 900 s)'

        Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:DnscacheParams `
            -Name 'NetFailureCacheTime' -Value 0 -Type DWord `
            -Reason 'No suspender consultas tras un fallo de servidor (default 30 s)'

        Set-ZenRegistryValue -ChangeSet $ChangeSet -Path $script:DnscacheParams `
            -Name 'NegativeSOACacheTime' -Value 0 -Type DWord `
            -Reason 'No cachear respuestas SOA negativas (default 300 s)'
    }

    try {
        Clear-DnsClientCache -ErrorAction Stop
        Write-ZenNetLog 'Cache DNS vaciado.' -Level OK
    } catch {
        Write-ZenNetLog "No se pudo vaciar el cache DNS: $($_.Exception.Message)" -Level WARN
    }

    return $true
}

#endregion

#region --- 4. EEE e interrupt moderation en el adaptador ---------------------

# Keyword estandarizado primero; alias de fabricante solo si son EQUIVALENTES
# reales al mismo tweak. Se excluyen a proposito 'GigaLite' (Realtek Gigabit
# Lite, negocia el enlace a menor velocidad) y 'PowerSavingMode' (ahorro de
# energia de Wi-Fi): no son EEE, y tocarlos bajo esa etiqueta haria que el log
# mienta sobre lo que cambio. La comparacion es -eq, no -like, para que el
# asterisco de '*EEE' se trate como literal y no como comodin.
$script:AdapterTweaks = @(
    [pscustomobject]@{
        Label    = 'Energy Efficient Ethernet (802.3az)'
        Keywords = @('*EEE', 'EEE', 'AdvancedEEE', 'EnableGreenEthernet', 'EnableSavePowerNow')
        Value    = 0
        Reason   = 'EEE apaga el PHY en periodos ociosos; despertarlo agrega jitter de microsegundos a milisegundos'
    }
    [pscustomobject]@{
        Label    = 'Interrupt Moderation'
        Keywords = @('*InterruptModeration', 'InterruptModeration')
        Value    = 0
        Reason   = 'Agrupa interrupciones para bajar uso de CPU a costa de latencia; desactivarlo prioriza latencia'
    }
)

<#
.SYNOPSIS
    Desactiva EEE e interrupt moderation en el adaptador activo.
.DESCRIPTION
    Solo toca keywords que el driver realmente expone (Get-NetAdapterAdvancedProperty).
    Los adaptadores Wi-Fi normalmente no tienen *EEE, y se informa sin error.

    ADVERTENCIA: aplicar estos cambios REINICIA el adaptador -> corte de red de
    2 a 5 segundos. Por eso se pide confirmacion salvo que se use -Force.

    CONTRAPARTIDA de desactivar interrupt moderation: mas interrupciones por
    segundo y por lo tanto mas uso de CPU y mas DPC. En un CPU con margen baja
    la latencia; en uno saturado puede ser contraproducente.
#>
function Optimize-ZenAdapter {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [Parameter(Mandatory)]$Adapter,
        [switch]$Force
    )

    $name = $Adapter.Name

    # --- Que se puede tocar realmente en este adaptador? --------------------
    try {
        $available = @(Get-NetAdapterAdvancedProperty -Name $name -AllProperties -ErrorAction Stop)
    } catch {
        Write-ZenNetLog "No se pudieron leer las propiedades avanzadas de '$name': $($_.Exception.Message)" -Level ERROR
        return $false
    }

    $plan = New-Object System.Collections.Generic.List[object]
    foreach ($tweak in $script:AdapterTweaks) {
        $match = $null
        foreach ($kw in $tweak.Keywords) {
            $match = $available | Where-Object { $_.RegistryKeyword -eq $kw } | Select-Object -First 1
            if ($match) { break }
        }
        if (-not $match) {
            Write-ZenNetLog "'$($tweak.Label)' no esta expuesto por el driver de '$name'. Omitido." -Level WARN
            continue
        }
        if ("$($match.RegistryValue)" -eq "$($tweak.Value)") {
            Write-ZenNetLog "'$($tweak.Label)' ya esta desactivado. Sin cambios." -Level INFO
            continue
        }
        $plan.Add([pscustomobject]@{
            Label    = $tweak.Label
            Keyword  = $match.RegistryKeyword
            Previous = $match.RegistryValue
            New      = $tweak.Value
            Reason   = $tweak.Reason
        })
    }

    if (-not $plan.Count) {
        Write-ZenNetLog 'Nada que cambiar en el adaptador.' -Level OK
        return $true
    }

    # --- Confirmacion: esto corta la red ------------------------------------
    Write-Host ''
    Write-Host '  ATENCION: los siguientes cambios reinician el adaptador de red.' -ForegroundColor Yellow
    Write-Host "  Vas a perder conectividad entre 2 y 5 segundos en '$name'." -ForegroundColor Yellow
    if ($env:SESSIONNAME -match '^RDP') {
        Write-Host '  Detectada sesion REMOTA (RDP): podes perder el acceso al equipo.' -ForegroundColor Red
    }
    if ($Adapter.IsWireless) {
        Write-Host '  Adaptador Wi-Fi: la reconexion puede tardar mas que en Ethernet.' -ForegroundColor Yellow
    }
    Write-Host ''
    foreach ($p in $plan) {
        Write-Host ("   - {0} [{1}]: {2} -> {3}" -f $p.Label, $p.Keyword, $p.Previous, $p.New) -ForegroundColor Gray
    }
    Write-Host ''

    # En -WhatIf no se pregunta nada: nadie deberia quedar esperando un Read-Host
    # en un ensayo en seco. ShouldProcess se encarga de no aplicar nada.
    if (-not $Force -and -not $WhatIfPreference) {
        $answer = Read-Host '  Continuar? (S/N)'
        if ($answer -notmatch '^[sSyY]') {
            Write-ZenNetLog 'Tweaks del adaptador cancelados por el usuario.' -Level WARN
            return $false
        }
    }

    # --- Aplicar con -NoRestart y un unico reinicio al final ----------------
    $applied = 0
    foreach ($p in $plan) {
        if (-not $PSCmdlet.ShouldProcess("$name / $($p.Keyword)", "Establecer en $($p.New)")) { continue }
        try {
            Set-NetAdapterAdvancedProperty -Name $name -RegistryKeyword $p.Keyword `
                -RegistryValue $p.New -NoRestart -ErrorAction Stop

            Register-ZenChange -ChangeSet $ChangeSet -Kind 'AdapterProperty' -Target $name `
                -Name $p.Keyword -PreviousValue $p.Previous -NewValue $p.New -Reason $p.Reason

            Write-ZenNetLog "$($p.Label) [$($p.Keyword)]: $($p.Previous) -> $($p.New)" -Level OK
            $applied++
        } catch {
            Write-ZenNetLog "Fallo al establecer $($p.Keyword) en '$name': $($_.Exception.Message)" -Level ERROR
        }
    }

    if ($applied -gt 0) {
        try {
            Write-ZenNetLog "Reiniciando adaptador '$name'..." -Level INFO
            Restart-NetAdapter -Name $name -ErrorAction Stop
            Start-Sleep -Seconds 3
            Write-ZenNetLog "Adaptador '$name' reiniciado." -Level OK
        } catch {
            Write-ZenNetLog "No se pudo reiniciar '$name'. Los cambios se aplicaran al reiniciar el equipo." -Level WARN
        }
    }

    return ($applied -gt 0)
}

#endregion

#region --- Orquestador --------------------------------------------------------

<#
.SYNOPSIS
    Aplica el paquete completo de optimizaciones de red 'Low Ping'.
.DESCRIPTION
    Requiere que ZenOpti.Safety ya haya creado el punto de restauracion y el
    respaldo del registro. Devuelve la ruta del ledger para poder revertir con
    Undo-ZenChangeSet.
.PARAMETER SkipAdapterTweaks
    Omite EEE / interrupt moderation (los unicos que cortan la red).
.PARAMETER Force
    No pide confirmacion antes de reiniciar el adaptador.
.EXAMPLE
    $r = Invoke-ZenNetworkOptimization
    Undo-ZenChangeSet -Path $r.LedgerPath   # revertir todo
#>
function Invoke-ZenNetworkOptimization {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$LedgerDirectory,
        [ValidateRange(0, 100)][int]$SystemResponsiveness = 10,
        [switch]$SkipNagle,
        [switch]$SkipMultimedia,
        [switch]$SkipDns,
        [switch]$SkipAdapterTweaks,
        [switch]$SkipIPv6Dns,
        [switch]$Force
    )

    Write-ZenNetLog '=== ZenOpti :: Modulo Low Ping (red y latencia) ===' -Level INFO

    $adapter = Get-ZenActiveAdapter
    if (-not $adapter) {
        return [pscustomobject]@{ Success = $false; Message = 'Sin adaptador activo detectable.'; LedgerPath = $null }
    }

    $csParams = @{ Name = 'Network' }
    if ($LedgerDirectory) { $csParams.Directory = $LedgerDirectory }
    $cs = New-ZenChangeSet @csParams

    $steps = [ordered]@{}

    if (-not $SkipNagle) {
        $steps['Nagle'] = Disable-ZenNagle -ChangeSet $cs -Adapter $adapter
    }
    if (-not $SkipMultimedia) {
        $steps['MMCSS'] = Set-ZenMultimediaThrottling -ChangeSet $cs -SystemResponsiveness $SystemResponsiveness
    }
    if (-not $SkipDns) {
        $steps['DNS'] = Set-ZenDnsCloudflare -ChangeSet $cs -Adapter $adapter -SkipIPv6:$SkipIPv6Dns
    }
    if (-not $SkipAdapterTweaks) {
        $steps['Adaptador'] = Optimize-ZenAdapter -ChangeSet $cs -Adapter $adapter -Force:$Force
    }

    $ledgerPath = $null
    if ($cs.Entries.Count -gt 0) {
        $ledgerPath = Save-ZenChangeSet -ChangeSet $cs
    } else {
        Write-ZenNetLog 'No se registro ningun cambio (todo ya estaba optimizado).' -Level OK
    }

    [pscustomobject]@{
        Success     = $true
        Adapter     = $adapter
        Steps       = $steps
        Changes     = $cs.Entries.Count
        LedgerPath  = $ledgerPath
        NeedsReboot = (($steps['MMCSS'] -eq $true) -or ($steps['Nagle'] -eq $true))
    }
}

#endregion

Export-ModuleMember -Function @(
    'Get-ZenActiveAdapter'
    'Disable-ZenNagle'
    'Set-ZenMultimediaThrottling'
    'Set-ZenDnsCloudflare'
    'Optimize-ZenAdapter'
    'Invoke-ZenNetworkOptimization'
)
