#Requires -Version 5.1
<#
.SYNOPSIS
  Configura el agente SSH de Proton Pass CLI en Windows.

.DESCRIPTION
  install   Registra la tarea programada "ProtonPassSSHAgent" (al iniciar sesion,
            usuario actual) que ejecuta: pass-cli ssh-agent daemon start --vault-name "<boveda>"
            y define SSH_AUTH_SOCK=\\.\pipe\openssh-ssh-agent como variable de usuario.
  status    Resume el inicio automatico, el agente y las huellas de ssh-add -l.
  doctor    Diagnostico de solo lectura (OK/WARN/FAIL). Devuelve 0 o 1.
  uninstall Detiene el agente gestionado y revierte los cambios de la herramienta.

  Compatible con Windows PowerShell 5.1 y PowerShell 7. No cambia la politica de
  ejecucion, no toca sshd, el firewall ni authorized_keys, y las claves privadas
  permanecen en Proton Pass.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\pass-ssh-agent.ps1 install -VaultName "SSH Windows"
.EXAMPLE
  .\pass-ssh-agent.ps1 status
.EXAMPLE
  .\pass-ssh-agent.ps1 doctor -VaultName "SSH Windows"
.EXAMPLE
  .\pass-ssh-agent.ps1 uninstall
.EXAMPLE
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main/windows/pass-ssh-agent.ps1))) install -VaultName "SSH Windows"
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('install', 'status', 'doctor', 'uninstall', 'help')]
    [string]$Command = 'help',

    [Parameter(Position = 1)]
    [string]$VaultName,

    # Toma control de una tarea ProtonPassSSHAgent creada a mano (se guarda y se restaura al desinstalar).
    [switch]$Adopt,

    # Reemplaza un SSH_AUTH_SOCK de usuario distinto (el valor anterior se restaura al desinstalar).
    [switch]$ReplaceSshAuthSock,

    # Autoriza detener y deshabilitar el servicio ssh-agent de Windows si entra en conflicto (pide UAC).
    [switch]$DisableWindowsSshAgent,

    # Ruta explicita a pass-cli.exe si no esta en el PATH.
    [string]$PassCliPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# ------------------------------------------------------------------ config --
$script:ToolId = 'pass-cli-ssh-agent-setup'
$script:ToolVersion = '1.1.1'
$script:BaseUrl = if ($env:PPSA_BASE_URL) { $env:PPSA_BASE_URL } else { 'https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main' }
# Ejecutado desde un archivo (.ps1) o como scriptblock descargado con irm.
$script:FromFile = ($MyInvocation.MyCommand.CommandType -eq 'ExternalScript')
if ($script:FromFile) {
    $script:SelfCmd = '.\pass-ssh-agent.ps1'
    $script:DoctorCmd = '.\doctor.ps1'
} else {
    $script:SelfCmd = "& ([scriptblock]::Create((irm $script:BaseUrl/windows/pass-ssh-agent.ps1)))"
    $script:DoctorCmd = "& ([scriptblock]::Create((irm $script:BaseUrl/windows/doctor.ps1)))"
}
$script:Marker = "Managed by $script:ToolId"
$script:TaskName = if ($env:PPSA_TASK_NAME) { $env:PPSA_TASK_NAME } else { 'ProtonPassSSHAgent' }
$script:TaskPath = '\'
$script:PipeName = 'openssh-ssh-agent'
$script:PipePath = '\\.\pipe\openssh-ssh-agent'
$script:EnvName = if ($env:PPSA_ENV_NAME) { $env:PPSA_ENV_NAME } else { 'SSH_AUTH_SOCK' }
$script:StateDir = if ($env:PPSA_STATE_DIR) { $env:PPSA_STATE_DIR } else { Join-Path $env:LOCALAPPDATA $script:ToolId }
$script:StateFile = Join-Path $script:StateDir 'state.json'
$script:LogFile = Join-Path $script:StateDir 'agent.log'
$script:NFail = 0
$script:NWarn = 0

# ------------------------------------------------------------------ salida --
# En consola se colorea la etiqueta; si la salida se redirige (SSH, archivo) va en una sola linea.
$script:ColorOut = $false
try { $script:ColorOut = ($Host.Name -eq 'ConsoleHost' -and -not [Console]::IsOutputRedirected) } catch { $script:ColorOut = $false }
function Write-Tag([string]$Tag, [string]$Color, [string]$Msg) {
    if ($script:ColorOut) { Write-Host "  $Tag" -ForegroundColor $Color -NoNewline; Write-Host " $Msg" }
    else { Write-Host "  $Tag $Msg" }
}
function Write-Ok([string]$Msg) { Write-Tag '[OK]  ' Green $Msg }
function Write-Warn([string]$Msg) { $script:NWarn++; Write-Tag '[WARN]' Yellow $Msg }
function Write-Fail([string]$Msg) { $script:NFail++; Write-Tag '[FAIL]' Red $Msg }
function Write-Hint([string]$Msg) { Write-Host "         -> $Msg" -ForegroundColor DarkGray }
function Write-Title([string]$Msg) { Write-Host ''; Write-Host $Msg -ForegroundColor Cyan }
function Stop-WithError([string]$Msg, [string]$Hint) {
    Write-Host "Error: $Msg" -ForegroundColor Red
    if ($Hint) { Write-Host "  -> $Hint" }
    throw [System.OperationCanceledException]::new($Msg)
}
function Test-Interactive {
    try { return ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected) } catch { return $false }
}
function Confirm-Action([string]$Question) {
    if (-not (Test-Interactive)) { return $false }
    $ans = Read-Host "$Question [s/N]"
    return ($ans -match '^(s|si|y|yes)$')
}

# ---------------------------------------------------------- procesos nativos --
# Ejecuta un binario con limite de tiempo y sin ventana. Devuelve ExitCode/Output.
function Invoke-Native {
    param([string]$FilePath, [string]$Arguments, [int]$TimeoutSec = 20, [hashtable]$Environment)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if ($Environment) { foreach ($k in $Environment.Keys) { $psi.EnvironmentVariables[$k] = $Environment[$k] } }
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    try { [void]$p.Start() } catch { return [pscustomobject]@{ ExitCode = -1; Output = $_.Exception.Message; TimedOut = $false } }
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill() } catch { $null = $_ }
        return [pscustomobject]@{ ExitCode = -2; Output = 'tiempo de espera agotado'; TimedOut = $true }
    }
    $p.WaitForExit()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = ($out.Result + $err.Result).Trim(); TimedOut = $false }
}

# ----------------------------------------------------------------- pass-cli --
function Find-PassCli {
    if ($PassCliPath) { if (Test-Path -LiteralPath $PassCliPath -PathType Leaf) { return (Resolve-Path -LiteralPath $PassCliPath).ProviderPath } else { return $null } }
    if ($env:PPSA_PASS_CLI) { if (Test-Path -LiteralPath $env:PPSA_PASS_CLI -PathType Leaf) { return $env:PPSA_PASS_CLI } else { return $null } }
    $cmd = Get-Command -Name 'pass-cli.exe', 'pass-cli' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and [System.IO.Path]::IsPathRooted($cmd.Source)) { return $cmd.Source }
    if ($env:PROTON_PASS_CLI_INSTALL_DIR) {
        $p = Join-Path $env:PROTON_PASS_CLI_INSTALL_DIR 'pass-cli.exe'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}
function Get-PassCliVersion([string]$Exe) { $r = Invoke-Native $Exe '--version' 10; if ($r.ExitCode -eq 0) { return ($r.Output -split "`n")[0].Trim() } return 'version desconocida' }
# ok | none | keyring (la sesion existe pero este proceso no puede leer el
# Administrador de credenciales: p. ej. una sesion SSH con clave, error 1312).
function Get-PassSessionState([string]$Exe) {
    $r = Invoke-Native $Exe 'info' 20
    if ($r.ExitCode -eq 0) { return 'ok' }
    if ($r.Output -match 'NoStorageAccess|keyring|PlatformError\(1312\)') { return 'keyring' }
    return 'none'
}
function Test-PassSession([string]$Exe) { return ((Get-PassSessionState $Exe) -eq 'ok') }
function Write-SessionCheck([string]$State) {
    switch ($State) {
        'ok' { Write-Ok 'Sesion activa (pass-cli info)' }
        'keyring' {
            Write-Warn 'pass-cli no puede leer el Administrador de credenciales desde esta sesion (p. ej. SSH); no se puede confirmar la sesion de Proton'
            Write-Hint 'Ejecuta el diagnostico en una terminal de tu escritorio de Windows'
        }
        default { Write-Fail 'No hay sesion activa de Proton Pass CLI'; Write-Hint 'Inicia sesion: pass-cli login' }
    }
}
function Get-VaultNames([string]$Exe) {
    $r = Invoke-Native $Exe 'vault list --output json' 30
    if ($r.ExitCode -ne 0) { return $null }
    try { $j = $r.Output | ConvertFrom-Json } catch { return $null }
    return , @($j.vaults | ForEach-Object { $_.name })
}
function Get-DaemonStatus([string]$Exe) {
    $r = Invoke-Native $Exe 'ssh-agent daemon status' 10
    if ($r.Output -match '(?im)^\s*Status:\s*(.+)$') { return $Matches[1].Trim() }
    # Sin acceso al keyring pass-cli no responde: se usa el archivo PID del daemon.
    $pidFile = Join-Path $env:USERPROFILE '.ssh\proton-pass-agent.pid'
    if (Test-Path -LiteralPath $pidFile) {
        # pass-cli 2.8 guarda JSON ({"pid": N, "socket_path": ...}); se acepta tambien un numero suelto.
        $raw = [string](Get-Content -LiteralPath $pidFile -Raw -ErrorAction SilentlyContinue)
        $daemonPid = $null
        try { $daemonPid = ($raw | ConvertFrom-Json).pid -as [int] } catch { $daemonPid = $null }
        if (-not $daemonPid) { $daemonPid = $raw.Trim() -as [int] }
        if ($daemonPid -and (Get-Process -Id $daemonPid -ErrorAction SilentlyContinue)) { return "running (pid $daemonPid, segun el archivo PID)" }
        return 'stopped (archivo PID obsoleto)'
    }
    return 'stopped'
}

# ---------------------------------------------------------------- ssh-add --
function Get-NativeSshAdd {
    $candidates = @()
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { $candidates += (Join-Path $env:WINDIR 'Sysnative\OpenSSH\ssh-add.exe') }
    $candidates += (Join-Path $env:WINDIR 'System32\OpenSSH\ssh-add.exe')
    foreach ($c in $candidates) { if (Test-Path -LiteralPath $c) { return $c } }
    return $null
}
# Kind: keys | empty | unreachable | missing
function Test-Agent {
    $sshAdd = Get-NativeSshAdd
    if (-not $sshAdd) { return [pscustomobject]@{ Kind = 'missing'; ExitCode = -1; Output = 'ssh-add.exe nativo no encontrado'; Lines = @() } }
    $r = Invoke-Native $sshAdd '-l' 10 @{ SSH_AUTH_SOCK = $script:PipePath }
    $kind = 'unreachable'
    if ($r.ExitCode -eq 0) { $kind = 'keys' } elseif ($r.ExitCode -eq 1 -and $r.Output -match 'no identities') { $kind = 'empty' }
    $lines = @($r.Output -split "`r?`n" | Where-Object { $_ -match '\S' })
    return [pscustomobject]@{ Kind = $kind; ExitCode = $r.ExitCode; Output = $r.Output; Lines = $lines }
}
function Test-PipeExists {
    try { return (@([System.IO.Directory]::GetFiles('\\.\pipe\')) -contains $script:PipePath) } catch { return $false }
}

# ------------------------------------------------------------------- tarea --
function Get-AgentTask { Get-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath -ErrorAction SilentlyContinue }
function Get-CurrentUserId { [System.Security.Principal.WindowsIdentity]::GetCurrent().Name }
function Get-CurrentUserSid { [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
function ConvertTo-Sid([string]$Account) {
    if (-not $Account) { return $null }
    if ($Account -match '^S-1-') { return $Account }
    try { return (New-Object System.Security.Principal.NTAccount($Account)).Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { return $null }
}
# Extrae ejecutable, boveda y modo de la accion de una tarea.
function Get-TaskAgentInfo($Task) {
    $info = [pscustomobject]@{ Execute = $null; Arguments = ''; Vault = $null; Mode = 'desconocido'; Managed = $false; UserId = $null; LogonTrigger = $false }
    if (-not $Task) { return $info }
    $action = @($Task.Actions) | Select-Object -First 1
    if ($action) {
        if ($action.PSObject.Properties['Execute']) { $info.Execute = [Environment]::ExpandEnvironmentVariables(([string]$action.Execute -replace '^"|"$', '')) }
        if ($action.PSObject.Properties['Arguments']) { $info.Arguments = [string]$action.Arguments }
    }
    if ($info.Arguments -match '--vault-name\s+(?:"([^"]*)"|(\S+))') { $info.Vault = if ($Matches.ContainsKey(1)) { $Matches[1] } else { $Matches[2] } }
    if ($info.Arguments -match 'ssh-agent\s+daemon\s+start') { $info.Mode = 'daemon start' } elseif ($info.Arguments -match 'ssh-agent\s+start') { $info.Mode = 'start' }
    $info.Managed = ([string]$Task.Description) -like "*$script:Marker*"
    $info.UserId = $Task.Principal.UserId
    $info.LogonTrigger = [bool](@($Task.Triggers) | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' })
    return $info
}
function Get-OtherAgentTasks {
    @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
            -not ($_.TaskName -eq $script:TaskName -and $_.TaskPath -eq $script:TaskPath) -and
            @($_.Actions | Where-Object {
                    # Las acciones COM (MSFT_TaskComHandlerAction) no tienen Execute/Arguments.
                    $_.PSObject.Properties['Execute'] -and ([string]$_.Execute) -match 'pass-cli' -and
                    $_.PSObject.Properties['Arguments'] -and ([string]$_.Arguments) -match 'ssh-agent'
                }).Count -gt 0
        })
}
function Format-Arg([string]$Value) { '"' + $Value + '"' }
function New-AgentTaskDefinition([string]$Exe, [string]$Vault) {
    $userId = Get-CurrentUserId
    $arguments = "ssh-agent daemon start --vault-name $(Format-Arg $Vault) --log-file $(Format-Arg $script:LogFile)"
    $action = New-ScheduledTaskAction -Execute $Exe -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -MultipleInstances IgnoreNew
    return @{ Action = $action; Trigger = $trigger; Principal = $principal; Settings = $settings
        Description = "$script:Marker $script:ToolVersion. Inicia el agente SSH de Proton Pass (boveda: $Vault)." }
}

# ------------------------------------------------------- variables de entorno --
function Get-UserEnv { [Environment]::GetEnvironmentVariable($script:EnvName, 'User') }
function Get-MachineEnv { [Environment]::GetEnvironmentVariable($script:EnvName, 'Machine') }
function Set-UserEnv([string]$Value) { [Environment]::SetEnvironmentVariable($script:EnvName, $Value, 'User') }
function Get-ProfileDefinitions {
    $docs = [Environment]::GetFolderPath('MyDocuments')
    if ([string]::IsNullOrEmpty($docs)) { return @() }
    $paths = @(
        (Join-Path $docs 'WindowsPowerShell\profile.ps1'),
        (Join-Path $docs 'WindowsPowerShell\Microsoft.PowerShell_profile.ps1'),
        (Join-Path $docs 'PowerShell\profile.ps1'),
        (Join-Path $docs 'PowerShell\Microsoft.PowerShell_profile.ps1')
    )
    $found = @()
    foreach ($p in $paths) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $n = 0
        foreach ($line in (Get-Content -LiteralPath $p -ErrorAction SilentlyContinue)) {
            $n++
            if ($line -match '^\s*\$env:SSH_AUTH_SOCK\s*=\s*(.+?)\s*(#.*)?$') {
                $v = $Matches[1].Trim().Trim('"', "'")
                $found += [pscustomobject]@{ Path = $p; Line = $n; Value = $v }
            }
        }
    }
    return $found
}

# ---------------------------------------------------------- servicio ssh-agent --
function Get-WinSshAgentService { Get-Service -Name 'ssh-agent' -ErrorAction SilentlyContinue }
function Test-ServiceConflict($Svc) { return ($Svc -and ($Svc.Status -eq 'Running' -or [string]$Svc.StartType -eq 'Automatic')) }
function Test-IsAdmin { (New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator) }
# Ejecuta un bloque elevado (UAC). Solo se usa sobre el servicio ssh-agent, nunca sshd.
function Invoke-Elevated([string]$Script) {
    if (Test-IsAdmin) { & ([scriptblock]::Create($Script)); return $true }
    $exe = (Get-Process -Id $PID).Path
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("`$ErrorActionPreference='Stop'; $Script"))
    try {
        $p = Start-Process -FilePath $exe -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-NonInteractive', '-EncodedCommand', $enc)
        return ($p.ExitCode -eq 0)
    } catch { Write-Warn "Elevacion cancelada o fallida: $($_.Exception.Message)"; return $false }
}

# ------------------------------------------------------------------- estado --
function Read-State {
    if (-not (Test-Path -LiteralPath $script:StateFile)) { return $null }
    try { return (Get-Content -LiteralPath $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}
function Write-State($Obj) {
    if (-not (Test-Path -LiteralPath $script:StateDir)) { New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null }
    $tmp = "$script:StateFile.tmp"
    $Obj | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $tmp -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $script:StateFile -Force
}
function Test-Managed { $s = Read-State; return ($null -ne $s -and $s.taskName -eq $script:TaskName) }

function Wait-Agent([int]$Seconds = 20) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        $r = Test-Agent
        if ($r.Kind -eq 'keys' -or $r.Kind -eq 'empty') { return $r }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    return $r
}
function Stop-ManagedAgent([string]$Exe) {
    $t = Get-AgentTask
    if ($t -and $t.State -eq 'Running') { Stop-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath -ErrorAction SilentlyContinue }
    if ($Exe -and (Get-DaemonStatus $Exe) -notmatch '^stopped$') { [void](Invoke-Native $Exe 'ssh-agent daemon stop' 15) }
}

# ================================================================= install ===
function Invoke-Install {
    if (-not $VaultName) { Stop-WithError 'El nombre de la boveda es obligatorio.' "Ejemplo: $script:SelfCmd install -VaultName `"SSH Windows`"" }
    if ($VaultName -match '["\r\n]') { Stop-WithError 'El nombre de la boveda no puede contener comillas dobles ni saltos de linea.' }
    Write-Title "Instalando el agente SSH de Proton Pass (Windows) - boveda `"$VaultName`""

    # 1. Comprobaciones previas, sin cambios.
    $exe = Find-PassCli
    if (-not $exe) { Stop-WithError 'No se encontro pass-cli.exe.' 'Instala Proton Pass CLI: Invoke-WebRequest -Uri https://proton.me/download/pass-cli/install.ps1 -OutFile install.ps1; .\install.ps1   (o usa -PassCliPath)' }
    Write-Ok "pass-cli: $exe ($(Get-PassCliVersion $exe))"
    $sessionState = Get-PassSessionState $exe
    if ($sessionState -eq 'keyring') { Stop-WithError 'pass-cli no puede leer el Administrador de credenciales desde esta sesion (p. ej. SSH).' 'Ejecuta install en una terminal de tu escritorio de Windows.' }
    if ($sessionState -ne 'ok') { Stop-WithError 'No hay una sesion activa de Proton Pass CLI.' 'Inicia sesion con: pass-cli login   y vuelve a ejecutar install.' }
    Write-Ok 'Sesion de Proton Pass activa'
    $vaults = Get-VaultNames $exe
    if ($null -eq $vaults) { Stop-WithError 'No se pudo obtener la lista de bovedas (pass-cli vault list).' 'Comprueba la red y la sesion con: pass-cli info' }
    if (-not ($vaults -ccontains $VaultName)) {
        $similar = @($vaults | Where-Object { $_ -like "*$VaultName*" -or $VaultName -like "*$_*" })
        if ($similar.Count) { Write-Host "  Bovedas parecidas: $($similar -join ', ')" }
        Stop-WithError "La boveda `"$VaultName`" no existe con ese nombre exacto." 'Lista las bovedas con: pass-cli vault list'
    }
    Write-Ok "Boveda `"$VaultName`" encontrada (nombre exacto)"
    $sshAdd = Get-NativeSshAdd
    if (-not $sshAdd) { Stop-WithError 'No se encontro ssh-add.exe de OpenSSH para Windows.' 'Instala la caracteristica opcional "Cliente OpenSSH" (Configuracion > Sistema > Caracteristicas opcionales).' }

    $others = @(Get-OtherAgentTasks)
    if ($others.Count) {
        $others | ForEach-Object { Write-Host "    - $($_.TaskPath)$($_.TaskName)" }
        Stop-WithError 'Hay otras tareas programadas que lanzan pass-cli ssh-agent.' 'Deshabilitalas para no tener dos agentes sobre el mismo named pipe.'
    }

    $task = Get-AgentTask
    $kind = 'none'
    if ($task) { $kind = if ((Get-TaskAgentInfo $task).Managed -and (Test-Managed)) { 'managed' } else { 'manual' } }
    $adopting = $false
    if ($kind -eq 'manual') {
        $ti = Get-TaskAgentInfo $task
        Write-Host "  Se encontro la tarea $($script:TaskName) creada manualmente:"
        Write-Host "    estado: $($task.State)  programa: $($ti.Execute)  argumentos: $($ti.Arguments)"
        if ($Adopt -or (Confirm-Action '  Adoptarla (se guarda una copia y se restaura al desinstalar)?')) { $adopting = $true }
        else { Stop-WithError 'No se modifico la tarea existente.' 'Para que la herramienta la gestione, ejecuta de nuevo con -Adopt.' }
    }

    # Servicio ssh-agent de Windows: usa el mismo named pipe.
    $svc = Get-WinSshAgentService
    $svcChange = $false
    if (Test-ServiceConflict $svc) {
        Write-Warn "El servicio ssh-agent de Windows esta $($svc.Status) (inicio: $($svc.StartType)) y usa el mismo named pipe $script:PipePath."
        if ($DisableWindowsSshAgent -or (Confirm-Action '  Detenerlo y deshabilitarlo (requiere UAC; sshd no se toca)?')) { $svcChange = $true }
        else { Stop-WithError 'Conflicto con el servicio ssh-agent de Windows.' 'Ejecuta de nuevo con -DisableWindowsSshAgent para autorizar el cambio (se restaura al desinstalar).' }
    }

    # Otro agente atendiendo el pipe que no gestionamos ni adoptamos.
    if ($kind -eq 'none' -and -not $svcChange -and (Test-PipeExists)) {
        $procs = @(Get-Process -Name 'pass-cli' -ErrorAction SilentlyContinue)
        Stop-WithError "Otro proceso ya atiende $script:PipePath$(if ($procs.Count) { " (pass-cli pid $($procs.Id -join ', '))" })." 'Detenlo antes (pass-cli ssh-agent daemon stop o cierra la terminal con ssh-agent start).'
    }

    # SSH_AUTH_SOCK persistente.
    $prevUser = Get-UserEnv
    $envChange = $false
    $envPreexisting = $false
    if ([string]::IsNullOrEmpty($prevUser)) { $envChange = $true }
    elseif ($prevUser -eq $script:PipePath) { $envPreexisting = $true; Write-Ok "$script:EnvName de usuario ya vale $script:PipePath" }
    else {
        Write-Host "  $script:EnvName de usuario vale `"$prevUser`" (esperado $script:PipePath)."
        if ($ReplaceSshAuthSock -or (Confirm-Action '  Reemplazarlo (el valor anterior se restaura al desinstalar)?')) { $envChange = $true }
        else { Stop-WithError "No se modifico $script:EnvName." 'Ejecuta de nuevo con -ReplaceSshAuthSock para reemplazarlo.' }
    }
    foreach ($d in @(Get-ProfileDefinitions)) {
        if ($d.Value -eq $script:PipePath) { Write-Ok "El perfil $($d.Path):$($d.Line) ya define el mismo valor; no se anade nada al perfil" }
        else { Write-Warn "El perfil $($d.Path):$($d.Line) define SSH_AUTH_SOCK=$($d.Value) y lo sobrescribira en PowerShell"; Write-Hint 'La herramienta no modifica perfiles: corrige o elimina esa linea.' }
    }

    # 2. Aplicar con copia de seguridad y reversion.
    $prevState = Read-State
    if (-not (Test-Path -LiteralPath $script:StateDir)) { New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null }
    $prevXml = $null
    $prevTaskWasRunning = $false
    if ($task) { $prevXml = Export-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath; $prevTaskWasRunning = ($task.State -eq 'Running') }
    $adoptedXmlPath = Join-Path $script:StateDir 'adopted-task.xml'
    if ($adopting) { Set-Content -LiteralPath $adoptedXmlPath -Value $prevXml -Encoding Unicode }

    $svcPrev = $null
    $rollback = {
        Write-Host '  Revirtiendo cambios...' -ForegroundColor Yellow
        Stop-ManagedAgent $exe
        if ($prevXml) { Register-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath -Xml $prevXml -Force | Out-Null; if ($prevTaskWasRunning) { Start-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath } }
        else { Unregister-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath -Confirm:$false -ErrorAction SilentlyContinue }
        if ($envChange) { Set-UserEnv $prevUser }
        if ($svcPrev) { [void](Invoke-Elevated "Set-Service -Name ssh-agent -StartupType $($svcPrev.StartType); if ('$($svcPrev.Status)' -eq 'Running') { Start-Service -Name ssh-agent }") }
        if ($adopting) { Remove-Item -LiteralPath $adoptedXmlPath -Force -ErrorAction SilentlyContinue }
    }

    try {
        if ($svcChange) {
            $svcPrev = [pscustomobject]@{ Status = [string]$svc.Status; StartType = [string]$svc.StartType }
            if (-not (Invoke-Elevated 'Stop-Service -Name ssh-agent -Force; Set-Service -Name ssh-agent -StartupType Disabled')) { $svcPrev = $null; throw 'No se pudo detener/deshabilitar el servicio ssh-agent.' }
            Write-Ok 'Servicio ssh-agent de Windows detenido y deshabilitado (sshd no se toco)'
        }
        if ($kind -ne 'none') { Stop-ManagedAgent $exe; Start-Sleep -Milliseconds 500 }
        $def = New-AgentTaskDefinition $exe $VaultName
        Register-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath -Action $def.Action -Trigger $def.Trigger `
            -Principal $def.Principal -Settings $def.Settings -Description $def.Description -Force | Out-Null
        Write-Ok "Tarea $($script:TaskName) registrada al iniciar sesion de $(Get-CurrentUserId)"
        if ($envChange) { Set-UserEnv $script:PipePath; Write-Ok "$script:EnvName=$script:PipePath guardado como variable de usuario" }
        Set-Item -Path "Env:$script:EnvName" -Value $script:PipePath
        Start-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath
        $probe = Wait-Agent 20
        if ($probe.Kind -ne 'keys' -and $probe.Kind -ne 'empty') { throw "El agente no respondio en $script:PipePath tras 20 s ($($probe.Output))." }
    } catch {
        $msg = $_.Exception.Message
        & $rollback
        if ($prevState) { Write-State $prevState }
        Stop-WithError "$msg Se restauro la configuracion anterior." "Ejecuta $script:DoctorCmd y revisa $script:LogFile"
    }

    # Conserva datos de adopcion/servicio/entorno de instalaciones anteriores.
    $old = if ($kind -eq 'managed') { $prevState } else { $null }
    Write-State ([pscustomobject]@{
            tool = $script:ToolId; version = $script:ToolVersion; taskName = $script:TaskName; vault = $VaultName; passCli = $exe
            adopted = if ($old) { [bool]$old.adopted } else { $adopting }
            adoptedXml = if ($old) { $old.adoptedXml } elseif ($adopting) { $adoptedXmlPath } else { $null }
            adoptedWasRunning = if ($old) { [bool]$old.adoptedWasRunning } else { $prevTaskWasRunning -and $adopting }
            envChanged = if ($old) { [bool]$old.envChanged -or $envChange } else { $envChange }
            envPrevious = if ($old -and $old.envChanged) { $old.envPrevious } else { $prevUser }
            envPreexisting = $envPreexisting
            serviceChanged = if ($old -and $old.serviceChanged) { $true } else { [bool]$svcPrev }
            servicePrevious = if ($old -and $old.serviceChanged) { $old.servicePrevious } else { $svcPrev }
            installedAt = (Get-Date).ToString('s')
        })

    if ($probe.Kind -eq 'keys') { Write-Ok 'El agente responde. Huellas publicas (ssh-add -l):'; $probe.Lines | ForEach-Object { Write-Host "         $_" } }
    else { Write-Warn "El agente responde pero no tiene llaves en la boveda `"$VaultName`"."; Write-Hint "Revisa las llaves: pass-cli ssh-agent debug --vault-name `"$VaultName`"" }
    Write-Host ''
    Write-Host 'Listo. Abre una terminal NUEVA y ejecuta: ssh-add -l'
}

# =============================================================== uninstall ===
function Invoke-Uninstall {
    Write-Title "Desinstalando la configuracion gestionada por $script:ToolId (Windows)"
    $state = Read-State
    if (-not $state -or $state.taskName -ne $script:TaskName) {
        Write-Ok 'La herramienta no gestiona ninguna instalacion; no se cambia nada.'
        if (Get-AgentTask) { Write-Hint "La tarea manual $($script:TaskName) se conserva intacta." }
        return
    }
    $exe = if ($state.passCli -and (Test-Path -LiteralPath $state.passCli)) { $state.passCli } else { Find-PassCli }
    Stop-ManagedAgent $exe
    Write-Ok 'Agente gestionado detenido'

    if ($state.adopted -and $state.adoptedXml -and (Test-Path -LiteralPath $state.adoptedXml)) {
        $xml = Get-Content -LiteralPath $state.adoptedXml -Raw
        Register-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath -Xml $xml -Force | Out-Null
        Write-Ok "Restaurada la tarea manual original $($script:TaskName)"
        if ($state.adoptedWasRunning) { Start-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath; Write-Ok 'Tarea manual iniciada de nuevo, como estaba antes de adoptarla' }
    } else {
        if ($state.adopted) { Write-Warn 'No se encontro la copia de la tarea adoptada; se elimina la gestionada.' }
        Unregister-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath -Confirm:$false -ErrorAction SilentlyContinue
        Write-Ok "Tarea $($script:TaskName) eliminada"
    }

    if ($state.envChanged) {
        $cur = Get-UserEnv
        if ($cur -eq $script:PipePath) {
            if ([string]::IsNullOrEmpty($state.envPrevious)) { Set-UserEnv $null; Write-Ok "$script:EnvName de usuario eliminado" }
            else { Set-UserEnv $state.envPrevious; Write-Ok "$script:EnvName de usuario restaurado a `"$($state.envPrevious)`"" }
        } else { Write-Warn "$script:EnvName de usuario cambio despues de instalar (`"$cur`"); no se modifica" }
    }

    if ($state.serviceChanged -and $state.servicePrevious) {
        $sp = $state.servicePrevious
        Write-Host "  El servicio ssh-agent de Windows se deshabilito al instalar (antes: $($sp.Status), inicio $($sp.StartType))."
        if (Confirm-Action '  Restaurarlo ahora (requiere UAC)?') {
            if (Invoke-Elevated "Set-Service -Name ssh-agent -StartupType $($sp.StartType); if ('$($sp.Status)' -eq 'Running') { Start-Service -Name ssh-agent }") { Write-Ok 'Servicio ssh-agent restaurado' }
            else { Write-Fail 'No se pudo restaurar el servicio ssh-agent' }
        } else {
            Write-Warn 'El servicio ssh-agent sigue deshabilitado'
            Write-Hint "Como administrador: Set-Service -Name ssh-agent -StartupType $($sp.StartType)$(if ($sp.Status -eq 'Running') { '; Start-Service ssh-agent' })"
        }
    }
    Remove-Item -LiteralPath $script:StateDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Ok 'Estado de la herramienta eliminado. Bovedas, llaves y ~/.ssh no se tocaron.'
}

# =========================================================== status/doctor ===
function Invoke-Checks([string]$Mode, [string]$WantVault) {
    $result = @{ TaskOk = $false; Probe = $null }

    Write-Title '1. Proton Pass CLI'
    $exe = Find-PassCli
    $session = $false
    if ($exe) {
        Write-Ok "pass-cli encontrado: $exe ($(Get-PassCliVersion $exe))"
        $sessionState = Get-PassSessionState $exe
        $session = ($sessionState -eq 'ok')
        Write-SessionCheck $sessionState
    } else {
        Write-Fail 'pass-cli.exe no esta instalado o no esta en el PATH'
        Write-Hint 'Instala: Invoke-WebRequest -Uri https://proton.me/download/pass-cli/install.ps1 -OutFile install.ps1; .\install.ps1'
    }

    Write-Title '2. Inicio automatico (tarea programada)'
    $task = Get-AgentTask
    $ti = Get-TaskAgentInfo $task
    if (-not $task) {
        Write-Fail "No existe la tarea $($script:TaskName)"
        Write-Hint "Instala: $script:SelfCmd install -VaultName `"<boveda>`""
    } else {
        $origin = if ($ti.Managed -and (Test-Managed)) { $s = Read-State; if ($s.adopted) { "adoptada por $script:ToolId" } else { "gestionada por $script:ToolId" } } else { 'manual (no creada por la herramienta)' }
        Write-Ok "Tarea $($script:TaskPath)$($script:TaskName) - $origin (estado: $($task.State))"
        if ($task.State -eq 'Disabled') { Write-Fail 'La tarea esta deshabilitada'; Write-Hint "Enable-ScheduledTask -TaskName $($script:TaskName)" }
        if ($ti.LogonTrigger) { Write-Ok 'Disparador: al iniciar sesion' } else { Write-Fail 'La tarea no tiene disparador de inicio de sesion'; Write-Hint 'Reinstala con install (o -Adopt si es manual)' }
        $taskSid = ConvertTo-Sid $ti.UserId
        if ($taskSid -and $taskSid -eq (Get-CurrentUserSid)) { Write-Ok "Se ejecuta como el usuario actual ($(Get-CurrentUserId))" }
        else { Write-Fail "La tarea se ejecuta como '$($ti.UserId)', no como $(Get-CurrentUserId)"; Write-Hint 'Reinstala desde la sesion del usuario correcto' }
        if ($ti.Execute -and [System.IO.Path]::IsPathRooted($ti.Execute) -and (Test-Path -LiteralPath $ti.Execute)) { Write-Ok "Ejecutable: $($ti.Execute)" }
        else { Write-Fail "El ejecutable de la tarea no es una ruta absoluta existente: $($ti.Execute)"; Write-Hint 'Reinstala con install (o -Adopt si es manual)' }
        if ($exe -and $ti.Execute -and $ti.Execute -ne $exe -and $Mode -eq 'doctor') { Write-Warn "La tarea usa $($ti.Execute) pero en el PATH esta $exe" }
        switch ($ti.Mode) {
            'daemon start' { Write-Ok 'Accion: pass-cli ssh-agent daemon start (segundo plano)' }
            'start' { Write-Warn 'La tarea usa ssh-agent start, que deja una ventana de consola abierta'; Write-Hint 'Adopta la tarea para usar daemon start: install -VaultName "<boveda>" -Adopt' }
            default { Write-Fail "Accion no reconocida: $($ti.Arguments)" }
        }
        if ($ti.Vault) {
            if ($WantVault -and $WantVault -cne $ti.Vault) { Write-Fail "Boveda configurada `"$($ti.Vault)`" distinta de la esperada `"$WantVault`" (comparacion exacta)"; Write-Hint "Corrige con: $script:SelfCmd install -VaultName `"$WantVault`"" }
            else { Write-Ok "Boveda configurada: `"$($ti.Vault)`"$(if ($WantVault) { ' (coincide exactamente)' })" }
            if ($Mode -eq 'doctor' -and $session) {
                $vaults = Get-VaultNames $exe
                if ($null -ne $vaults -and -not ($vaults -ccontains $ti.Vault)) { Write-Fail "La boveda `"$($ti.Vault)`" no existe en la cuenta (nombre exacto)"; Write-Hint 'Revisa: pass-cli vault list' }
                elseif ($null -ne $vaults) { Write-Ok "La boveda `"$($ti.Vault)`" existe en la cuenta" }
            }
        } else { Write-Warn 'La tarea no indica --vault-name; el agente cargara llaves de todas las bovedas' }
        try {
            $tinfo = Get-ScheduledTaskInfo -TaskName $script:TaskName -TaskPath $script:TaskPath
            $code = [int64]$tinfo.LastTaskResult
            if ($code -eq 0 -or $code -eq 0x41301) { Write-Ok "Ultima ejecucion: $($tinfo.LastRunTime) (resultado 0x$('{0:X}' -f $code))" }
            elseif ($code -eq 0x41303) { Write-Warn 'La tarea aun no se ha ejecutado'; Write-Hint "Start-ScheduledTask -TaskName $($script:TaskName)  (o cierra y vuelve a iniciar sesion)" }
            else { Write-Fail "Ultima ejecucion fallida: resultado 0x$('{0:X}' -f $code) ($($tinfo.LastRunTime))"; Write-Hint "Revisa la sesion (pass-cli info) y el log $script:LogFile" }
        } catch { Write-Warn 'No se pudo leer el historial de la tarea' }
        $result.TaskOk = ($task.State -ne 'Disabled')
    }

    Write-Title '3. Agente, named pipe y SSH_AUTH_SOCK'
    if ($exe) {
        $ds = Get-DaemonStatus $exe
        if ($ds -match '^running') { Write-Ok "pass-cli ssh-agent daemon status: $ds" }
        elseif ($ti.Mode -eq 'start') { Write-Ok "daemon status: $ds (la tarea usa ssh-agent start, no el daemon)" }
        else { Write-Fail "pass-cli ssh-agent daemon status: $ds"; Write-Hint "Inicia la tarea: Start-ScheduledTask -TaskName $($script:TaskName)  (si queda 'degraded': pass-cli ssh-agent daemon stop y vuelve a iniciarla)" }
    }
    if (Test-PipeExists) { Write-Ok "Named pipe $script:PipePath disponible" }
    else { Write-Fail "No existe el named pipe $script:PipePath"; Write-Hint "Start-ScheduledTask -TaskName $($script:TaskName)" }
    $userVal = Get-UserEnv
    $machineVal = Get-MachineEnv
    $procVal = [Environment]::GetEnvironmentVariable($script:EnvName, 'Process')
    if ($userVal -eq $script:PipePath) { Write-Ok "$script:EnvName persistente (usuario) = $userVal" }
    elseif ($userVal) { Write-Fail "$script:EnvName persistente (usuario) = $userVal"; Write-Hint 'Reemplazalo: install -VaultName "<boveda>" -ReplaceSshAuthSock' }
    elseif ($machineVal -eq $script:PipePath) { Write-Ok "$script:EnvName persistente (equipo) = $machineVal" }
    else {
        $prof = @(Get-ProfileDefinitions | Where-Object { $_.Value -eq $script:PipePath })
        if ($prof.Count) { Write-Warn "$script:EnvName solo se define en el perfil de PowerShell ($($prof[0].Path)); cmd, Git y otras apps no lo veran" ; Write-Hint 'Ejecuta install para guardarlo como variable de usuario' }
        else { Write-Fail "$script:EnvName no esta definido de forma persistente"; Write-Hint 'Ejecuta install' }
    }
    if ($machineVal -and $machineVal -ne $script:PipePath) { Write-Warn "Variable de equipo $script:EnvName = $machineVal (la de usuario tiene prioridad)" }
    foreach ($d in @(Get-ProfileDefinitions)) { if ($d.Value -ne $script:PipePath) { Write-Warn "El perfil $($d.Path):$($d.Line) sobrescribe $script:EnvName con $($d.Value)" } }
    if (-not $procVal) { Write-Warn "$script:EnvName no esta definido en esta terminal"; Write-Hint 'Abre una terminal nueva (las abiertas antes de install no lo heredan)' }
    elseif ($procVal -eq $script:PipePath) { Write-Ok "$script:EnvName de esta terminal coincide" }
    else { Write-Warn "$script:EnvName de esta terminal es $procVal"; Write-Hint 'Abre una terminal nueva' }

    Write-Title '4. ssh-add -l (OpenSSH nativo)'
    $probe = Test-Agent
    $result.Probe = $probe
    $nativeSshAdd = Get-NativeSshAdd
    if ($nativeSshAdd) { Write-Ok "ssh-add nativo: $nativeSshAdd" }
    switch ($probe.Kind) {
        'keys' { Write-Ok "El agente responde con $($probe.Lines.Count) huella(s) publica(s):"; $probe.Lines | ForEach-Object { Write-Host "         $_" } }
        'empty' { Write-Warn 'El agente responde pero no tiene llaves'; Write-Hint "Comprueba la boveda: pass-cli ssh-agent debug --vault-name `"$(if ($ti.Vault) { $ti.Vault } else { '<boveda>' })`"" }
        'missing' { Write-Fail 'No se encontro ssh-add.exe de OpenSSH para Windows'; Write-Hint 'Instala la caracteristica opcional "Cliente OpenSSH"' }
        default { Write-Fail "Agente inaccesible en $script:PipePath (ssh-add -l codigo $($probe.ExitCode): $(($probe.Output -split "`n")[0]))"; Write-Hint 'Revisa las secciones 2, 3 y 5' }
    }
    foreach ($name in 'ssh-add', 'ssh') {
        $c = Get-Command "$name.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($c -and $c.Source -notlike "$env:WINDIR\*") {
            Write-Warn "$name.exe del PATH es $($c.Source), no el de OpenSSH de Windows; no usa el named pipe"
            if ($name -eq 'ssh') { Write-Hint 'Para Git: git config --global core.sshCommand C:/Windows/System32/OpenSSH/ssh.exe' }
        }
    }

    Write-Title '5. Conflictos'
    $svc = Get-WinSshAgentService
    if (-not $svc) { Write-Ok 'Servicio ssh-agent de Windows no instalado' }
    elseif ($svc.Status -eq 'Running') { Write-Fail "El servicio ssh-agent de Windows esta en ejecucion (inicio: $($svc.StartType)) y ocupa $script:PipePath"; Write-Hint 'Autoriza el cambio con: install -VaultName "<boveda>" -DisableWindowsSshAgent  (sshd no se toca)' }
    elseif ([string]$svc.StartType -eq 'Automatic') { Write-Warn 'El servicio ssh-agent de Windows esta detenido pero con inicio Automatico: ocupara el pipe al reiniciar'; Write-Hint 'install -VaultName "<boveda>" -DisableWindowsSshAgent' }
    else { Write-Ok "Servicio ssh-agent de Windows: $($svc.Status), inicio $($svc.StartType)" }
    $others = @(Get-OtherAgentTasks)
    if ($others.Count) { $others | ForEach-Object { Write-Fail "Otra tarea lanza pass-cli ssh-agent: $($_.TaskPath)$($_.TaskName)" } } else { Write-Ok 'No hay otras tareas de pass-cli ssh-agent' }
    $procs = @(Get-Process -Name 'pass-cli' -ErrorAction SilentlyContinue)
    if ($procs.Count -gt 1) { Write-Warn "Hay $($procs.Count) procesos pass-cli en ejecucion (pid $($procs.Id -join ', '))" }
    if ($Mode -eq 'doctor' -and (Test-Path -LiteralPath $script:LogFile)) { Write-Hint "Log del agente: $script:LogFile" }
    return $result
}

function Invoke-Status {
    Write-Host 'Proton Pass SSH agent - estado (Windows)' -ForegroundColor Cyan
    $r = Invoke-Checks 'status' $VaultName
    Write-Host ''
    if ($r.TaskOk -and $r.Probe -and ($r.Probe.Kind -eq 'keys' -or $r.Probe.Kind -eq 'empty')) { Write-Host 'Resumen: inicio automatico registrado y agente respondiendo.'; return 0 }
    Write-Host "Resumen: hay problemas. Ejecuta $script:DoctorCmd para el diagnostico detallado."
    return 1
}
function Invoke-Doctor {
    Write-Host 'Proton Pass SSH agent - diagnostico (Windows, solo lectura)' -ForegroundColor Cyan
    [void](Invoke-Checks 'doctor' $VaultName)
    Write-Host ''
    Write-Host "Resultado: $script:NFail FAIL, $script:NWarn WARN"
    if ($script:NFail -eq 0) { return 0 } else { return 1 }
}

# -------------------------------------------------------------------- main --
if ($env:PPSA_NO_MAIN) { return }
$exitCode = 0
try {
    switch ($Command) {
        'install' { Invoke-Install }
        'uninstall' { Invoke-Uninstall; if ($script:NFail) { $exitCode = 1 } }
        'status' { $exitCode = Invoke-Status }
        'doctor' { $exitCode = Invoke-Doctor }
        default {
            Write-Host "$script:ToolId $script:ToolVersion - agente SSH de Proton Pass CLI en Windows"
            Write-Host "  $script:SelfCmd install -VaultName `"<boveda>`" [-Adopt] [-ReplaceSshAuthSock] [-DisableWindowsSshAgent] [-PassCliPath <ruta>]"
            Write-Host "  $script:SelfCmd status [-VaultName `"<boveda>`"]"
            Write-Host "  $script:SelfCmd doctor [-VaultName `"<boveda>`"]"
            Write-Host "  $script:SelfCmd uninstall"
        }
    }
} catch [System.OperationCanceledException] {
    $exitCode = 1
} catch {
    Write-Host "Error inesperado: $($_.Exception.Message)" -ForegroundColor Red
    $exitCode = 1
}
# Como scriptblock (irm), `exit` cerraria la ventana de PowerShell del usuario.
if ($script:FromFile) { exit $exitCode }
$global:LASTEXITCODE = $exitCode
