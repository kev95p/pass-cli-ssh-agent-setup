#!/bin/bash
# doctor.sh - Diagnostico de solo lectura del agente SSH de Proton Pass en macOS.
#   ./doctor.sh                       # comprueba la configuracion actual
#   ./doctor.sh --vault "SSH Macbook" # ademas compara la boveda exacta
#   curl -fsSL <base>/macos/doctor.sh | bash -s -- --vault "SSH Macbook"
# Devuelve 0 si pasan las comprobaciones esenciales y 1 si falla alguna.
ppsa_doctor() {
  local base="${PPSA_BASE_URL:-https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main}"
  local self="${BASH_SOURCE[0]:-}" dir script rc
  if [ -n "$self" ] && [ -f "$self" ]; then
    dir=$(cd "$(dirname "$self")" && pwd)
    if [ -f "$dir/pass-ssh-agent.sh" ]; then
      /bin/bash "$dir/pass-ssh-agent.sh" doctor "$@"
      return $?
    fi
  fi
  # Ejecutado con `curl | bash` o sin el script principal al lado: se descarga.
  script=$(curl -fsSL "$base/macos/pass-ssh-agent.sh") || { echo "Error: no se pudo descargar $base/macos/pass-ssh-agent.sh" >&2; return 1; }
  PPSA_BASE_URL="$base" /bin/bash -c "$script" pass-ssh-agent.sh doctor "$@"
  rc=$?
  return $rc
}
ppsa_doctor "$@" </dev/null
