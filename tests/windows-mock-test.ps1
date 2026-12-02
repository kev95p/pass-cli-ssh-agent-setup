# Prueba de logica de windows/pass-ssh-agent.ps1 con un "Windows" simulado en memoria.
# Sustituye Task Scheduler, el servicio ssh-agent, la variable de usuario, pass-cli
# y ssh-add por dobles de prueba. Se ejecuta con pwsh en cualquier sistema:
#   pwsh -NoProfile -File tests/windows-mock-test.ps1
# NO sustituye una prueba en un Windows real (ver README).
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("ppsa-win-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null
$env:PPSA_STATE_DIR = Join-Path $tmp 'state'
$env:PPSA_NO_MAIN = '1'
$fakeExe = Join-Path $tmp 'pass-cli.exe'
Set-Content -LiteralPath $fakeExe -Value 'fake'

. (Join-Path $root 'windows/pass-ssh-agent.ps1') help
$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------- mundo simulado --
function Reset-World {
    $script:W = @{
        Task = $null; Others = @(); UserEnv = $null; SessionOk = $true
        Vaults = @('SSH Windows', 'Personal', 'SSH Macbook')
        Svc = [pscustomobject]@{ Status = 'Stopped'; StartType = 'Disabled' }
        Daemon = $false; Foreground = $false; DaemonFails = $false; Elevated = @(); Registers = 0
    }
    Remove-Item -LiteralPath $env:PPSA_STATE_DIR -Recurse -Force -ErrorAction SilentlyContinue
    $script:VaultName = $null; $script:Adopt = $false; $script:ReplaceSshAuthSock = $false; $script:DisableWindowsSshAgent = $false
    $script:NFail = 0; $script:NWarn = 0
}
function Get-CurrentUserId { 'PC\kevin' }
function Get-CurrentUserSid { 'S-1-5-21-1001' }
function ConvertTo-Sid([string]$Account) { if ($Account -match 'kevin$') { 'S-1-5-21-1001' } else { 'S-1-5-21-9999' } }
function Find-PassCli { $fakeExe }
function Get-NativeSshAdd { 'C:\Windows\System32\OpenSSH\ssh-add.exe' }
function Confirm-Action { $false }
function Test-PipeExists { $W.Daemon -or $W.Foreground -or $W.Svc.Status -eq 'Running' }
function Get-UserEnv { $W.UserEnv }
function Set-UserEnv([string]$Value) { $W.UserEnv = if ([string]::IsNullOrEmpty($Value)) { $null } else { $Value } }
function Get-MachineEnv { $null }
function Get-WinSshAgentService { $W.Svc }
function Get-Process { param($Name, $Id) @() }
function Invoke-Elevated([string]$Script) {
    $W.Elevated += $Script
    if ($Script -match 'StartupType Disabled') { $W.Svc = [pscustomobject]@{ Status = 'Stopped'; StartType = 'Disabled' } }
    elseif ($Script -match 'StartupType (\w+)') { $W.Svc.StartType = $Matches[1]; if ($Script -match "'Running' -eq 'Running'") { $W.Svc.Status = 'Running' } }
    return $true
}
function Invoke-Native {
    param([string]$FilePath, [string]$Arguments, [int]$TimeoutSec = 20, [hashtable]$Environment)
    $r = { param($c, $o) [pscustomobject]@{ ExitCode = $c; Output = $o; TimedOut = $false } }
    switch -Regex ($Arguments) {
        '^--version$' { return & $r 0 'Proton Pass CLI 2.8.0 (test)' }
        '^info$' { return & $r ($(if ($W.SessionOk) { 0 } else { 1 })) '' }
        '^vault list' { return & $r 0 (@{ vaults = @($W.Vaults | ForEach-Object { @{ name = $_; share_id = 'x'; vault_id = 'y' } }) } | ConvertTo-Json -Depth 4) }
        '^ssh-agent daemon status$' { return & $r 0 ("Status:   " + $(if ($W.Daemon) { 'running' } else { 'stopped' })) }
        '^ssh-agent daemon stop$' { $W.Daemon = $false; return & $r 0 'stopped' }
        '^-l$' {
            if ($W.Svc.Status -eq 'Running') { return & $r 1 'The agent has no identities.' }
            if ($W.Daemon -or $W.Foreground) { return & $r 0 '256 SHA256:TESTFINGERPRINT ssh-windows (ED25519)' }
            return & $r 2 'Error connecting to agent: No such file or directory'
        }
    }
    throw "Invoke-Native inesperado: $Arguments"
}
# Task Scheduler simulado.
function New-ScheduledTaskAction { param($Execute, $Argument) [pscustomobject]@{ Execute = $Execute; Arguments = $Argument } }
function New-ScheduledTaskTrigger { param([switch]$AtLogOn, $User) [pscustomobject]@{ CimClass = [pscustomobject]@{ CimClassName = 'MSFT_TaskLogonTrigger' }; UserId = $User } }
function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) [pscustomobject]@{ UserId = $UserId; LogonType = $LogonType } }
function New-ScheduledTaskSettingsSet { param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable, $ExecutionTimeLimit, $MultipleInstances) [pscustomobject]@{} }
function New-FakeTask($Execute, $Arguments, $Description, $UserId) {
    [pscustomobject]@{ TaskName = $script:TaskName; TaskPath = '\'; State = 'Ready'; Description = $Description
        Actions = @([pscustomobject]@{ Execute = $Execute; Arguments = $Arguments })
        Principal = [pscustomobject]@{ UserId = $UserId }
        Triggers = @([pscustomobject]@{ CimClass = [pscustomobject]@{ CimClassName = 'MSFT_TaskLogonTrigger' } }) }
}
function Get-ScheduledTask { param($TaskName, $TaskPath)
    if ($TaskName) { if ($W.Task -and $W.Task.TaskName -eq $TaskName) { return $W.Task } return $null }
    return @(@($W.Task) + $W.Others | Where-Object { $_ })
}
function Get-ScheduledTaskInfo { param($TaskName, $TaskPath) [pscustomobject]@{ LastTaskResult = 0; LastRunTime = Get-Date } }
function Export-ScheduledTask { param($TaskName, $TaskPath) ($W.Task | ConvertTo-Json -Depth 6) }
function Register-ScheduledTask {
    param($TaskName, $TaskPath, $Action, $Trigger, $Principal, $Settings, $Description, $Xml, [switch]$Force)
    $W.Registers++
    if ($Xml) { $o = $Xml | ConvertFrom-Json; $W.Task = New-FakeTask $o.Actions[0].Execute $o.Actions[0].Arguments $o.Description $o.Principal.UserId }
    else { $W.Task = New-FakeTask $Action.Execute $Action.Arguments $Description $Principal.UserId }
    $W.Task
}
function Unregister-ScheduledTask { param($TaskName, $TaskPath, $Confirm) $W.Task = $null }
function Start-ScheduledTask { param($TaskName, $TaskPath)
    $a = $W.Task.Actions[0].Arguments
    if ($a -match 'daemon start') { if (-not $W.DaemonFails -and $W.Svc.Status -ne 'Running') { $W.Daemon = $true } }
    elseif ($a -match 'ssh-agent start') { $W.Task.State = 'Running'; $W.Foreground = $true }
}
function Stop-ScheduledTask { param($TaskName, $TaskPath) if ($W.Task) { $W.Task.State = 'Ready' }; $W.Foreground = $false }

# -------------------------------------------------------------------- helpers --
$script:Pass = 0; $script:Failed = 0
function Check([string]$Desc, [bool]$Cond) { if ($Cond) { $script:Pass++; "  ok   - $Desc" } else { $script:Failed++; "  FAIL - $Desc" } }
function Run([scriptblock]$Block) {
    $script:NFail = 0; $script:NWarn = 0
    $threw = $false; $ret = $null
    $out = New-Object System.Collections.ArrayList
    try { & $Block 6>&1 | ForEach-Object { [void]$out.Add($_) } } catch [System.OperationCanceledException] { $threw = $true }
    $text = (@($out) | Where-Object { $_ -isnot [int] } | ForEach-Object { "$_" }) -join "`n"
    $ret = @($out) | Where-Object { $_ -is [int] } | Select-Object -Last 1
    [pscustomobject]@{ Threw = $threw; Text = $text; Code = $ret }
}
$pipe = '\\.\pipe\openssh-ssh-agent'

"== 1. doctor antes de install"
Reset-World
$r = Run { Invoke-Doctor }
Check 'doctor devuelve 1' ($r.Code -eq 1)
Check 'doctor indica install' ($r.Text -match 'install -VaultName')

"== 2. boveda con mayusculas distintas"
Reset-World; $VaultName = 'ssh windows'
$r = Run { Invoke-Install }
Check 'install falla' $r.Threw
Check 'sin tarea' ($null -eq $W.Task)

"== 3. install limpio"
Reset-World; $VaultName = 'SSH Windows'
$r = Run { Invoke-Install }
Check 'install correcto' (-not $r.Threw)
Check 'tarea con ruta absoluta' ($W.Task.Actions[0].Execute -eq $fakeExe)
Check 'accion daemon start con boveda exacta' ($W.Task.Actions[0].Arguments -like 'ssh-agent daemon start --vault-name "SSH Windows" --log-file *')
Check 'tarea para el usuario actual' ($W.Task.Principal.UserId -eq 'PC\kevin')
Check 'marcada como gestionada' ($W.Task.Description -like '*Managed by pass-cli-ssh-agent-setup*')
Check 'SSH_AUTH_SOCK de usuario' ($W.UserEnv -eq $pipe)
Check 'agente en marcha' $W.Daemon
Check 'muestra la huella' ($r.Text -match 'TESTFINGERPRINT')

"== 4. install repetido"
$r = Run { Invoke-Install }
Check 'segundo install correcto' (-not $r.Threw)
Check 'una sola tarea' (@(Get-ScheduledTask).Count -eq 1)
Check 'envChanged se conserva' ((Read-State).envChanged -eq $true)

"== 5. status / doctor"
$env:SSH_AUTH_SOCK = $pipe
$r = Run { Invoke-Status }
Check 'status 0' ($r.Code -eq 0)
Check 'status: gestionada' ($r.Text -match 'gestionada por')
$VaultName = 'SSH Windows'; $r = Run { Invoke-Doctor }
Check 'doctor -VaultName exacto 0' ($r.Code -eq 0)
$VaultName = 'SSH windows'; $r = Run { Invoke-Doctor }
Check 'doctor detecta mayusculas distintas' ($r.Code -eq 1)

"== 6. uninstall"
$r = Run { Invoke-Uninstall }
Check 'sin tarea' ($null -eq $W.Task)
Check 'SSH_AUTH_SOCK eliminado' ($null -eq $W.UserEnv)
Check 'daemon detenido' (-not $W.Daemon)
Check 'estado eliminado' (-not (Test-Path $env:PPSA_STATE_DIR))

"== 7. SSH_AUTH_SOCK previo distinto"
Reset-World; $W.UserEnv = 'C:\otro\agent.sock'; $VaultName = 'SSH Windows'
$r = Run { Invoke-Install }
Check 'sin -ReplaceSshAuthSock se detiene' $r.Threw
Check 'informa el valor previo' ($r.Text -match 'otro\\agent.sock')
Check 'sin tarea' ($null -eq $W.Task)
Check 'variable intacta' ($W.UserEnv -eq 'C:\otro\agent.sock')
$ReplaceSshAuthSock = $true
$r = Run { Invoke-Install }
Check 'con -ReplaceSshAuthSock instala' ((-not $r.Threw) -and $W.UserEnv -eq $pipe)
$r = Run { Invoke-Uninstall }
Check 'uninstall restaura el valor previo' ($W.UserEnv -eq 'C:\otro\agent.sock')

"== 8. adopcion de la tarea manual ProtonPassSSHAgent"
Reset-World
$W.Task = New-FakeTask $fakeExe 'ssh-agent start --vault-name "SSH Windows"' '' 'kevin'
Start-ScheduledTask; $W.UserEnv = $pipe
$r = Run { Invoke-Status }
Check 'status reconoce la tarea manual' ($r.Text -match 'manual \(no creada')
Check 'status avisa de ssh-agent start' ($r.Text -match 'deja una ventana')
$VaultName = 'SSH Windows'
$r = Run { Invoke-Install }
Check 'sin -Adopt se niega' $r.Threw
Check 'tarea manual intacta' ($W.Task.Actions[0].Arguments -eq 'ssh-agent start --vault-name "SSH Windows"' -and $W.Foreground)
$Adopt = $true
$r = Run { Invoke-Install }
Check 'con -Adopt instala' (-not $r.Threw)
Check 'una sola tarea' (@(Get-ScheduledTask).Count -eq 1)
Check 'ahora usa daemon start' ($W.Task.Actions[0].Arguments -match 'daemon start')
Check 'el agente en primer plano se detuvo' (-not $W.Foreground)
Check 'variable preexistente no se marca como cambiada' ((Read-State).envChanged -eq $false)
$r = Run { Invoke-Uninstall }
Check 'tarea manual restaurada' ($W.Task.Actions[0].Arguments -eq 'ssh-agent start --vault-name "SSH Windows"')
Check 'tarea manual iniciada de nuevo' $W.Foreground
Check 'variable preexistente conservada' ($W.UserEnv -eq $pipe)

"== 9. conflicto con el servicio ssh-agent de Windows"
Reset-World; $W.Svc = [pscustomobject]@{ Status = 'Running'; StartType = 'Automatic' }; $VaultName = 'SSH Windows'
$r = Run { Invoke-Doctor }
Check 'doctor marca el conflicto' ($r.Code -eq 1 -and $r.Text -match 'servicio ssh-agent de Windows esta en ejecucion')
$r = Run { Invoke-Install }
Check 'sin autorizacion se detiene' $r.Threw
Check 'servicio intacto' ($W.Svc.Status -eq 'Running' -and $W.Elevated.Count -eq 0)
Check 'sin tarea' ($null -eq $W.Task)
$DisableWindowsSshAgent = $true
$r = Run { Invoke-Install }
Check 'con -DisableWindowsSshAgent instala' ((-not $r.Threw) -and $W.Daemon)
Check 'servicio deshabilitado' ($W.Svc.StartType -eq 'Disabled')
Check 'nunca toca sshd' (-not ($W.Elevated -match 'sshd'))
$r = Run { Invoke-Uninstall }
Check 'uninstall no interactivo no eleva y explica como restaurar' ($W.Elevated.Count -eq 1 -and $r.Text -match 'Set-Service -Name ssh-agent -StartupType Automatic')

"== 10. fallo a mitad de install: reversion"
Reset-World; $W.Svc = [pscustomobject]@{ Status = 'Running'; StartType = 'Automatic' }; $W.UserEnv = 'C:\prev'
$VaultName = 'SSH Windows'; $DisableWindowsSshAgent = $true; $ReplaceSshAuthSock = $true; $W.DaemonFails = $true
$r = Run { Invoke-Install }
Check 'install falla' $r.Threw
Check 'informa la reversion' ($r.Text -match 'Se restauro la configuracion anterior')
Check 'sin tarea' ($null -eq $W.Task)
Check 'variable restaurada' ($W.UserEnv -eq 'C:\prev')
Check 'servicio restaurado' ($W.Svc.StartType -eq 'Automatic' -and $W.Svc.Status -eq 'Running')
Check 'sin estado' (-not (Test-Path (Join-Path $env:PPSA_STATE_DIR 'state.json')))

"== 11. sin sesion"
Reset-World; $W.SessionOk = $false; $VaultName = 'SSH Windows'
$r = Run { Invoke-Install }
Check 'install falla sin sesion' $r.Threw
Check 'indica pass-cli login' ($r.Text -match 'pass-cli login')

""
"Resultado: $Pass ok, $Failed fallos"
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($Failed) { exit 1 } else { exit 0 }
