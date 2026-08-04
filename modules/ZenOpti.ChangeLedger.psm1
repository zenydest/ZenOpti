#Requires -Version 5.1
<#
    ZenOpti - Ledger de Cambios (reversibilidad exacta)
    ---------------------------------------------------
    Resuelve la limitacion de 'reg import': fusiona claves, pero NO elimina
    valores que no existian al momento del respaldo. Aca cada cambio se
    registra individualmente con su estado previo -- incluida la AUSENCIA del
    valor -- de modo que Undo-ZenChangeSet puede borrarlo, no solo sobrescribirlo.

    Tipos de cambio soportados:
      Registry        -> valor de registro (con su RegistryValueKind original)
      Dns             -> servidores DNS de una interfaz (distingue DHCP vs estatico)
      AdapterProperty -> propiedad avanzada NDIS de un adaptador

    NOTA DE ENCODING: archivo en ASCII puro (ver ZenOpti.Safety.psm1).
#>

$ErrorActionPreference = 'Stop'

$script:ZenRoot = Join-Path $env:ProgramData 'ZenOpti'

function Write-ZenLedgerLog {
    param([string]$Message, [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO')
    if (Get-Command -Name 'Write-ZenLog' -ErrorAction SilentlyContinue) {
        Write-ZenLog -Message $Message -Level $Level
    } else {
        $color = @{ INFO = 'Gray'; OK = 'Green'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
        Write-Host ('[{0,-5}] {1}' -f $Level, $Message) -ForegroundColor $color
    }
}

#region --- Creacion y persistencia -------------------------------------------

<#
.SYNOPSIS
    Crea un nuevo conjunto de cambios (ledger) en memoria.
.PARAMETER Name
    Etiqueta del conjunto, p.ej. 'Network'.
.PARAMETER Directory
    Carpeta donde se guardara el JSON. Default: %ProgramData%\ZenOpti\ChangeSets
#>
function New-ZenChangeSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [string]$Directory = (Join-Path $script:ZenRoot 'ChangeSets')
    )

    if (-not (Test-Path -LiteralPath $Directory)) {
        New-Item -Path $Directory -ItemType Directory -Force | Out-Null
    }

    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'

    # Se arma con Add-Member y no con un literal [pscustomobject]@{...} porque
    # 'Entries' es un List[object], y este modulo esta en el camino critico de
    # TODA optimizacion: si el literal fallara con el ArgumentException de
    # colecciones, cada optimizacion moriria en el primer paso, justo despues de
    # que el usuario espero los minutos del respaldo. No vale el riesgo.
    $cs = New-Object -TypeName psobject
    $cs.PSObject.TypeNames.Insert(0, 'ZenOpti.ChangeSet')

    Add-Member -InputObject $cs -MemberType NoteProperty -Name 'SchemaVersion' -Value 1
    Add-Member -InputObject $cs -MemberType NoteProperty -Name 'Name'          -Value ([string]$Name)
    Add-Member -InputObject $cs -MemberType NoteProperty -Name 'CreatedUtc'    -Value ((Get-Date).ToUniversalTime().ToString('o'))
    Add-Member -InputObject $cs -MemberType NoteProperty -Name 'ComputerName'  -Value ([string]$env:COMPUTERNAME)
    Add-Member -InputObject $cs -MemberType NoteProperty -Name 'FilePath'      -Value (Join-Path $Directory ('{0}_{1}.json' -f $Name, $stamp))
    Add-Member -InputObject $cs -MemberType NoteProperty -Name 'Entries'       -Value (New-Object System.Collections.Generic.List[object])

    return $cs
}

<#
.SYNOPSIS
    Persiste el ledger a disco en JSON.
#>
function Save-ZenChangeSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [string]$Path
    )

    $target = if ($Path) { $Path } else { $ChangeSet.FilePath }
    $dir = Split-Path -Parent $target
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -Path $dir -ItemType Directory -Force | Out-Null
    }

    # '@($ChangeSet.Entries)' NO se puede usar aca: Entries es un
    # System.Collections.Generic.List[object] y '@($lista)' dentro de un literal
    # [pscustomobject]@{...} lanza "ArgumentException: los tipos de argumentos no
    # coinciden". El foreach lo aplana sin depender del tipo.
    $entriesArray = @()
    foreach ($e in $ChangeSet.Entries) { $entriesArray += $e }

    $payload = [pscustomobject]@{
        SchemaVersion = $ChangeSet.SchemaVersion
        Name          = $ChangeSet.Name
        CreatedUtc    = $ChangeSet.CreatedUtc
        SavedUtc      = (Get-Date).ToUniversalTime().ToString('o')
        ComputerName  = $ChangeSet.ComputerName
        Entries       = $entriesArray
    }
    $payload | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $target -Encoding UTF8
    Write-ZenLedgerLog "Ledger guardado ($($ChangeSet.Entries.Count) cambio(s)): $target" -Level OK
    $target
}

#endregion

#region --- Registro de cambios ------------------------------------------------

<#
.SYNOPSIS
    Escribe un valor de registro y anota su estado previo en el ledger.
.DESCRIPTION
    Si el valor no existia, lo marca con PreviousExisted=$false para que el
    undo lo ELIMINE en vez de restaurar un valor inventado.
    Si el valor ya tiene el contenido deseado, no escribe ni registra nada.
.PARAMETER Path
    Ruta del proveedor, p.ej. 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
.EXAMPLE
    Set-ZenRegistryValue -ChangeSet $cs -Path $p -Name 'TcpAckFrequency' -Value 1 -Type DWord
#>
function Set-ZenRegistryValue {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Value,
        [ValidateSet('String', 'ExpandString', 'Binary', 'DWord', 'MultiString', 'QWord')]
        [string]$Type = 'DWord',
        [string]$Reason
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        if (-not $PSCmdlet.ShouldProcess($Path, 'Crear clave de registro')) { return }
        New-Item -Path $Path -Force | Out-Null
        Write-ZenLedgerLog "Clave creada: $Path" -Level INFO
    }

    $previousExisted = $false
    $previousValue   = $null
    $previousType    = $null

    $key = Get-Item -LiteralPath $Path
    if ($key.GetValueNames() -contains $Name) {
        $previousExisted = $true
        $previousValue   = $key.GetValue($Name)
        $previousType    = [string]$key.GetValueKind($Name)
    }

    # Idempotencia: si ya esta en el valor deseado, no ensuciar el ledger.
    if ($previousExisted -and "$previousValue" -eq "$Value" -and $previousType -eq $Type) {
        Write-ZenLedgerLog "Sin cambios (ya estaba en $Value): $Path\$Name" -Level INFO
        return
    }

    if (-not $PSCmdlet.ShouldProcess("$Path\$Name", "Establecer en $Value")) { return }

    Set-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -Type $Type -Force

    $ChangeSet.Entries.Add([pscustomobject]@{
        Kind            = 'Registry'
        Target          = $Path
        Name            = $Name
        PreviousExisted = $previousExisted
        PreviousValue   = $previousValue
        PreviousType    = $previousType
        NewValue        = $Value
        NewType         = $Type
        Reason          = $Reason
        TimestampUtc    = (Get-Date).ToUniversalTime().ToString('o')
    })

    # OJO: el operador -f llama a ToString(), asi que un valor REG_MULTI_SZ
    # (string[]) se registraba como 'System.Object[]'. Un log de auditoria que no
    # dice que se escribio no sirve. La interpolacion "$x" une los elementos.
    $prevText = '(ausente)'
    if ($previousExisted) { $prevText = "$previousValue" }
    $newText = "$Value"

    Write-ZenLedgerLog ("{0}\{1}: {2} -> {3}" -f $Path, $Name, $prevText, $newText) -Level OK
}

<#
.SYNOPSIS
    Anota en el ledger un cambio que no es de registro (DNS, propiedad NDIS).
.DESCRIPTION
    El cambio real lo aplica el llamador; esta funcion solo lo hace reversible.
#>
function Register-ZenChange {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$ChangeSet,
        [Parameter(Mandatory)]
        [ValidateSet('Dns', 'AdapterProperty', 'PagefileAuto', 'ScheduledTask', 'Service',
                     'FileQuarantine', 'SystemSetting')]
        [string]$Kind,
        [Parameter(Mandatory)][string]$Target,
        [string]$Name,
        $PreviousValue,
        $NewValue,
        [hashtable]$Extra,
        [string]$Reason
    )

    $entry = [ordered]@{
        Kind            = $Kind
        Target          = $Target
        Name            = $Name
        PreviousExisted = $true
        PreviousValue   = $PreviousValue
        NewValue        = $NewValue
        Reason          = $Reason
        TimestampUtc    = (Get-Date).ToUniversalTime().ToString('o')
    }
    if ($Extra) { foreach ($k in $Extra.Keys) { $entry[$k] = $Extra[$k] } }

    $ChangeSet.Entries.Add([pscustomobject]$entry)
}

#endregion

#region --- Reversion ----------------------------------------------------------

<#
.SYNOPSIS
    Deshace un conjunto de cambios, en orden inverso al que se aplicaron.
.DESCRIPTION
    Registry        -> restaura el valor y su tipo original; si no existia, lo BORRA.
    Dns             -> vuelve a DHCP si asi estaba, o restaura la lista estatica.
    AdapterProperty -> restaura el RegistryValue original del keyword NDIS.
.PARAMETER Path
    Ruta al JSON del ledger.
.EXAMPLE
    Undo-ZenChangeSet -Path 'C:\ProgramData\ZenOpti\ChangeSets\Network_20260728_141500.json'
#>
function Undo-ZenChangeSet {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$IgnoreComputerMismatch
    )

    if (-not (Test-Path -LiteralPath $Path)) { throw "No se encontro el ledger: $Path" }

    $ledger = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json

    if ($ledger.ComputerName -ne $env:COMPUTERNAME -and -not $IgnoreComputerMismatch) {
        throw "El ledger se genero en otro equipo ($($ledger.ComputerName)). Use -IgnoreComputerMismatch si esta seguro."
    }

    $entries = @($ledger.Entries)
    [array]::Reverse($entries)

    $undone = 0
    $failed = 0
    $adaptersToRestart = New-Object System.Collections.Generic.HashSet[string]

    foreach ($e in $entries) {
        try {
            switch ($e.Kind) {

                'Registry' {
                    # OJO: 'continue' dentro de un switch afecta al switch, no al
                    # foreach. Se usa if/else explicito para evitar ambiguedad.
                    if (-not (Test-Path -LiteralPath $e.Target)) {
                        Write-ZenLedgerLog "Clave ausente, nada que revertir: $($e.Target)" -Level WARN
                    }
                    elseif ($e.PreviousExisted) {
                        if ($PSCmdlet.ShouldProcess("$($e.Target)\$($e.Name)", "Restaurar a $($e.PreviousValue)")) {
                            $kind = if ($e.PreviousType) { $e.PreviousType } else { 'DWord' }
                            Set-ItemProperty -LiteralPath $e.Target -Name $e.Name -Value $e.PreviousValue -Type $kind -Force
                            Write-ZenLedgerLog "Restaurado: $($e.Target)\$($e.Name) = $($e.PreviousValue)" -Level OK
                            $undone++
                        }
                    } else {
                        if ($PSCmdlet.ShouldProcess("$($e.Target)\$($e.Name)", 'Eliminar valor (no existia antes)')) {
                            Remove-ItemProperty -LiteralPath $e.Target -Name $e.Name -ErrorAction SilentlyContinue
                            Write-ZenLedgerLog "Eliminado (no existia): $($e.Target)\$($e.Name)" -Level OK
                            $undone++
                        }
                    }
                }

                'Dns' {
                    $idx = [int]$e.Target
                    if ($PSCmdlet.ShouldProcess("InterfaceIndex $idx", 'Restaurar servidores DNS')) {
                        if ($e.PreviousWasDhcp) {
                            Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses
                            Write-ZenLedgerLog "DNS de la interfaz $idx devueltos a DHCP." -Level OK
                        } else {
                            $servers = @($e.PreviousValue) | Where-Object { $_ }
                            if ($servers.Count) {
                                Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses $servers
                                Write-ZenLedgerLog "DNS de la interfaz $idx restaurados: $($servers -join ', ')" -Level OK
                            } else {
                                Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses
                                Write-ZenLedgerLog "DNS de la interfaz $idx reseteados (lista previa vacia)." -Level OK
                            }
                        }
                        $undone++
                    }
                }

                'AdapterProperty' {
                    if ($PSCmdlet.ShouldProcess("$($e.Target) / $($e.Name)", "Restaurar a $($e.PreviousValue)")) {
                        Set-NetAdapterAdvancedProperty -Name $e.Target -RegistryKeyword $e.Name `
                            -RegistryValue $e.PreviousValue -NoRestart -ErrorAction Stop
                        [void]$adaptersToRestart.Add($e.Target)
                        Write-ZenLedgerLog "Propiedad restaurada: $($e.Target) / $($e.Name) = $($e.PreviousValue)" -Level OK
                        $undone++
                    }
                }

                'PagefileAuto' {
                    # Se restaura DESPUES de PagingFiles porque el undo recorre en
                    # orden inverso: si vuelve a quedar en automatico, Windows
                    # ignora PagingFiles, que es exactamente el estado original.
                    if ($PSCmdlet.ShouldProcess('Win32_ComputerSystem', "AutomaticManagedPagefile = $($e.PreviousValue)")) {
                        $cs = Get-CimInstance -ClassName Win32_ComputerSystem
                        Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = [bool]$e.PreviousValue } -ErrorAction Stop
                        Write-ZenLedgerLog "Pagefile automatico restaurado a: $($e.PreviousValue)" -Level OK
                        $undone++
                    }
                }

                'Service' {
                    # Defensa en profundidad: aunque ZenOpti.Services ya normaliza
                    # antes de registrar, un ledger viejo o escrito a mano podria
                    # traer 'Auto' crudo, que Set-Service rechaza por validacion.
                    $startType = "$($e.PreviousValue)"
                    if (Get-Command -Name 'ConvertTo-ZenStartupType' -ErrorAction SilentlyContinue) {
                        $startType = ConvertTo-ZenStartupType -StartMode $startType
                    } elseif ($startType -eq 'Auto') {
                        $startType = 'Automatic'
                    }
                    if ($PSCmdlet.ShouldProcess($e.Target, "Restaurar StartupType a $startType")) {
                        Set-Service -Name $e.Target -StartupType $startType -ErrorAction Stop
                        # Si estaba corriendo antes, se vuelve a levantar.
                        if ($e.PreviousStatus -eq 'Running') {
                            try { Start-Service -Name $e.Target -ErrorAction Stop }
                            catch { Write-ZenLedgerLog "Servicio '$($e.Target)' restaurado pero no se pudo iniciar: $($_.Exception.Message)" -Level WARN }
                        }
                        Write-ZenLedgerLog "Servicio '$($e.Target)' restaurado a $startType." -Level OK
                        $undone++
                    }
                }

                'SystemSetting' {
                    # Ajustes que no viven en el registro. El campo Domain decide
                    # como revertir. NO se guarda un comando arbitrario en el
                    # ledger a proposito: un JSON editable que ejecute comandos
                    # seria una puerta trasera. Solo dominios conocidos.
                    $dominio = "$($e.Domain)"
                    $ajuste  = "$($e.Name)"
                    $previo  = "$($e.PreviousValue)"

                    if ($PSCmdlet.ShouldProcess("$dominio/$ajuste", "Restaurar a '$previo'")) {
                        switch ($dominio) {
                            'Bcd' {
                                if ($previo -eq '(ausente)') {
                                    $null = & "$env:SystemRoot\System32\bcdedit.exe" /deletevalue $ajuste 2>&1
                                } else {
                                    $null = & "$env:SystemRoot\System32\bcdedit.exe" /set $ajuste $previo 2>&1
                                }
                                Write-ZenLedgerLog "BCD '$ajuste' restaurado a '$previo'. Requiere reinicio." -Level OK
                                $undone++
                            }
                            'NetTcp' {
                                Set-NetTCPSetting -SettingName 'Internet' -AutoTuningLevelLocal $previo -ErrorAction Stop
                                Write-ZenLedgerLog "Autotuning de TCP restaurado a '$previo'." -Level OK
                                $undone++
                            }
                            'PowerScheme' {
                                $null = & "$env:SystemRoot\System32\powercfg.exe" /setactive $previo 2>&1
                                Write-ZenLedgerLog "Plan de energia restaurado: $previo" -Level OK
                                $undone++
                            }
                            'PowerValue' {
                                # Name viene como 'SUBGRUPO|AJUSTE'
                                $partes = $ajuste -split '\|', 2
                                if ($partes.Count -eq 2) {
                                    $null = & "$env:SystemRoot\System32\powercfg.exe" /setacvalueindex SCHEME_CURRENT $partes[0] $partes[1] $previo 2>&1
                                    $null = & "$env:SystemRoot\System32\powercfg.exe" /setactive SCHEME_CURRENT 2>&1
                                    Write-ZenLedgerLog "Valor de energia '$ajuste' restaurado a $previo." -Level OK
                                    $undone++
                                }
                            }
                            default {
                                Write-ZenLedgerLog "Dominio de ajuste desconocido: '$dominio'. Omitido por seguridad." -Level WARN
                            }
                        }
                    }
                }

                'FileQuarantine' {
                    # El ledger NO guarda los archivos: guarda la carpeta de
                    # cuarentena, y adentro hay un manifiesto con el destino
                    # original de cada uno. Es la unica forma de revertir un
                    # borrado, y por eso solo aplica a lo que se movio en vez
                    # de eliminarse.
                    $manifiesto = Join-Path $e.Target 'quarantine-manifest.json'
                    if (-not (Test-Path -LiteralPath $manifiesto)) {
                        Write-ZenLedgerLog "No se encontro el manifiesto de cuarentena en '$($e.Target)'. Nada que restaurar." -Level WARN
                    }
                    elseif ($PSCmdlet.ShouldProcess($e.Target, 'Restaurar archivos en cuarentena')) {
                        $q = Get-Content -LiteralPath $manifiesto -Raw -Encoding UTF8 | ConvertFrom-Json
                        $vueltos = 0; $fallidos = 0
                        foreach ($item in @($q.Items)) {
                            try {
                                $destinoDir = Split-Path -Parent $item.Original
                                if ($destinoDir -and -not (Test-Path -LiteralPath $destinoDir)) {
                                    New-Item -Path $destinoDir -ItemType Directory -Force | Out-Null
                                }
                                if (Test-Path -LiteralPath $item.Quarantined) {
                                    Move-Item -LiteralPath $item.Quarantined -Destination $item.Original -Force -ErrorAction Stop
                                    $vueltos++
                                }
                            } catch { $fallidos++ }
                        }
                        Write-ZenLedgerLog "Cuarentena restaurada: $vueltos archivo(s), $fallidos fallo(s)." -Level OK
                        if ($fallidos -eq 0) {
                            Remove-Item -LiteralPath $e.Target -Recurse -Force -ErrorAction SilentlyContinue
                        }
                        $undone++
                    }
                }

                'ScheduledTask' {
                    if ($PSCmdlet.ShouldProcess($e.Target, "Restaurar estado: $($e.PreviousValue)")) {
                        $parts = $e.Target -split '\|', 2
                        $taskPath = $parts[0]
                        $taskName = $parts[1]
                        if ("$($e.PreviousValue)" -eq 'Disabled') {
                            Disable-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction Stop | Out-Null
                        } else {
                            Enable-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction Stop | Out-Null
                        }
                        Write-ZenLedgerLog "Tarea '$taskName' restaurada a: $($e.PreviousValue)" -Level OK
                        $undone++
                    }
                }

                default {
                    Write-ZenLedgerLog "Tipo de cambio desconocido: $($e.Kind). Omitido." -Level WARN
                }
            }
        }
        catch {
            Write-ZenLedgerLog "Fallo al revertir $($e.Kind) $($e.Target)\$($e.Name): $($_.Exception.Message)" -Level ERROR
            $failed++
        }
    }

    # Un solo reinicio por adaptador, al final.
    foreach ($adapter in $adaptersToRestart) {
        try {
            Write-ZenLedgerLog "Reiniciando adaptador '$adapter' para aplicar la reversion..." -Level INFO
            Restart-NetAdapter -Name $adapter -ErrorAction Stop
        } catch {
            Write-ZenLedgerLog "No se pudo reiniciar '$adapter': $($_.Exception.Message)" -Level WARN
        }
    }

    Clear-DnsClientCache -ErrorAction SilentlyContinue

    [pscustomobject]@{
        LedgerPath = $Path
        Undone     = $undone
        Failed     = $failed
        Total      = $entries.Count
    }
}

<#
.SYNOPSIS
    Lista los ledgers disponibles, del mas reciente al mas antiguo.
#>
function Get-ZenChangeSet {
    [CmdletBinding()]
    param([string]$Directory = (Join-Path $script:ZenRoot 'ChangeSets'))

    if (-not (Test-Path -LiteralPath $Directory)) { return @() }

    Get-ChildItem -LiteralPath $Directory -Filter '*.json' |
        Sort-Object LastWriteTime -Descending |
        ForEach-Object {
            $j = $null
            try { $j = Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }

            # Valores resueltos antes del literal: un 'if' como valor dentro de
            # un hashtable es fragil y falla con un ArgumentException que no
            # indica la causa. Ver New-ZenSnapshot en ZenOpti.Diagnostics.
            $sName    = $_.BaseName
            $sCreated = $null
            $sChanges = 0
            if ($j) {
                $sName    = $j.Name
                $sCreated = $j.CreatedUtc
                $sChanges = @($j.Entries).Count
            }

            [pscustomobject]@{
                Name       = $sName
                CreatedUtc = $sCreated
                Changes    = $sChanges
                Path       = $_.FullName
            }
        }
}

#endregion

Export-ModuleMember -Function @(
    'New-ZenChangeSet'
    'Save-ZenChangeSet'
    'Set-ZenRegistryValue'
    'Register-ZenChange'
    'Undo-ZenChangeSet'
    'Get-ZenChangeSet'
)
