#!/bin/bash
# pass-ssh-agent.sh - Configura el agente SSH de Proton Pass CLI en macOS.
#
#   pass-ssh-agent.sh install --vault "SSH Macbook" [--adopt] [--replace-sock]
#   pass-ssh-agent.sh status
#   pass-ssh-agent.sh doctor [--vault "SSH Macbook"]
#   pass-ssh-agent.sh uninstall
#
# Tambien se puede ejecutar sin clonar el repositorio:
#   curl -fsSL <base>/macos/pass-ssh-agent.sh | bash -s -- install --vault "SSH Macbook"
#
# Compatible con /bin/bash 3.2 (el de macOS). Las claves privadas nunca salen
# de Proton Pass: la herramienta solo registra el LaunchAgent, configura
# SSH_AUTH_SOCK y consulta huellas publicas con `ssh-add -l`.

# shellcheck disable=SC2016,SC2088  # literales $HOME y ~ intencionados
set -u

TOOL_ID="pass-cli-ssh-agent-setup"
TOOL_VERSION="1.1.1"
BASE_URL="${PPSA_BASE_URL:-https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main}"

# Ejecutado desde un archivo o con `curl ... | bash` (sin archivo propio).
SELF="${BASH_SOURCE[0]:-}"
if [ -n "$SELF" ] && [ -f "$SELF" ]; then
  SELF_CMD="$SELF"
  DOCTOR_CMD="$(dirname "$SELF")/doctor.sh"
else
  SELF_CMD="curl -fsSL $BASE_URL/macos/pass-ssh-agent.sh | bash -s --"
  DOCTOR_CMD="curl -fsSL $BASE_URL/macos/doctor.sh | bash -s --"
fi

# Variables PPSA_* permiten ejecutar la herramienta en un entorno de prueba
# (HOME simulado, otra etiqueta y otro socket) sin tocar la configuracion real.
HOME_DIR="${PPSA_HOME:-$HOME}"
LABEL="${PPSA_LABEL:-com.proton.pass-cli.ssh-agent}"
DEFAULT_SOCK="$HOME_DIR/.ssh/proton-pass-agent.sock"
SOCK="${PPSA_SOCKET:-$DEFAULT_SOCK}"
LA_DIR="$HOME_DIR/Library/LaunchAgents"
PLIST="$LA_DIR/$LABEL.plist"
STATE_DIR="$HOME_DIR/Library/Application Support/$TOOL_ID"
STATE_FILE="$STATE_DIR/state"
LOG_DIR="$HOME_DIR/Library/Logs/$TOOL_ID"
LOG_FILE="$LOG_DIR/agent.log"
SSH_ADD="${PPSA_SSH_ADD:-/usr/bin/ssh-add}"
UID_NUM=$(id -u)
DOMAIN="gui/$UID_NUM"
BLOCK_BEGIN="# >>> $TOOL_ID >>>"
BLOCK_END="# <<< $TOOL_ID <<<"
DISABLED_PREFIX="# [$TOOL_ID disabled] "

# ---------------------------------------------------------------- salida ----
if [ -t 1 ]; then
  C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_FAIL=$'\033[31m'; C_DIM=$'\033[2m'; C_B=$'\033[1m'; C_0=$'\033[0m'
else
  C_OK=; C_WARN=; C_FAIL=; C_DIM=; C_B=; C_0=
fi
N_FAIL=0
N_WARN=0
ok()    { printf '  %s[OK]  %s %s\n' "$C_OK" "$C_0" "$1"; }
warn()  { N_WARN=$((N_WARN + 1)); printf '  %s[WARN]%s %s\n' "$C_WARN" "$C_0" "$1"; }
fail()  { N_FAIL=$((N_FAIL + 1)); printf '  %s[FAIL]%s %s\n' "$C_FAIL" "$C_0" "$1"; }
hint()  { printf '         %s-> %s%s\n' "$C_DIM" "$1" "$C_0"; }
say()   { printf '%s\n' "$*"; }
title() { printf '\n%s%s%s\n' "$C_B" "$1" "$C_0"; }
die()   { printf '%sError:%s %s\n' "$C_FAIL" "$C_0" "$1" >&2; [ $# -gt 1 ] && printf '  -> %s\n' "$2" >&2; exit 1; }
tilde() { case $1 in "$HOME_DIR"/*) printf '~/%s' "${1#"$HOME_DIR"/}" ;; *) printf '%s' "$1" ;; esac; }

confirm() {
  # Pregunta en la terminal (/dev/tty), tambien con `curl ... | bash`, donde stdin
  # es el propio script. Sin terminal la respuesta es "no".
  [ -n "${PPSA_NONINTERACTIVE:-}" ] && return 1
  { : </dev/tty; } 2>/dev/null || return 1
  local ans
  printf '%s [s/N] ' "$1" >/dev/tty
  read -r ans </dev/tty || return 1
  case $ans in s|S|si|SI|Si|y|Y|yes|YES) return 0 ;; esac
  return 1
}

# Ejecuta un comando con limite de tiempo (macOS no trae `timeout`).
with_timeout() {
  local secs=$1; shift
  "$@" &
  local pid=$!
  ( sleep "$secs"; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  local watcher=$!
  wait "$pid"
  local rc=$?
  kill "$watcher" 2>/dev/null
  wait "$watcher" 2>/dev/null
  return $rc
}

# ------------------------------------------------------------- pass-cli -----
PC=""
PC_VERSION=""
find_pass_cli() {
  local p
  if [ -n "${PPSA_PASS_CLI:-}" ]; then
    [ -x "$PPSA_PASS_CLI" ] && { printf '%s' "$PPSA_PASS_CLI"; return 0; }
    return 1
  fi
  p=$(command -v pass-cli 2>/dev/null)
  case $p in /*) [ -x "$p" ] && { printf '%s' "$p"; return 0; } ;; esac
  for p in /opt/homebrew/bin/pass-cli /usr/local/bin/pass-cli "$HOME/.local/bin/pass-cli" "$HOME/bin/pass-cli"; do
    [ -x "$p" ] && { printf '%s' "$p"; return 0; }
  done
  return 1
}
load_pass_cli() {
  PC=$(find_pass_cli) || { PC=""; return 1; }
  PC_VERSION=$("$PC" --version 2>/dev/null | head -n 1)
  return 0
}
# 0 = sesion activa, 1 = sin sesion, 2 = el llavero no es accesible desde este
# proceso (p. ej. una sesion SSH con el llavero bloqueado): no se puede confirmar.
session_state() {
  local out
  [ -n "$PC" ] || return 1
  out=$(with_timeout 20 "$PC" info 2>&1) && return 0
  printf '%s' "$out" | grep -qiE 'keychain|keyring|NoStorageAccess|interaction is not allowed' && return 2
  return 1
}
has_session() { session_state; }

# Imprime los nombres de las bovedas, uno por linea (usa plutil, que lee JSON).
list_vaults() {
  local json i name
  json=$(with_timeout 30 "$PC" vault list --output json 2>/dev/null) || return 1
  i=0
  while name=$(printf '%s' "$json" | plutil -extract "vaults.$i.name" raw -o - - 2>/dev/null); do
    printf '%s\n' "$name"
    i=$((i + 1))
  done
  [ "$i" -gt 0 ]
}
vault_exists() { list_vaults | grep -qxF -- "$1"; }

# ---------------------------------------------------------------- estado ----
state_get() { [ -f "$STATE_FILE" ] && sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1; }
is_managed() { [ -f "$STATE_FILE" ] && [ "$(state_get label)" = "$LABEL" ]; }

# ------------------------------------------------------------ launchd -------
JOB_INFO=""
JOB_LOADED=0
JOB_STATE=""
JOB_PID=""
JOB_LAST_EXIT=""
load_job() {
  if JOB_INFO=$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null); then JOB_LOADED=1; else JOB_LOADED=0; JOB_INFO=""; fi
  JOB_STATE=$(printf '%s\n' "$JOB_INFO" | sed -n 's/^[[:space:]]*state = //p' | head -n 1)
  JOB_PID=$(printf '%s\n' "$JOB_INFO" | sed -n 's/^[[:space:]]*pid = //p' | head -n 1)
  JOB_LAST_EXIT=$(printf '%s\n' "$JOB_INFO" | sed -n 's/^[[:space:]]*last exit code = //p' | head -n 1)
}

# Lee ProgramArguments de un plist: deja PL_PROG, PL_VAULT, PL_SOCK, PL_MODE.
PL_PROG=""; PL_VAULT=""; PL_SOCK=""; PL_MODE=""; PL_HAS_VAULT=0
read_plist() {
  local f=$1 i=0 a prev="" args=""
  PL_PROG=""; PL_VAULT=""; PL_SOCK=""; PL_MODE=""; PL_HAS_VAULT=0
  [ -f "$f" ] || return 1
  if ! plutil -extract ProgramArguments.0 raw -o - "$f" >/dev/null 2>&1; then
    PL_PROG=$(plutil -extract Program raw -o - "$f" 2>/dev/null)
    return 0
  fi
  while a=$(plutil -extract "ProgramArguments.$i" raw -o - "$f" 2>/dev/null); do
    [ "$i" -eq 0 ] && PL_PROG=$a
    case $prev in
      --vault-name) PL_VAULT=$a; PL_HAS_VAULT=1 ;;
      --socket-path) PL_SOCK=$a ;;
    esac
    args="$args $a"
    prev=$a
    i=$((i + 1))
  done
  case $args in
    *" ssh-agent daemon start"*) PL_MODE="daemon start" ;;
    *" ssh-agent start"*) PL_MODE="start" ;;
    *) PL_MODE="desconocido" ;;
  esac
  [ -z "$PL_SOCK" ] && PL_SOCK=$DEFAULT_SOCK
  return 0
}

# Otros LaunchAgents del usuario que lanzan `pass-cli ssh-agent`.
other_agent_plists() {
  local f
  for f in "$LA_DIR"/*.plist; do
    [ -f "$f" ] || continue
    [ "$f" = "$PLIST" ] && continue
    if grep -q 'pass-cli' "$f" 2>/dev/null && grep -q '<string>ssh-agent</string>' "$f" 2>/dev/null; then
      printf '%s\n' "$f"
    fi
  done
}

socket_owner() { [ -S "$SOCK" ] && lsof -t -- "$SOCK" 2>/dev/null | head -n 1; }

# --------------------------------------------------------------- agente -----
PROBE_RC=0
PROBE_OUT=""
PROBE_KIND=""   # keys | empty | unreachable
probe_agent() {
  local sock=${1:-$SOCK}
  PROBE_OUT=$(SSH_AUTH_SOCK="$sock" with_timeout 10 "$SSH_ADD" -l 2>&1)
  PROBE_RC=$?
  if [ "$PROBE_RC" -eq 0 ]; then PROBE_KIND=keys
  elif [ "$PROBE_RC" -eq 1 ] && printf '%s' "$PROBE_OUT" | grep -qi 'no identities'; then PROBE_KIND=empty
  else PROBE_KIND=unreachable
  fi
}

# ------------------------------------------------------- shell / SSH_AUTH_SOCK
user_shell() {
  local s
  if [ -n "${PPSA_SHELL:-}" ]; then s=$PPSA_SHELL
  else s=$(dscl . -read "/Users/$(id -un)" UserShell 2>/dev/null | awk '{print $2}'); [ -z "$s" ] && s=${SHELL:-}
  fi
  basename "${s:-unknown}"
}
rc_file_for_shell() {
  case $1 in
    zsh) printf '%s' "$HOME_DIR/.zshrc" ;;
    bash) printf '%s' "$HOME_DIR/.bash_profile" ;;
    *) return 1 ;;
  esac
}
# Valor que escribimos en el bloque gestionado.
sock_literal() {
  if [ "$SOCK" = "$HOME/.ssh/proton-pass-agent.sock" ]; then printf '%s' '$HOME/.ssh/proton-pass-agent.sock'
  else printf '%s' "$SOCK"
  fi
}
# Lineas que asignan SSH_AUTH_SOCK fuera de nuestro bloque: "N<TAB>linea".
rc_foreign_defs() {
  [ -f "$1" ] || return 0
  awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
    $0 == b { inb = 1; next }
    $0 == e { inb = 0; next }
    !inb && $0 ~ /^[[:space:]]*(export[[:space:]]+)?SSH_AUTH_SOCK=/ { print NR "\t" $0 }' "$1"
}
rc_has_block() { [ -f "$1" ] && grep -qxF -- "$BLOCK_BEGIN" "$1"; }
rc_has_disabled() { [ -f "$1" ] && grep -qF -- "$DISABLED_PREFIX" "$1"; }
# Normaliza el valor de una asignacion para compararlo con $SOCK.
norm_sock_value() {
  local v=$1
  v=${v#*SSH_AUTH_SOCK=}
  v=${v%%[[:space:]]#*}
  v=${v%%;*}
  v=$(printf '%s' "$v" | sed 's/[[:space:]]*$//')
  case $v in \"*\") v=${v#\"}; v=${v%\"} ;; \'*\') v=${v#\'}; v=${v%\'} ;; esac
  case $v in
    '$HOME/'*) v="$HOME_DIR/${v#\$HOME/}" ;;
    '${HOME}/'*) v="$HOME_DIR/${v#\$\{HOME\}/}" ;;
    '~/'*) v="$HOME_DIR/${v#\~/}" ;;
  esac
  printf '%s' "$v"
}
# Valor persistente efectivo (ultima asignacion del archivo): "fuente<TAB>valor".
persistent_sock() {
  local rc=$1 last="" src=""
  [ -f "$rc" ] || return 1
  last=$(awk '$0 ~ /^[[:space:]]*(export[[:space:]]+)?SSH_AUTH_SOCK=/ { l = NR "\t" $0 } END { print l }' "$rc")
  [ -n "$last" ] || return 1
  src="$(tilde "$rc"):${last%%	*}"
  if rc_has_block "$rc" && awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" -v n="${last%%	*}" '
      $0 == b { inb = 1 } NR == n { exit !inb } $0 == e { inb = 0 }' "$rc"; then
    src="$src (bloque gestionado)"
  else
    src="$src (manual)"
  fi
  printf '%s\t%s' "$src" "$(norm_sock_value "${last#*	}")"
}

block_text() {
  printf '%s\n' "$BLOCK_BEGIN"
  printf '%s\n' "# Gestionado por $TOOL_ID. Se elimina con: pass-ssh-agent.sh uninstall"
  printf 'export SSH_AUTH_SOCK="%s"\n' "$(sock_literal)"
  printf '%s\n' "$BLOCK_END"
}
# Reescribe el archivo conservando el inodo (y los enlaces simbolicos de dotfiles).
rewrite_file() { local f=$1 tmp=$2; cat "$tmp" > "$f" && rm -f "$tmp"; }
rc_write_block() {
  local rc=$1 tmp blk
  tmp=$(mktemp "${TMPDIR:-/tmp}/ppsa.XXXXXX") || return 1
  blk=$(block_text)
  if rc_has_block "$rc"; then
    # BSD awk no acepta saltos de linea en -v: el bloque va por ENVIRON.
    PPSA_BLOCK="$blk" awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
      $0 == b { print ENVIRON["PPSA_BLOCK"]; skip = 1; next }
      skip && $0 == e { skip = 0; next }
      !skip { print }' "$rc" > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    if [ -s "$rc" ]; then
      cat "$rc" > "$tmp" || { rm -f "$tmp"; return 1; }
      [ -n "$(tail -c 1 "$rc")" ] && printf '\n' >> "$tmp"
      printf '\n' >> "$tmp"
    fi
    printf '%s\n' "$blk" >> "$tmp"
  fi
  rewrite_file "$rc" "$tmp"
}
rc_remove_block() {
  local rc=$1 tmp
  rc_has_block "$rc" || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/ppsa.XXXXXX") || return 1
  # Quita el bloque y la linea en blanco separadora que se anadio delante.
  awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
    $0 == b { skip = 1; held = 0; next }
    skip && $0 == e { skip = 0; next }
    skip { next }
    { if (held) { print ""; held = 0 } if ($0 == "") { held = 1; next } print }
    END { if (held) print "" }' "$rc" > "$tmp" || { rm -f "$tmp"; return 1; }
  rewrite_file "$rc" "$tmp"
}
rc_disable_foreign() {
  local rc=$1 tmp
  tmp=$(mktemp "${TMPDIR:-/tmp}/ppsa.XXXXXX") || return 1
  awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" -v p="$DISABLED_PREFIX" '
    $0 == b { inb = 1; print; next }
    $0 == e { inb = 0; print; next }
    !inb && $0 ~ /^[[:space:]]*(export[[:space:]]+)?SSH_AUTH_SOCK=/ { print p $0; next }
    { print }' "$rc" > "$tmp" || { rm -f "$tmp"; return 1; }
  rewrite_file "$rc" "$tmp"
}
rc_enable_disabled() {
  local rc=$1 tmp
  rc_has_disabled "$rc" || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/ppsa.XXXXXX") || return 1
  awk -v p="$DISABLED_PREFIX" 'index($0, p) == 1 { print substr($0, length(p) + 1); next } { print }' "$rc" > "$tmp" || { rm -f "$tmp"; return 1; }
  rewrite_file "$rc" "$tmp"
}

# ---------------------------------------------------------------- plist -----
xml_escape() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }
plist_text() {
  local prog vault sock
  prog=$(xml_escape "$1"); vault=$(xml_escape "$2"); sock=$(xml_escape "$SOCK")
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- Gestionado por $TOOL_ID $TOOL_VERSION. No editar a mano: usa pass-ssh-agent.sh install/uninstall. -->
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$LABEL")</string>
  <key>ProgramArguments</key>
  <array>
    <string>$prog</string>
    <string>ssh-agent</string>
    <string>start</string>
    <string>--vault-name</string>
    <string>$vault</string>
    <string>--socket-path</string>
    <string>$sock</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>ThrottleInterval</key>
  <integer>30</integer>
  <key>ProcessType</key>
  <string>Background</string>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_FILE")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_FILE")</string>
</dict>
</plist>
EOF
}

job_bootout() {
  load_job
  [ "$JOB_LOADED" -eq 1 ] || return 0
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null
  local i=0
  while [ $i -lt 20 ]; do
    launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || return 0
    sleep 0.5; i=$((i + 1))
  done
  return 1
}
job_bootstrap() {
  launchctl enable "$DOMAIN/$LABEL" 2>/dev/null
  launchctl bootstrap "$DOMAIN" "$1"
}
cleanup_stale_socket() {
  if [ -S "$SOCK" ] && [ -z "$(socket_owner)" ]; then rm -f -- "$SOCK"; fi
}
wait_for_agent() {
  local i=0
  while [ $i -lt 40 ]; do
    probe_agent "$SOCK"
    [ "$PROBE_KIND" != unreachable ] && return 0
    sleep 0.5; i=$((i + 1))
  done
  return 1
}
print_fingerprints() {
  printf '%s\n' "$PROBE_OUT" | while IFS= read -r l; do [ -n "$l" ] && printf '         %s\n' "$l"; done
}

# ================================================================ install ===
cmd_install() {
  local vault="" adopt=0 replace=0
  while [ $# -gt 0 ]; do
    case $1 in
      --vault|--vault-name) [ $# -ge 2 ] || die "Falta el valor de $1"; vault=$2; shift 2 ;;
      --vault=*|--vault-name=*) vault=${1#*=}; shift ;;
      --adopt) adopt=1; shift ;;
      --replace-sock) replace=1; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) die "Opcion desconocida: $1" ;;
      *) [ -z "$vault" ] || die "Argumento inesperado: $1"; vault=$1; shift ;;
    esac
  done
  [ -n "$vault" ] || die "El nombre de la boveda es obligatorio." "Ejemplo: $SELF_CMD install --vault \"SSH Macbook\""
  case $vault in *$'\n'*|*$'\r'*) die "El nombre de la boveda no puede contener saltos de linea." ;; esac
  [ "$UID_NUM" -ne 0 ] || die "No ejecutes la herramienta con sudo; el LaunchAgent es del usuario actual."

  title "Instalando el agente SSH de Proton Pass (macOS) - boveda \"$vault\""

  # 1. Comprobaciones previas (sin cambios todavia).
  load_pass_cli || die "No se encontro pass-cli." "Instala Proton Pass CLI: brew install protonpass/tap/pass-cli  (o: curl -fsSL https://proton.me/download/pass-cli/install.sh | bash)"
  ok "pass-cli: $PC ($PC_VERSION)"
  session_state
  case $? in
    0) ;;
    2) die "pass-cli no puede acceder al llavero desde esta sesion (p. ej. SSH)." "Ejecuta install en Terminal dentro de tu sesion de macOS." ;;
    *) die "No hay una sesion activa de Proton Pass CLI." "Inicia sesion con: pass-cli login   y vuelve a ejecutar install." ;;
  esac
  ok "Sesion de Proton Pass activa"
  if ! list_vaults >/dev/null; then die "No se pudo obtener la lista de bovedas (pass-cli vault list)." "Comprueba la red y la sesion con: pass-cli info"; fi
  if ! vault_exists "$vault"; then
    say "  Bovedas que coinciden ignorando mayusculas:" >&2
    list_vaults | grep -iF -- "$vault" | sed 's/^/    - /' >&2
    die "La boveda \"$vault\" no existe con ese nombre exacto." "Lista las bovedas con: pass-cli vault list"
  fi
  ok "Boveda \"$vault\" encontrada (nombre exacto)"

  local others
  others=$(other_agent_plists)
  if [ -n "$others" ]; then
    printf '%s\n' "$others" | sed 's/^/    - /' >&2
    die "Hay otros LaunchAgents que lanzan pass-cli ssh-agent." "Desactivalos (launchctl bootout $DOMAIN/<etiqueta>) para no tener dos agentes sobre el mismo socket."
  fi

  local kind=none adopting=0
  if [ -f "$PLIST" ]; then
    if is_managed; then kind=managed; else kind=manual; fi
  fi
  load_job
  if [ "$kind" = none ] && [ "$JOB_LOADED" -eq 1 ]; then kind=manual; fi
  if [ "$kind" = manual ]; then
    read_plist "$PLIST"
    say "  Se encontro un LaunchAgent configurado manualmente: $(tilde "$PLIST")"
    say "    estado: ${JOB_STATE:-no cargado}${JOB_PID:+ (pid $JOB_PID)}  boveda: \"${PL_VAULT:-?}\"  programa: ${PL_PROG:-?}"
    if [ "$adopt" -eq 1 ] || confirm "  Adoptarlo (se guarda una copia y se restaura al desinstalar)?"; then
      adopting=1
    else
      die "No se modifico la configuracion manual existente." "Para que la herramienta la gestione, ejecuta de nuevo con --adopt."
    fi
  fi

  local owner
  owner=$(socket_owner)
  if [ -n "$owner" ] && [ "$owner" != "${JOB_PID:-}" ]; then
    die "Otro proceso (pid $owner: $(ps -o command= -p "$owner" 2>/dev/null)) ya escucha en $(tilde "$SOCK")." \
        "Detenlo antes de instalar (p. ej. pass-cli ssh-agent daemon stop) para no arrancar dos agentes sobre el mismo socket."
  fi

  # 2. Decision sobre SSH_AUTH_SOCK persistente.
  local shell rc="" rc_mode=none rc_disable=0 defs line val differs=0
  shell=$(user_shell)
  if rc=$(rc_file_for_shell "$shell"); then
    defs=$(rc_foreign_defs "$rc")
    if [ -z "$defs" ]; then
      rc_mode=block
    else
      while IFS= read -r line; do
        val=$(norm_sock_value "${line#*	}")
        [ "$val" = "$SOCK" ] || differs=1
      done <<EOF
$defs
EOF
      if [ "$differs" -eq 0 ]; then
        rc_mode=preexisting
        ok "$(tilde "$rc") ya define SSH_AUTH_SOCK con el mismo valor; no se duplica"
      else
        say "  $(tilde "$rc") define SSH_AUTH_SOCK con otro valor:"
        printf '%s\n' "$defs" | sed 's/^/    linea /'
        say "  Valor esperado: $SOCK"
        if [ "$replace" -eq 1 ] || confirm "  Reemplazarlo (las lineas se comentan y se restauran al desinstalar)?"; then
          rc_mode=block; rc_disable=1
        else
          die "No se modifico SSH_AUTH_SOCK." "Ejecuta de nuevo con --replace-sock para reemplazarlo."
        fi
      fi
    fi
  else
    warn "Shell \"$shell\" no soportado para configurar SSH_AUTH_SOCK automaticamente."
    hint "Anade a la configuracion de tu shell: export SSH_AUTH_SOCK=\"$(sock_literal)\""
  fi

  # 3. Aplicar cambios con copia de seguridad y reversion.
  local ts backup prev_plist="" prev_loaded=$JOB_LOADED prev_state="" rc_backup="" rc_existed=0
  ts=$(date +%Y%m%d-%H%M%S)
  backup="$STATE_DIR/backup-$ts"
  mkdir -p "$backup" "$LA_DIR" "$LOG_DIR" "$(dirname "$SOCK")" || die "No se pudo crear $backup"
  chmod 700 "$STATE_DIR" "$(dirname "$SOCK")" 2>/dev/null
  if [ -f "$PLIST" ]; then cp -p "$PLIST" "$backup/$LABEL.plist"; prev_plist="$backup/$LABEL.plist"; fi
  [ -f "$STATE_FILE" ] && { cp -p "$STATE_FILE" "$backup/state"; prev_state="$backup/state"; }
  if [ -n "$rc" ] && [ -f "$rc" ]; then cp -p "$rc" "$backup/$(basename "$rc")"; rc_backup="$backup/$(basename "$rc")"; rc_existed=1; fi

  # Datos de adopcion: si ya estaba adoptado se conservan los originales.
  local adopted=0 adopted_backup="" adopted_was_loaded=0
  if [ "$kind" = managed ]; then
    adopted=$(state_get adopted); adopted_backup=$(state_get adopted_backup); adopted_was_loaded=$(state_get adopted_was_loaded)
  elif [ "$adopting" -eq 1 ]; then
    adopted=1; adopted_backup=$prev_plist; adopted_was_loaded=$prev_loaded
  fi
  # Si el rc ya tenia lineas desactivadas por una instalacion anterior, se recuerda.
  local rc_disabled_prev=0
  [ "$kind" = managed ] && [ "$(state_get rc_disabled)" = 1 ] && rc_disabled_prev=1

  rollback() {
    say "  Revirtiendo cambios..." >&2
    job_bootout
    if [ -n "$prev_plist" ]; then
      cp -p "$prev_plist" "$PLIST"
      [ "$prev_loaded" -eq 1 ] && job_bootstrap "$PLIST" 2>/dev/null
    else
      rm -f "$PLIST"
    fi
    if [ -n "$rc_backup" ]; then cat "$rc_backup" > "$rc"
    elif [ -n "$rc" ] && [ "$rc_existed" -eq 0 ]; then rm -f "$rc"
    fi
    if [ -n "$prev_state" ]; then cp -p "$prev_state" "$STATE_FILE"; else rm -f "$STATE_FILE"; fi
    [ -n "$prev_state" ] || [ "$adopting" -eq 1 ] || rm -rf "$backup"
  }

  local tmp_plist
  tmp_plist=$(mktemp "${TMPDIR:-/tmp}/ppsa-plist.XXXXXX") || die "mktemp fallo"
  plist_text "$PC" "$vault" > "$tmp_plist"
  if ! plutil -lint "$tmp_plist" >/dev/null; then
    rm -f "$tmp_plist"; rollback; die "El plist generado no es valido (plutil -lint)."
  fi
  ok "Plist validado con plutil -lint"

  local reload=1
  if [ "$kind" = managed ] && cmp -s "$tmp_plist" "$PLIST" && [ "$JOB_LOADED" -eq 1 ] && [ "$JOB_STATE" = running ]; then
    reload=0
  fi
  if [ "$reload" -eq 1 ]; then
    if ! job_bootout; then rm -f "$tmp_plist"; rollback; die "No se pudo descargar el LaunchAgent anterior."; fi
    cleanup_stale_socket
    cp "$tmp_plist" "$PLIST" && chmod 644 "$PLIST"
    if ! job_bootstrap "$PLIST"; then
      rm -f "$tmp_plist"; rollback; die "launchctl bootstrap fallo; se restauro la configuracion anterior." "Revisa: launchctl print $DOMAIN/$LABEL"
    fi
    ok "LaunchAgent cargado: launchctl bootstrap $DOMAIN $(tilde "$PLIST")"
  else
    ok "LaunchAgent ya estaba actualizado y en ejecucion; no se recarga"
  fi
  rm -f "$tmp_plist"

  if [ -n "$rc" ] && [ "$rc_mode" = block ]; then
    [ -f "$rc" ] || : > "$rc"
    if { [ "$rc_disable" -eq 1 ] && ! rc_disable_foreign "$rc"; } || ! rc_write_block "$rc"; then
      rollback; die "No se pudo actualizar $(tilde "$rc"); se restauro la configuracion anterior."
    fi
    ok "SSH_AUTH_SOCK configurado en $(tilde "$rc") (bloque $TOOL_ID)"
  elif [ -n "$rc" ] && [ "$rc_mode" = preexisting ]; then
    # Evita duplicados si quedaba un bloque de una instalacion anterior.
    rc_remove_block "$rc" || { rollback; die "No se pudo actualizar $(tilde "$rc"); se restauro la configuracion anterior."; }
  fi

  if ! wait_for_agent; then
    rollback
    die "El agente no respondio en $(tilde "$SOCK") tras 20 s; se restauro la configuracion anterior." \
        "Ejecuta: $DOCTOR_CMD  y revisa el log $(tilde "$LOG_FILE")"
  fi

  local rc_disabled_final=0
  { [ "$rc_disable" -eq 1 ] || [ "$rc_disabled_prev" -eq 1 ]; } && rc_disabled_final=1
  {
    printf 'managed=1\nversion=%s\nlabel=%s\nplist=%s\nvault=%s\npass_cli=%s\nsocket=%s\n' \
      "$TOOL_VERSION" "$LABEL" "$PLIST" "$vault" "$PC" "$SOCK"
    printf 'adopted=%s\nadopted_backup=%s\nadopted_was_loaded=%s\n' "${adopted:-0}" "$adopted_backup" "${adopted_was_loaded:-0}"
    printf 'rc_file=%s\nrc_mode=%s\nrc_disabled=%s\ninstalled_at=%s\n' "$rc" "$rc_mode" "$rc_disabled_final" "$ts"
  } > "$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
  # Las copias solo se conservan si hacen falta para revertir una adopcion.
  if [ "$adopting" -eq 0 ]; then rm -rf "$backup"; fi

  if [ "$PROBE_KIND" = keys ]; then
    ok "El agente responde. Huellas publicas (ssh-add -l):"
    print_fingerprints
  else
    warn "El agente responde pero no tiene llaves en la boveda \"$vault\"."
    hint "Revisa las llaves con: pass-cli ssh-agent debug --vault-name \"$vault\""
  fi
  say ""
  say "Listo. Abre una terminal nueva y ejecuta: ssh-add -l"
}

# ============================================================== uninstall ===
cmd_uninstall() {
  [ $# -eq 0 ] || { case $1 in -h|--help) usage; exit 0 ;; *) die "Argumento inesperado: $1" ;; esac; }
  [ "$UID_NUM" -ne 0 ] || die "No ejecutes la herramienta con sudo."
  title "Desinstalando la configuracion gestionada por $TOOL_ID (macOS)"
  if ! is_managed; then
    ok "La herramienta no gestiona ninguna instalacion para $LABEL; no se cambia nada."
    if [ -f "$PLIST" ]; then hint "La configuracion manual $(tilde "$PLIST") se conserva intacta."; fi
    return 0
  fi
  local adopted adopted_backup was_loaded rc rc_mode
  adopted=$(state_get adopted); adopted_backup=$(state_get adopted_backup); was_loaded=$(state_get adopted_was_loaded)
  rc=$(state_get rc_file); rc_mode=$(state_get rc_mode)

  if job_bootout; then ok "Agente detenido (launchctl bootout $DOMAIN/$LABEL)"; else fail "No se pudo detener $DOMAIN/$LABEL"; fi

  if [ "$adopted" = 1 ] && [ -n "$adopted_backup" ] && [ -f "$adopted_backup" ]; then
    cp -p "$adopted_backup" "$PLIST"
    ok "Restaurado el LaunchAgent manual original en $(tilde "$PLIST")"
    if [ "$was_loaded" = 1 ]; then
      cleanup_stale_socket
      if job_bootstrap "$PLIST"; then ok "LaunchAgent manual cargado de nuevo, como estaba antes de adoptarlo"
      else fail "No se pudo volver a cargar el LaunchAgent manual"; hint "launchctl bootstrap $DOMAIN \"$PLIST\""; fi
    fi
  else
    [ "$adopted" = 1 ] && warn "No se encontro la copia del LaunchAgent adoptado; se elimina el gestionado."
    rm -f "$PLIST" && ok "Eliminado $(tilde "$PLIST")"
    sleep 0.5
    cleanup_stale_socket
  fi

  if [ -n "$rc" ] && [ -f "$rc" ]; then
    if [ "$rc_mode" = block ] || rc_has_block "$rc"; then rc_remove_block "$rc" && ok "Bloque SSH_AUTH_SOCK eliminado de $(tilde "$rc")"; fi
    if rc_has_disabled "$rc"; then rc_enable_disabled "$rc" && ok "Restaurado el SSH_AUTH_SOCK anterior en $(tilde "$rc")"; fi
  fi
  rm -rf "$STATE_DIR" "$LOG_DIR"
  ok "Estado de la herramienta eliminado. Bovedas, llaves y ~/.ssh/config no se tocaron."
  [ "$N_FAIL" -eq 0 ]
}

# ========================================================== status/doctor ===
# Comprobaciones compartidas. MODE=status (resumen) o doctor (diagnostico).
run_checks() {
  local mode=$1 want_vault=${2:-}
  local shell rc persist psrc pval kind

  title "1. Proton Pass CLI"
  if load_pass_cli; then
    ok "pass-cli encontrado: $PC (${PC_VERSION:-version desconocida})"
    session_state
    case $? in
      0) ok "Sesion activa (pass-cli info)" ;;
      2) warn "pass-cli no puede acceder al llavero desde esta sesion (p. ej. SSH); no se puede confirmar la sesion"
         hint "Ejecuta el diagnostico en Terminal dentro de tu sesion de macOS" ;;
      *) fail "No hay sesion activa de Proton Pass CLI"; hint "Inicia sesion: pass-cli login" ;;
    esac
  else
    fail "pass-cli no esta instalado o no esta en el PATH"
    hint "Instala: brew install protonpass/tap/pass-cli  o  curl -fsSL https://proton.me/download/pass-cli/install.sh | bash"
  fi

  title "2. Inicio automatico (LaunchAgent)"
  load_job
  kind=none
  [ -f "$PLIST" ] && { if is_managed; then kind=managed; else kind=manual; fi; }
  if [ "$kind" = none ]; then
    if [ "$JOB_LOADED" -eq 1 ]; then warn "$LABEL esta cargado en launchd pero no existe $(tilde "$PLIST")"
    else fail "No hay LaunchAgent $LABEL registrado"; hint "Instala: $SELF_CMD install --vault \"<boveda>\""; fi
  else
    local origin="manual (no creado por la herramienta)"
    [ "$kind" = managed ] && { origin="gestionado por $TOOL_ID"; [ "$(state_get adopted)" = 1 ] && origin="adoptado por $TOOL_ID"; }
    ok "LaunchAgent $(tilde "$PLIST") - $origin"
    if plutil -lint "$PLIST" >/dev/null 2>&1; then ok "plist valido (plutil -lint)"
    else fail "plist invalido"; hint "plutil -lint \"$PLIST\""; fi
    if [ "$JOB_LOADED" -eq 1 ]; then ok "Registrado para el usuario $(id -un) en $DOMAIN"
    else fail "El plist existe pero no esta cargado en $DOMAIN"; hint "launchctl bootstrap $DOMAIN \"$PLIST\""; fi
    read_plist "$PLIST"
    if [ -n "$PL_PROG" ] && [ -x "$PL_PROG" ]; then ok "Ejecutable: $PL_PROG"
    else fail "El ejecutable del LaunchAgent no existe: ${PL_PROG:-(vacio)}"; hint "Reinstala: $SELF_CMD install --vault \"<boveda>\" (con --adopt si es manual)"; fi
    if [ -n "$PC" ] && [ -n "$PL_PROG" ] && [ "$PL_PROG" != "$PC" ] && [ "$mode" = doctor ]; then
      warn "El LaunchAgent usa $PL_PROG pero en el PATH esta $PC"
    fi
    if [ "$PL_MODE" = "daemon start" ]; then
      warn "El LaunchAgent usa 'ssh-agent daemon start'; bajo launchd conviene 'ssh-agent start' (proceso en primer plano)"
    fi
    if [ "$PL_HAS_VAULT" -eq 1 ]; then
      if [ -n "$want_vault" ] && [ "$want_vault" != "$PL_VAULT" ]; then
        fail "Boveda configurada \"$PL_VAULT\" distinta de la esperada \"$want_vault\" (comparacion exacta)"
        hint "Corrige con: $SELF_CMD install --vault \"$want_vault\""
      else
        ok "Boveda configurada: \"$PL_VAULT\"${want_vault:+ (coincide exactamente)}"
      fi
      if [ "$mode" = doctor ] && [ -n "$PC" ] && has_session; then
        if vault_exists "$PL_VAULT"; then ok "La boveda \"$PL_VAULT\" existe en la cuenta"
        else fail "La boveda \"$PL_VAULT\" no existe en la cuenta (nombre exacto)"; hint "Revisa: pass-cli vault list"; fi
      fi
    else
      warn "El LaunchAgent no indica --vault-name; el agente cargara llaves de todas las bovedas"
    fi
    if [ "$PL_SOCK" != "$SOCK" ]; then
      warn "El LaunchAgent usa el socket $PL_SOCK (la herramienta espera $SOCK)"
    fi
  fi

  title "3. Agente, socket y SSH_AUTH_SOCK"
  if [ "$JOB_LOADED" -eq 1 ]; then
    if [ "$JOB_STATE" = running ]; then ok "launchd: running (pid ${JOB_PID:-?})"
    else
      fail "launchd: ${JOB_STATE:-desconocido}; ultimo codigo de salida: ${JOB_LAST_EXIT:-?}"
      hint "Revisa el log $( [ -f "$LOG_FILE" ] && tilde "$LOG_FILE" || printf 'con: log show --last 10m --predicate %s' "'process == \"pass-cli\"'")  y la sesion (pass-cli info)"
    fi
    case ${JOB_LAST_EXIT:-} in
      ""|0|"(never exited)") ;;
      *) [ "$JOB_STATE" = running ] && warn "El agente se reinicio; ultimo codigo de salida previo: $JOB_LAST_EXIT" ;;
    esac
  fi
  local owner
  owner=$(socket_owner)
  if [ -S "$SOCK" ]; then
    if [ -n "$owner" ]; then
      ok "Socket $(tilde "$SOCK") abierto por pid $owner"
      if [ -n "$JOB_PID" ] && [ "$owner" != "$JOB_PID" ]; then
        warn "El socket lo atiende pid $owner, no el LaunchAgent (pid $JOB_PID)"
        hint "Proceso: $(ps -o command= -p "$owner" 2>/dev/null)"
      fi
    else
      fail "El socket $(tilde "$SOCK") existe pero ningun proceso lo atiende (socket obsoleto)"
      hint "Reinicia el agente: launchctl kickstart -k $DOMAIN/$LABEL"
    fi
  else
    fail "No existe el socket $(tilde "$SOCK")"
    hint "Arranca el agente: launchctl kickstart -k $DOMAIN/$LABEL  (o ejecuta install)"
  fi

  shell=$(user_shell)
  local cur=${SSH_AUTH_SOCK:-}
  if rc=$(rc_file_for_shell "$shell"); then
    if persist=$(persistent_sock "$rc"); then
      psrc=${persist%%	*}; pval=${persist#*	}
      if [ "$pval" = "$SOCK" ]; then ok "SSH_AUTH_SOCK persistente: $psrc"
      else fail "SSH_AUTH_SOCK persistente apunta a $pval ($psrc)"; hint "Reemplazalo con: $SELF_CMD install --vault \"<boveda>\" --replace-sock"; fi
    else
      fail "$(tilde "$rc") no define SSH_AUTH_SOCK; las terminales nuevas no usaran el agente"
      hint "Ejecuta install, o anade: export SSH_AUTH_SOCK=\"$(sock_literal)\""
    fi
  else
    warn "Shell \"$shell\": no se puede leer la configuracion persistente de SSH_AUTH_SOCK"
  fi
  if [ -z "$cur" ]; then warn "SSH_AUTH_SOCK no esta definido en esta terminal"
  elif [ "$cur" = "$SOCK" ]; then ok "SSH_AUTH_SOCK de esta terminal coincide: $(tilde "$cur")"
  else
    warn "SSH_AUTH_SOCK de esta terminal es $cur (esperado $(tilde "$SOCK"))"
    case $cur in *com.apple.launchd*) hint "Apunta al ssh-agent de Apple; abre una terminal nueva tras configurar $(tilde "${rc:-~/.zshrc}")" ;;
      *) hint "Abre una terminal nueva o ejecuta: export SSH_AUTH_SOCK=\"$(sock_literal)\"" ;; esac
  fi

  title "4. ssh-add -l"
  probe_agent "$SOCK"
  case $PROBE_KIND in
    keys)  ok "El agente responde con $(printf '%s\n' "$PROBE_OUT" | grep -c .) huella(s) publica(s):"; print_fingerprints ;;
    empty) warn "El agente responde pero no tiene llaves"
           hint "Comprueba las llaves de la boveda: pass-cli ssh-agent debug --vault-name \"${PL_VAULT:-<boveda>}\"" ;;
    *)     fail "Agente inaccesible en $(tilde "$SOCK") (ssh-add -l codigo $PROBE_RC: $(printf '%s' "$PROBE_OUT" | head -n 1))"
           hint "Revisa las secciones 2 y 3; reinicia con: launchctl kickstart -k $DOMAIN/$LABEL" ;;
  esac

  title "5. Conflictos"
  local others o
  others=$(other_agent_plists)
  if [ -n "$others" ]; then
    while IFS= read -r o; do
      fail "Otro LaunchAgent lanza pass-cli ssh-agent: $(tilde "$o")"
      hint "Desactivalo: launchctl bootout $DOMAIN/$(basename "$o" .plist)"
    done <<EOF
$others
EOF
  else
    ok "No hay otros LaunchAgents de pass-cli ssh-agent"
  fi
  local procs extra=0 p
  procs=$(pgrep -f 'pass-cli ssh-agent' 2>/dev/null)
  for p in $procs; do
    [ "$p" = "${JOB_PID:-}" ] && continue
    extra=1
    warn "Proceso pass-cli ssh-agent fuera del LaunchAgent: pid $p ($(ps -o command= -p "$p" 2>/dev/null))"
  done
  [ "$extra" -eq 0 ] && ok "No hay otros procesos pass-cli ssh-agent"
  if [ -n "$PC" ] && [ "$mode" = doctor ]; then
    if with_timeout 10 "$PC" ssh-agent daemon status 2>/dev/null | grep -qi 'status:[[:space:]]*running'; then
      warn "Hay un daemon de pass-cli en marcha (pass-cli ssh-agent daemon status)"
      hint "Si duplica al LaunchAgent, detenlo: pass-cli ssh-agent daemon stop"
    else
      ok "No hay un 'pass-cli ssh-agent daemon' independiente"
    fi
  fi
  if [ "$mode" = doctor ] && [ "$kind" = managed ] && [ -f "$LOG_FILE" ]; then
    hint "Log del agente: $(tilde "$LOG_FILE")"
  fi
}

cmd_status() {
  local vault=""
  while [ $# -gt 0 ]; do
    case $1 in
      --vault|--vault-name) [ $# -ge 2 ] || die "Falta el valor de $1"; vault=$2; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) die "Argumento inesperado: $1" ;;
    esac
  done
  say "${C_B}Proton Pass SSH agent - estado (macOS)${C_0}"
  run_checks status "$vault"
  say ""
  if [ "$JOB_LOADED" -eq 1 ] && [ "$PROBE_KIND" != unreachable ]; then
    say "Resumen: inicio automatico registrado y agente respondiendo."; return 0
  fi
  say "Resumen: hay problemas. Ejecuta doctor.sh para el diagnostico detallado."; return 1
}

cmd_doctor() {
  local vault=""
  while [ $# -gt 0 ]; do
    case $1 in
      --vault|--vault-name) [ $# -ge 2 ] || die "Falta el valor de $1"; vault=$2; shift 2 ;;
      --vault=*|--vault-name=*) vault=${1#*=}; shift ;;
      -h|--help) usage; exit 0 ;;
      *) [ -z "$vault" ] || die "Argumento inesperado: $1"; vault=$1; shift ;;
    esac
  done
  say "${C_B}Proton Pass SSH agent - diagnostico (macOS, solo lectura)${C_0}"
  run_checks doctor "$vault"
  say ""
  say "Resultado: $N_FAIL FAIL, $N_WARN WARN"
  [ "$N_FAIL" -eq 0 ]
}

usage() {
  cat <<EOF
$TOOL_ID $TOOL_VERSION - agente SSH de Proton Pass CLI en macOS

Uso:
  $SELF_CMD install --vault "<boveda>" [--adopt] [--replace-sock]
  $SELF_CMD status  [--vault "<boveda>"]
  $SELF_CMD doctor  [--vault "<boveda>"]
  $SELF_CMD uninstall

  --adopt         Toma control de un LaunchAgent $LABEL creado a mano
                  (se guarda una copia y se restaura al desinstalar).
  --replace-sock  Reemplaza un SSH_AUTH_SOCK distinto en el rc del shell
                  (las lineas se comentan y se restauran al desinstalar).
EOF
}

main() {
  local cmd=${1:-}
  [ $# -gt 0 ] && shift
  case $cmd in
    install) cmd_install "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    status) cmd_status "$@" ;;
    doctor) cmd_doctor "$@" ;;
    -h|--help|help) usage ;;
    -V|--version) say "$TOOL_VERSION" ;;
    *) usage >&2; exit 2 ;;
  esac
}

# stdin se cierra para los comandos: con `curl | bash` es el propio script.
# main va en la ultima linea: una descarga truncada no ejecuta nada.
main "$@" </dev/null
