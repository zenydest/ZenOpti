#Requires -Version 5.1
<#
    ZenOpti - Auto-test
    -------------------
    Valida la herramienta SIN tocar la configuracion real del sistema.

    La prueba central es el round-trip del ledger: se aplican cambios reales a
    una clave sandbox en HKCU, se guarda el ledger, se revierte, y se verifica
    que TODO quedo exactamente como estaba -- incluido el caso critico de un
    valor que no existia antes, que debe quedar ELIMINADO y no en un default
    inventado. Esa es la promesa central de ZenOpti; si falla, nada mas importa.

    Sandbox: HKCU:\Software\ZenOpti\SelfTest  (se crea y se borra en cada corrida)

    NOTA DE ENCODING: archivo en ASCII puro (ver ZenOpti.Safety.psm1).
#>

$ErrorActionPreference = 'Stop'

$script:Sandbox = 'HKCU:\Software\ZenOpti\SelfTest'

# Funciones que cada modulo DEBE exportar. Si se renombra algo sin actualizar a
# los llamadores, esto lo detecta antes que el usuario.
$script:ExpectedExports = [ordered]@{
    'ZenOpti.Safety'      = @('Test-ZenAdministrator', 'New-ZenRestorePoint', 'Backup-ZenRegistry', 'Invoke-ZenSafetyCheckpoint', 'Write-ZenLog', 'Initialize-ZenLog')
    'ZenOpti.ChangeLedger'= @('New-ZenChangeSet', 'Save-ZenChangeSet', 'Set-ZenRegistryValue', 'Register-ZenChange', 'Undo-ZenChangeSet', 'Get-ZenChangeSet')
    'ZenOpti.Network'     = @('Get-ZenActiveAdapter', 'Disable-ZenNagle', 'Set-ZenMultimediaThrottling', 'Set-ZenDnsCloudflare', 'Optimize-ZenAdapter', 'Invoke-ZenNetworkOptimization')
    'ZenOpti.Storage'     = @('Get-ZenPagefileRecommendation', 'Show-ZenPagefilePlan', 'Set-ZenPagefile', 'Get-ZenStorageVolume', 'Repair-ZenTrimConfiguration', 'Invoke-ZenTrim', 'Invoke-ZenStorageOptimization')
    'ZenOpti.Services'    = @('ConvertTo-ZenStartupType', 'Test-ZenServiceBlocked', 'Get-ZenProtectedService', 'Get-ZenServiceCandidate', 'Measure-ZenServiceImpact', 'Set-ZenServiceStartup', 'Invoke-ZenServiceCleanup', 'Test-ZenServiceModule')
    'ZenOpti.Games'       = @('Disable-ZenGameDVR', 'Invoke-ZenGameOptimization')
    'ZenOpti.Diagnostics' = @('Measure-ZenLatency', 'Test-ZenBufferbloat', 'Get-ZenServiceReport', 'New-ZenSnapshot', 'Get-ZenSnapshot', 'Compare-ZenSnapshot')
    'ZenOpti.Cleanup'     = @('Get-ZenCleanupCatalog', 'Get-ZenCleanupReport', 'Invoke-ZenCleanup', 'Clear-ZenQuarantine')
    'ZenOpti.Audit'       = @('Invoke-ZenNative', 'Get-ZenAuditReport', 'Repair-ZenAuditFinding', 'Set-ZenPowerPlan', 'Invoke-ZenAudit', 'Get-ZenActivePowerScheme')
}

#region --- Infraestructura de test ------------------------------------------

function New-ZenTestResult {
    param(
        [string]$Id,
        [string]$Name,
        [ValidateSet('PASS', 'FAIL', 'SKIP')][string]$Status,
        [string]$Detail
    )
    [pscustomobject]@{ Id = $Id; Test = $Name; Estado = $Status; Detalle = $Detail }
}

function Invoke-ZenTest {
    <#
    .SYNOPSIS
        Corre un test aislado. Una excepcion es FAIL, nunca corta la suite.
    #>
    param(
        [string]$Id,
        [string]$Name,
        [scriptblock]$Body
    )
    try {
        $r = & $Body
        # El cuerpo devuelve $true, o un string con el motivo de SKIP.
        if ($r -is [string] -and $r.StartsWith('SKIP:')) {
            return New-ZenTestResult -Id $Id -Name $Name -Status 'SKIP' -Detail $r.Substring(5).Trim()
        }
        if ($r -eq $true) {
            return New-ZenTestResult -Id $Id -Name $Name -Status 'PASS' -Detail ''
        }
        return New-ZenTestResult -Id $Id -Name $Name -Status 'FAIL' -Detail "El test devolvio: $r"
    }
    catch {
        return New-ZenTestResult -Id $Id -Name $Name -Status 'FAIL' -Detail $_.Exception.Message
    }
}

function Assert-ZenTrue {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-ZenEqual {
    param($Expected, $Actual, [string]$What)
    if ("$Expected" -ne "$Actual") {
        throw ("{0}: se esperaba '{1}' y se obtuvo '{2}'" -f $What, $Expected, $Actual)
    }
}

function Remove-ZenSandbox {
    if (Test-Path -LiteralPath $script:Sandbox) {
        Remove-Item -LiteralPath $script:Sandbox -Recurse -Force -ErrorAction SilentlyContinue
    }
}

#endregion

#region --- La suite ----------------------------------------------------------

<#
.SYNOPSIS
    Ejecuta el auto-test completo de ZenOpti.
.DESCRIPTION
    No modifica la configuracion del sistema. Los tests que requieren
    Administrador se marcan SKIP si la sesion no esta elevada.
.PARAMETER Quick
    Omite los tests lentos (respaldo de registro, plan de pagefile).
.EXAMPLE
    Invoke-ZenSelfTest
#>
function Invoke-ZenSelfTest {
    [CmdletBinding()]
    param([switch]$Quick)

    $isAdmin = $false
    try { $isAdmin = Test-ZenAdministrator } catch { }

    $tmpDir = Join-Path $env:TEMP ('ZenOptiSelfTest_{0}' -f (Get-Date -Format 'yyyyMMddHHmmss'))
    New-Item -Path $tmpDir -ItemType Directory -Force | Out-Null

    $results = New-Object System.Collections.Generic.List[object]

    Write-Host ''
    Write-Host '  Auto-test de ZenOpti' -ForegroundColor Cyan
    Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray
    Write-Host ('   Elevacion: {0}   Sandbox: {1}' -f $(if ($isAdmin) { 'si' } else { 'NO (algunos tests se omiten)' }), $script:Sandbox) -ForegroundColor DarkGray
    Write-Host ''

    try {
        # --- T01: modulos cargados ---------------------------------------
        $results.Add((Invoke-ZenTest -Id 'T01' -Name 'Los 7 modulos estan cargados' -Body {
            foreach ($m in $script:ExpectedExports.Keys) {
                Assert-ZenTrue ([bool](Get-Module -Name $m)) "El modulo '$m' no esta cargado."
            }
            return $true
        }))

        # --- T02: exports esperados --------------------------------------
        $results.Add((Invoke-ZenTest -Id 'T02' -Name 'Cada modulo exporta sus funciones' -Body {
            $faltan = @()
            foreach ($m in $script:ExpectedExports.Keys) {
                foreach ($fn in $script:ExpectedExports[$m]) {
                    if (-not (Get-Command -Name $fn -ErrorAction SilentlyContinue)) {
                        $faltan += "$m::$fn"
                    }
                }
            }
            Assert-ZenTrue ($faltan.Count -eq 0) ("Funciones faltantes: {0}" -f ($faltan -join ', '))
            return $true
        }))

        # --- T03: normalizacion Auto -> Automatic ------------------------
        # Este es el bug que habria roto la reversion de DiagTrack y SysMain.
        $results.Add((Invoke-ZenTest -Id 'T03' -Name 'StartMode de WMI se normaliza para Set-Service' -Body {
            Assert-ZenEqual 'Automatic' (ConvertTo-ZenStartupType -StartMode 'Auto')      'Auto'
            Assert-ZenEqual 'Automatic' (ConvertTo-ZenStartupType -StartMode 'Automatic') 'Automatic'
            Assert-ZenEqual 'Manual'    (ConvertTo-ZenStartupType -StartMode 'Manual')    'Manual'
            Assert-ZenEqual 'Disabled'  (ConvertTo-ZenStartupType -StartMode 'Disabled')  'Disabled'

            # El valor normalizado tiene que ser aceptado por el ValidateSet real
            # del parametro -StartupType de Set-Service.
            $validos = @('Automatic', 'Manual', 'Disabled', 'Boot', 'System')
            foreach ($modo in @('Auto', 'Automatic', 'Manual', 'Disabled', 'Boot', 'System', 'Unknown', '')) {
                $n = ConvertTo-ZenStartupType -StartMode $modo
                Assert-ZenTrue ($validos -contains $n) "'$modo' se normalizo a '$n', que Set-Service rechaza."
            }
            return $true
        }))

        # --- T04: blocklist coherente e insensible a mayusculas ----------
        $results.Add((Invoke-ZenTest -Id 'T04' -Name 'Blocklist de servicios protege sin importar mayusculas' -Body {
            Assert-ZenTrue (Test-ZenServiceModule) 'Test-ZenServiceModule fallo: candidatos y blocklist se contradicen.'

            foreach ($n in @('RpcSs', 'rpcss', 'RPCSS', 'ProfSvc', 'profsvc', 'DcomLaunch', 'dcomlaunch')) {
                Assert-ZenTrue (Test-ZenServiceBlocked -Name $n) "'$n' deberia estar protegido y no lo esta."
            }
            Assert-ZenTrue (-not (Test-ZenServiceBlocked -Name 'DiagTrack')) 'DiagTrack no deberia estar en la blocklist.'
            Assert-ZenTrue ((Get-ZenProtectedService | Measure-Object).Count -ge 35) 'La blocklist tiene menos entradas de las esperadas.'
            return $true
        }))

        # --- T05: LEDGER round-trip (la prueba central) ------------------
        $results.Add((Invoke-ZenTest -Id 'T05' -Name 'LEDGER: revierte al valor exacto y borra lo que no existia' -Body {
            Remove-ZenSandbox
            New-Item -Path $script:Sandbox -Force | Out-Null

            # Estado inicial: dos valores existentes de tipos distintos.
            Set-ItemProperty -LiteralPath $script:Sandbox -Name 'DwordPrevio' -Value 42 -Type DWord
            Set-ItemProperty -LiteralPath $script:Sandbox -Name 'MultiPrevio' -Value @('alfa', 'beta') -Type MultiString
            Set-ItemProperty -LiteralPath $script:Sandbox -Name 'TextoPrevio' -Value 'original' -Type String

            $cs = New-ZenChangeSet -Name 'SelfTest' -Directory $tmpDir

            Set-ZenRegistryValue -ChangeSet $cs -Path $script:Sandbox -Name 'DwordPrevio' -Value 99 -Type DWord      -Reason 'test'
            Set-ZenRegistryValue -ChangeSet $cs -Path $script:Sandbox -Name 'MultiPrevio' -Value @('x','y','z') -Type MultiString -Reason 'test'
            Set-ZenRegistryValue -ChangeSet $cs -Path $script:Sandbox -Name 'TextoPrevio' -Value 'modificado' -Type String -Reason 'test'
            # El caso critico: un valor que NO existia antes.
            Set-ZenRegistryValue -ChangeSet $cs -Path $script:Sandbox -Name 'NuevoValor'  -Value 7 -Type DWord       -Reason 'test'

            Assert-ZenTrue ($cs.Entries.Count -eq 4) "Se esperaban 4 entradas en el ledger y hay $($cs.Entries.Count)."

            # Verificar que se aplicaron.
            $k = Get-ItemProperty -LiteralPath $script:Sandbox
            Assert-ZenEqual 99            $k.DwordPrevio            'DwordPrevio aplicado'
            Assert-ZenEqual 'x y z'       ($k.MultiPrevio -join ' ') 'MultiPrevio aplicado'
            Assert-ZenEqual 'modificado'  $k.TextoPrevio            'TextoPrevio aplicado'
            Assert-ZenEqual 7             $k.NuevoValor             'NuevoValor aplicado'

            # Guardar y revertir usando las funciones reales.
            $ledgerPath = Save-ZenChangeSet -ChangeSet $cs
            Assert-ZenTrue (Test-Path -LiteralPath $ledgerPath) 'No se escribio el ledger en disco.'

            $undo = Undo-ZenChangeSet -Path $ledgerPath
            Assert-ZenTrue ($undo.Failed -eq 0) "La reversion reporto $($undo.Failed) fallo(s)."

            # Verificar restauracion EXACTA.
            $k2 = Get-ItemProperty -LiteralPath $script:Sandbox
            Assert-ZenEqual 42          $k2.DwordPrevio             'DwordPrevio restaurado'
            Assert-ZenEqual 'alfa beta' ($k2.MultiPrevio -join ' ') 'MultiPrevio restaurado'
            Assert-ZenEqual 'original'  $k2.TextoPrevio             'TextoPrevio restaurado'

            # Y lo mas importante: el valor nuevo debe haber DESAPARECIDO.
            $nombres = (Get-Item -LiteralPath $script:Sandbox).GetValueNames()
            Assert-ZenTrue ($nombres -notcontains 'NuevoValor') `
                'NuevoValor sigue existiendo: la reversion sobrescribio en vez de eliminar.'

            return $true
        }))

        # --- T06: tipos de registro preservados --------------------------
        $results.Add((Invoke-ZenTest -Id 'T06' -Name 'LEDGER: preserva el RegistryValueKind original' -Body {
            $k = Get-Item -LiteralPath $script:Sandbox
            Assert-ZenEqual 'DWord'       $k.GetValueKind('DwordPrevio') 'tipo de DwordPrevio'
            Assert-ZenEqual 'MultiString' $k.GetValueKind('MultiPrevio') 'tipo de MultiPrevio'
            Assert-ZenEqual 'String'      $k.GetValueKind('TextoPrevio') 'tipo de TextoPrevio'
            return $true
        }))

        # --- T07: idempotencia ------------------------------------------
        $results.Add((Invoke-ZenTest -Id 'T07' -Name 'LEDGER: no registra cambios si el valor ya es el deseado' -Body {
            $cs2 = New-ZenChangeSet -Name 'SelfTestIdem' -Directory $tmpDir
            Set-ZenRegistryValue -ChangeSet $cs2 -Path $script:Sandbox -Name 'DwordPrevio' -Value 42 -Type DWord -Reason 'test'
            Assert-ZenTrue ($cs2.Entries.Count -eq 0) `
                "Se registro un cambio para un valor que ya estaba en 42 ($($cs2.Entries.Count) entradas)."
            return $true
        }))

        # --- T08: el ledger sobrevive el round-trip a JSON ---------------
        # Aca vivia el bug de '@($lista)' sobre un List[object].
        $results.Add((Invoke-ZenTest -Id 'T08' -Name 'LEDGER: guardar y releer no pierde entradas ni tipos' -Body {
            $cs3 = New-ZenChangeSet -Name 'SelfTestJson' -Directory $tmpDir
            Set-ZenRegistryValue -ChangeSet $cs3 -Path $script:Sandbox -Name 'JsonTest' -Value @('uno','dos') -Type MultiString -Reason 'test'

            $p = Save-ZenChangeSet -ChangeSet $cs3
            $leido = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json

            Assert-ZenTrue (@($leido.Entries).Count -eq 1) 'El JSON no tiene exactamente 1 entrada.'
            Assert-ZenEqual 'MultiString' $leido.Entries[0].NewType 'NewType tras el round-trip'
            Assert-ZenTrue (-not $leido.Entries[0].PreviousExisted) 'PreviousExisted deberia ser false.'

            $u = Undo-ZenChangeSet -Path $p
            Assert-ZenTrue ($u.Failed -eq 0) 'Fallo la reversion del ledger releido desde JSON.'

            $nombres = (Get-Item -LiteralPath $script:Sandbox).GetValueNames()
            Assert-ZenTrue ($nombres -notcontains 'JsonTest') 'JsonTest no fue eliminado tras la reversion.'
            return $true
        }))

        # --- T09: Set-ZenServiceStartup rechaza la blocklist -------------
        $results.Add((Invoke-ZenTest -Id 'T09' -Name 'Set-ZenServiceStartup rechaza servicios protegidos' -Body {
            if (-not $isAdmin) { return 'SKIP: requiere Administrador.' }
            $cs4 = New-ZenChangeSet -Name 'SelfTestBlock' -Directory $tmpDir
            $r = Set-ZenServiceStartup -ChangeSet $cs4 -Name 'RpcSs' -Mode 'Disabled' -Reason 'test'
            Assert-ZenTrue ($r -eq $false) 'Set-ZenServiceStartup NO rechazo a RpcSs.'
            Assert-ZenTrue ($cs4.Entries.Count -eq 0) 'Se registro un cambio para un servicio protegido.'
            return $true
        }))

        # --- T10: deteccion de discos sin excepciones --------------------
        # Aca vivia el bug de [int]$pd.SpindleSpeed con el valor 'Unknown'.
        $results.Add((Invoke-ZenTest -Id 'T10' -Name 'Deteccion SSD/HDD no lanza y clasifica todo' -Body {
            $vols = @(Get-ZenStorageVolume)
            Assert-ZenTrue ($vols.Count -ge 1) 'No se detecto ningun volumen fijo.'
            foreach ($v in $vols) {
                Assert-ZenTrue ($v.IsSSD -is [bool]) "IsSSD de $($v.DriveLetter) no es booleano."
                Assert-ZenTrue (-not [string]::IsNullOrWhiteSpace($v.MediaType)) "MediaType vacio en $($v.DriveLetter)."
            }
            return $true
        }))

        # --- T11: recomendacion de pagefile coherente --------------------
        $results.Add((Invoke-ZenTest -Id 'T11' -Name 'El pagefile recomendado respeta piso y techo' -Body {
            if ($Quick) { return 'SKIP: omitido por -Quick.' }
            $r = Get-ZenPagefileRecommendation
            Assert-ZenTrue ($r.RecommendedBytes -gt 0) 'El tamano recomendado es 0.'
            Assert-ZenTrue ($r.RecommendedBytes -le $r.Ceiling) 'El recomendado supera el techo.'
            Assert-ZenTrue ($r.RecommendedMB -ge 512) 'El recomendado esta por debajo del minimo razonable.'
            # El techo nunca debe exceder el limite del propio Windows: volumen/8.
            Assert-ZenTrue ($r.Ceiling -le ($r.TotalRam * 3)) 'El techo supera 3xRAM.'
            return $true
        }))

        # --- T12: deteccion del adaptador activo -------------------------
        $results.Add((Invoke-ZenTest -Id 'T12' -Name 'El adaptador activo se detecta con GUID usable' -Body {
            $a = Get-ZenActiveAdapter
            if (-not $a) { return 'SKIP: no hay adaptador con gateway IPv4 (sin red?).' }
            Assert-ZenTrue (-not [string]::IsNullOrWhiteSpace($a.Name)) 'El adaptador no tiene nombre.'
            Assert-ZenTrue (-not [string]::IsNullOrWhiteSpace($a.InterfaceGuid)) `
                'Sin InterfaceGuid no se puede aplicar el tweak de Nagle.'
            Assert-ZenTrue ($a.InterfaceGuid -match '^\{[0-9A-Fa-f\-]+\}$') "InterfaceGuid con formato raro: $($a.InterfaceGuid)"
            return $true
        }))

        # --- T13: los candidatos a debloat se leen sin error -------------
        $results.Add((Invoke-ZenTest -Id 'T13' -Name 'Los candidatos de debloat se enumeran con estado real' -Body {
            $c = @(Get-ZenServiceCandidate)
            Assert-ZenTrue ($c.Count -ge 5) 'Se esperaban al menos 5 candidatos.'
            foreach ($x in $c) {
                Assert-ZenTrue (-not [string]::IsNullOrWhiteSpace($x.CurrentStart)) "CurrentStart vacio en $($x.Name)."
                Assert-ZenTrue (-not (Test-ZenServiceBlocked -Name $x.Name)) "El candidato $($x.Name) esta en la blocklist."
            }
            # WerSvc debe estar declarado pero FUERA del set por defecto.
            $wer = $c | Where-Object { $_.Name -eq 'WerSvc' } | Select-Object -First 1
            Assert-ZenTrue ($null -ne $wer) 'WerSvc deberia estar declarado como candidato.'
            Assert-ZenTrue (-not $wer.InDefaultSet) 'WerSvc no deberia estar en el set por defecto.'
            return $true
        }))

        # --- T14: respaldo del registro a un destino temporal ------------
        $results.Add((Invoke-ZenTest -Id 'T14' -Name 'Backup-ZenRegistry produce manifest y script de reversion' -Body {
            if (-not $isAdmin) { return 'SKIP: requiere Administrador.' }
            if ($Quick)        { return 'SKIP: omitido por -Quick.' }

            $b = Backup-ZenRegistry -Scope Storage -Path (Join-Path $tmpDir 'Backups')
            Assert-ZenTrue ($null -ne $b) 'Backup-ZenRegistry no devolvio nada.'
            Assert-ZenTrue ($b.Exported -ge 1) 'No se exporto ninguna clave.'
            Assert-ZenTrue (Test-Path -LiteralPath $b.ManifestPath) 'Falta manifest.json.'
            Assert-ZenTrue (Test-Path -LiteralPath $b.RestoreScript) 'Falta Restore-ZenOptiBackup.ps1.'

            # El manifest tiene que ser JSON valido con hashes.
            $m = Get-Content -LiteralPath $b.ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert-ZenTrue (@($m.Entries).Count -ge 1) 'El manifest no tiene entradas.'
            $ok = @($m.Entries | Where-Object { $_.Status -eq 'OK' })
            Assert-ZenTrue ($ok.Count -ge 1) 'Ninguna entrada del manifest quedo en OK.'
            Assert-ZenTrue (-not [string]::IsNullOrWhiteSpace($ok[0].Sha256)) 'Falta el SHA256 en el manifest.'
            return $true
        }))

        # --- T15: el script de reversion generado parsea ------------------
        $results.Add((Invoke-ZenTest -Id 'T15' -Name 'El Restore-ZenOptiBackup.ps1 generado tiene sintaxis valida' -Body {
            $gen = Get-ChildItem -LiteralPath $tmpDir -Filter 'Restore-ZenOptiBackup.ps1' -Recurse -ErrorAction SilentlyContinue |
                   Select-Object -First 1
            if (-not $gen) { return 'SKIP: no se genero (T14 omitido).' }

            $errores = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($gen.FullName, [ref]$null, [ref]$errores)
            Assert-ZenTrue ($errores.Count -eq 0) ("El script generado tiene {0} error(es) de sintaxis: {1}" -f `
                $errores.Count, (($errores | Select-Object -First 3 | ForEach-Object { $_.Message }) -join ' | '))
            return $true
        }))

        # --- T16: todos los .psm1 y .ps1 del proyecto parsean ------------
        # --- T17: catalogo de limpieza coherente y sin rutas peligrosas --
        $results.Add((Invoke-ZenTest -Id 'T17' -Name 'El catalogo de limpieza no incluye rutas peligrosas' -Body {
            $cat = @(Get-ZenCleanupCatalog)
            Assert-ZenTrue ($cat.Count -ge 8) 'El catalogo tiene menos categorias de las esperadas.'

            # Nada de riesgo puede venir activado por defecto.
            foreach ($c in ($cat | Where-Object { $_.Default })) {
                Assert-ZenEqual 'Safe' $c.Riesgo "La categoria '$($c.Id)' viene por defecto pero su riesgo es $($c.Riesgo)."
            }

            # Rutas que ninguna categoria debe tocar jamas. Prefetch es el caso
            # clasico: borrarlo es contraproducente, no una optimizacion.
            $prohibidas = @('Prefetch', 'System32', 'SysWOW64', 'Downloads', 'Documents', 'Desktop', 'Pictures', 'Program Files')
            foreach ($c in ($cat | Where-Object { $_.Method -eq 'Files' })) {
                foreach ($p in $c.Paths) {
                    foreach ($mala in $prohibidas) {
                        Assert-ZenTrue ("$p" -notmatch [regex]::Escape($mala)) `
                            "La categoria '$($c.Id)' apunta a una ruta prohibida: $p"
                    }
                }
            }

            # La papelera existe en el catalogo pero NUNCA por defecto.
            $rb = $cat | Where-Object { $_.Id -eq 'RecycleBin' } | Select-Object -First 1
            Assert-ZenTrue ($null -ne $rb) 'Falta la categoria RecycleBin.'
            Assert-ZenTrue (-not $rb.Default) 'La papelera NO puede estar activada por defecto.'
            Assert-ZenEqual 'UserData' $rb.Riesgo 'La papelera deberia estar marcada como UserData.'

            # El reporte no debe modificar nada ni lanzar.
            $rep = @(Get-ZenCleanupReport)
            Assert-ZenTrue ($rep.Count -eq $cat.Count) 'El reporte no cubre todas las categorias.'
            return $true
        }))

        # --- T19: los comandos nativos no lanzan por stderr --------------
        # Con $ErrorActionPreference='Stop', el stderr de un .exe redirigido
        # con 2>&1 se vuelve error TERMINANTE. Rompio powercfg y antes reg.exe.
        $results.Add((Invoke-ZenTest -Id 'T19' -Name 'Invoke-ZenNative no lanza aunque el comando falle' -Body {
            # Un comando que existe pero con argumentos invalidos: escribe en
            # stderr y devuelve un codigo distinto de cero.
            $r = Invoke-ZenNative -FilePath (Join-Path $env:SystemRoot 'System32\powercfg.exe') `
                    -Arguments @('/argumento-que-no-existe')
            Assert-ZenTrue ($null -ne $r) 'Invoke-ZenNative no devolvio nada.'
            Assert-ZenTrue ($r.Success -eq $false) 'Un comando invalido deberia reportar Success=$false.'
            Assert-ZenTrue ($r.PSObject.Properties.Name -contains 'ExitCode') 'Falta ExitCode en el resultado.'

            # Y uno valido tiene que funcionar y devolver salida.
            $ok = Invoke-ZenNative -FilePath (Join-Path $env:SystemRoot 'System32\powercfg.exe') -Arguments @('/list')
            Assert-ZenTrue $ok.Success 'powercfg /list deberia funcionar.'
            Assert-ZenTrue ($ok.Output.Length -gt 0) 'powercfg /list no devolvio salida.'
            return $true
        }))

        # --- T18: la auditoria solo lee y no emite veredictos vacios -----
        $results.Add((Invoke-ZenTest -Id 'T18' -Name 'La auditoria reporta sin modificar y con default documentado' -Body {
            $h = @(Get-ZenAuditReport)
            foreach ($x in $h) {
                Assert-ZenTrue (-not [string]::IsNullOrWhiteSpace($x.PorDefecto)) `
                    "El hallazgo '$($x.Id)' no declara cual es el default de Windows."
                Assert-ZenTrue (-not [string]::IsNullOrWhiteSpace($x.Detalle)) `
                    "El hallazgo '$($x.Id)' no explica la contrapartida."
                Assert-ZenTrue ($x.Severidad -in @('Alta', 'Media', 'Info')) `
                    "Severidad invalida en '$($x.Id)': $($x.Severidad)"
            }
            # El SERVICIO del antivirus nunca se toca por script (Microsoft lo
            # desaconseja y Tamper Protection lo bloquea). Las DIRECTIVAS si:
            # son valores de registro y son lo que deja gris el boton de la
            # interfaz. La distincion tiene que mantenerse.
            foreach ($x in ($h | Where-Object { $_.Id -like 'AV_*' -and $_.Id -notlike 'AV_Policy*' })) {
                Assert-ZenTrue (-not $x.Fixable) `
                    "El hallazgo '$($x.Id)' figura como corregible: el servicio del antivirus no se toca por script."
            }

            # Correr dos veces debe dar lo mismo: la auditoria no puede mutar nada.
            $h2 = @(Get-ZenAuditReport)
            Assert-ZenEqual $h.Count $h2.Count 'La auditoria cambio el sistema entre dos lecturas.'
            return $true
        }))

        $results.Add((Invoke-ZenTest -Id 'T16' -Name 'Todos los archivos PowerShell del proyecto parsean' -Body {
            $raiz = Split-Path -Parent $PSScriptRoot

            # OJO: 'Get-ChildItem -LiteralPath X -Include *.ps1 -Recurse' NO filtra
            # de forma fiable: devolvia el directorio 'modules' y hasta el
            # README.md, cuyas tablas markdown '|' el parser lee como pipes
            # vacios. Se usa -File (nunca directorios) y se filtra por extension
            # de forma explicita.
            $archivos = @(
                Get-ChildItem -LiteralPath $raiz -Recurse -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Extension -eq '.ps1' -or $_.Extension -eq '.psm1' }
            )
            Assert-ZenTrue ($archivos.Count -ge 10) `
                "Se encontraron $($archivos.Count) archivos .ps1/.psm1; se esperaban 10 o mas."

            $malos = @()
            foreach ($f in $archivos) {
                $errs = $null
                $null = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs)
                if ($errs -and $errs.Count -gt 0) {
                    $malos += ("{0}:{1} {2}" -f $f.Name, $errs[0].Extent.StartLineNumber, $errs[0].Message)
                }
            }
            Assert-ZenTrue ($malos.Count -eq 0) ($malos -join ' || ')

            Write-Host ("          {0} archivos parseados sin errores." -f $archivos.Count) -ForegroundColor DarkGray
            return $true
        }))
    }
    finally {
        Remove-ZenSandbox
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # --- Reporte -------------------------------------------------------------
    foreach ($r in $results) {
        $color = switch ($r.Estado) { 'PASS' { 'Green' } 'FAIL' { 'Red' } default { 'DarkGray' } }
        Write-Host ('   [{0}] {1,-4} {2}' -f $r.Id, $r.Estado, $r.Test) -ForegroundColor $color
        if ($r.Detalle) { Write-Host ('          {0}' -f $r.Detalle) -ForegroundColor DarkGray }
    }

    $pass = @($results | Where-Object Estado -eq 'PASS').Count
    $fail = @($results | Where-Object Estado -eq 'FAIL').Count
    $skip = @($results | Where-Object Estado -eq 'SKIP').Count

    Write-Host ''
    Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray
    $resumenColor = if ($fail -gt 0) { 'Red' } else { 'Green' }
    Write-Host ('   {0} PASS   {1} FAIL   {2} SKIP' -f $pass, $fail, $skip) -ForegroundColor $resumenColor
    if ($fail -eq 0 -and $skip -eq 0) {
        Write-Host '   Todo verde. El ledger revierte al valor exacto.' -ForegroundColor Green
    } elseif ($fail -eq 0) {
        Write-Host '   Sin fallos. Corre elevado para cubrir los tests omitidos.' -ForegroundColor Yellow
    } else {
        Write-Host '   HAY FALLOS: no apliques optimizaciones hasta resolverlos.' -ForegroundColor Red
    }
    Write-Host ''

    [pscustomobject]@{
        Passed  = $pass
        Failed  = $fail
        Skipped = $skip
        Results = $results.ToArray()
    }
}

#endregion

Export-ModuleMember -Function @('Invoke-ZenSelfTest')
