#Requires -Version 5.1
<#
.SYNOPSIS
  Diagnostico de solo lectura del agente SSH de Proton Pass en Windows.
.DESCRIPTION
  Muestra OK/WARN/FAIL por comprobacion y devuelve 0 si pasan las esenciales, 1 si falla alguna.
  No eleva privilegios ni muestra claves privadas, tokens o contrasenas.
.EXAMPLE
  .\doctor.ps1
.EXAMPLE
  .\doctor.ps1 -VaultName "SSH Windows"
.EXAMPLE
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main/windows/doctor.ps1))) -VaultName "SSH Windows"
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$VaultName,
    [string]$PassCliPath
)
$fromFile = ($MyInvocation.MyCommand.CommandType -eq 'ExternalScript')
$params = @{ Command = 'doctor' }
if ($VaultName) { $params.VaultName = $VaultName }
if ($PassCliPath) { $params.PassCliPath = $PassCliPath }

$main = if ($fromFile -and $PSScriptRoot) { Join-Path $PSScriptRoot 'pass-ssh-agent.ps1' } else { $null }
if ($main -and (Test-Path -LiteralPath $main)) {
    & $main @params
} else {
    # Ejecutado con irm o sin el script principal al lado: se descarga.
    $base = if ($env:PPSA_BASE_URL) { $env:PPSA_BASE_URL } else { 'https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main' }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $code = Invoke-RestMethod -Uri "$base/windows/pass-ssh-agent.ps1" -UseBasicParsing
    } catch {
        Write-Host "Error: no se pudo descargar $base/windows/pass-ssh-agent.ps1 ($($_.Exception.Message))" -ForegroundColor Red
        if ($fromFile) { exit 1 } else { $global:LASTEXITCODE = 1; return }
    }
    & ([scriptblock]::Create($code)) @params
}
if ($fromFile) { exit $LASTEXITCODE }
