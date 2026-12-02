#!/bin/bash
# Prueba install/status/doctor/uninstall de macOS en un entorno aislado:
# HOME simulado, etiqueta de launchd y socket propios. No toca el LaunchAgent
# real (com.proton.pass-cli.ssh-agent), ni ~/.zshrc, ni el socket real.
#
#   tests/macos-sandbox-test.sh "SSH Macbook"
#
# Requiere pass-cli con sesion activa. Arranca temporalmente un segundo agente
# real en un socket de prueba y lo detiene al terminar.
# shellcheck disable=SC2016  # el rc de prueba contiene $HOME literal
set -u
VAULT=${1:?Uso: $0 "<boveda>"}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TOOL="$ROOT/macos/pass-ssh-agent.sh"
SANDBOX=${PPSA_SANDBOX:-$(mktemp -d "${TMPDIR:-/tmp}/ppsa-sandbox.XXXXXX")}
export PPSA_HOME="$SANDBOX/home"
export PPSA_LABEL="com.example.ppsa-test"
export PPSA_SOCKET="$HOME/.ssh/ppsa-test-$$.sock"   # ruta corta: limite de 104 bytes
export PPSA_SHELL=zsh
export PPSA_NONINTERACTIVE=1   # las preguntas responden "no" aunque haya terminal
DOMAIN="gui/$(id -u)"
PLIST="$PPSA_HOME/Library/LaunchAgents/$PPSA_LABEL.plist"
RC="$PPSA_HOME/.zshrc"
REAL_PASS_CLI=$(command -v pass-cli)
PASS=0; FAILED=0

check() { local d=$1; shift; if "$@"; then PASS=$((PASS + 1)); echo "  ok   - $d"; else FAILED=$((FAILED + 1)); echo "  FAIL - $d"; fi; }
loaded() { launchctl print "$DOMAIN/$PPSA_LABEL" >/dev/null 2>&1; }
not_loaded() { ! loaded; }
agent_keys() { SSH_AUTH_SOCK="$PPSA_SOCKET" /usr/bin/ssh-add -l >/dev/null 2>&1; }
count_jobs() { launchctl list | awk -v l="$PPSA_LABEL" '$3 == l' | wc -l | tr -d ' '; }
count_blocks() { grep -c '^# >>> pass-cli-ssh-agent-setup >>>$' "$RC"; }
cleanup() {
  launchctl bootout "$DOMAIN/$PPSA_LABEL" 2>/dev/null
  rm -f "$PPSA_SOCKET"
  [ -z "${PPSA_SANDBOX:-}" ] && rm -rf "$SANDBOX"
}
trap cleanup EXIT

reset_home() {
  launchctl bootout "$DOMAIN/$PPSA_LABEL" 2>/dev/null
  rm -rf "$PPSA_HOME" "$PPSA_SOCKET"
  mkdir -p "$PPSA_HOME/.ssh" "$PPSA_HOME/Library/LaunchAgents"
  printf '%s\n' '# rc de prueba' 'export PATH="$HOME/bin:$PATH"' 'export SSH_AUTH_SOCK="/tmp/otro-agente.sock"' 'alias ll="ls -l"' > "$RC"
  cp "$RC" "$SANDBOX/rc.orig"
}

echo "Sandbox: $SANDBOX"
echo "== 1. doctor antes de install"
reset_home
"$TOOL" doctor >"$SANDBOX/out" 2>&1; rc=$?
check "doctor devuelve 1 sin instalacion" [ "$rc" -eq 1 ]
check "doctor indica el paso install" grep -q 'pass-ssh-agent.sh install' "$SANDBOX/out"

echo "== 2. boveda inexistente no cambia nada"
"$TOOL" install --vault "no existe $$" </dev/null >"$SANDBOX/out" 2>&1; rc=$?
check "install falla" [ "$rc" -eq 1 ]
check "sin plist" [ ! -e "$PLIST" ]
check "rc intacto" cmp -s "$RC" "$SANDBOX/rc.orig"

echo "== 3. SSH_AUTH_SOCK distinto sin --replace-sock"
"$TOOL" install --vault "$VAULT" </dev/null >"$SANDBOX/out" 2>&1; rc=$?
check "install se detiene" [ "$rc" -eq 1 ]
check "informa el valor previo" grep -q '/tmp/otro-agente.sock' "$SANDBOX/out"
check "rc intacto" cmp -s "$RC" "$SANDBOX/rc.orig"
check "sin plist" [ ! -e "$PLIST" ]

echo "== 4. install --replace-sock"
"$TOOL" install --vault "$VAULT" --replace-sock </dev/null >"$SANDBOX/out" 2>&1; rc=$?
check "install devuelve 0" [ "$rc" -eq 0 ] || cat "$SANDBOX/out"
check "plist valido" plutil -lint "$PLIST"
check "boveda exacta en el plist" [ "$(plutil -extract ProgramArguments.4 raw -o - "$PLIST")" = "$VAULT" ]
check "pass-cli con ruta absoluta" [ "$(plutil -extract ProgramArguments.0 raw -o - "$PLIST")" = "$REAL_PASS_CLI" ]
check "LaunchAgent cargado" loaded
check "ssh-add -l devuelve huellas" agent_keys
check "un bloque en el rc" [ "$(count_blocks)" -eq 1 ]
check "valor previo comentado" grep -q '^# \[pass-cli-ssh-agent-setup disabled\] export SSH_AUTH_SOCK="/tmp/otro-agente.sock"' "$RC"
check "otras lineas intactas" grep -q '^alias ll="ls -l"$' "$RC"
cp "$RC" "$SANDBOX/rc.after1"; cp "$PLIST" "$SANDBOX/plist.after1"

echo "== 5. install repetido (idempotente)"
"$TOOL" install --vault "$VAULT" </dev/null >"$SANDBOX/out" 2>&1; rc=$?
check "segundo install devuelve 0" [ "$rc" -eq 0 ] || cat "$SANDBOX/out"
check "rc sin cambios" cmp -s "$RC" "$SANDBOX/rc.after1"
check "plist sin cambios" cmp -s "$PLIST" "$SANDBOX/plist.after1"
check "un solo job" [ "$(count_jobs)" -eq 1 ]
check "un solo bloque" [ "$(count_blocks)" -eq 1 ]

echo "== 6. status y doctor"
SSH_AUTH_SOCK="$PPSA_SOCKET" "$TOOL" status >"$SANDBOX/out" 2>&1; rc=$?
check "status devuelve 0" [ "$rc" -eq 0 ] || cat "$SANDBOX/out"
check "status lo marca gestionado" grep -q 'gestionado por pass-cli-ssh-agent-setup' "$SANDBOX/out"
SSH_AUTH_SOCK="$PPSA_SOCKET" "$ROOT/macos/doctor.sh" --vault "$VAULT" >"$SANDBOX/out" 2>&1; rc=$?
check "doctor --vault devuelve 0" [ "$rc" -eq 0 ] || cat "$SANDBOX/out"
SSH_AUTH_SOCK="$PPSA_SOCKET" "$ROOT/macos/doctor.sh" --vault "$(printf '%s' "$VAULT" | tr '[:upper:]' '[:lower:]')" >"$SANDBOX/out" 2>&1; rc=$?
check "doctor detecta boveda con otras mayusculas" [ "$rc" -eq 1 ]

echo "== 7. uninstall"
"$TOOL" uninstall >"$SANDBOX/out" 2>&1; rc=$?
check "uninstall devuelve 0" [ "$rc" -eq 0 ] || cat "$SANDBOX/out"
check "job descargado" not_loaded
check "plist eliminado" [ ! -e "$PLIST" ]
check "rc restaurado byte a byte" cmp -s "$RC" "$SANDBOX/rc.orig"
check "estado eliminado" [ ! -e "$PPSA_HOME/Library/Application Support/pass-cli-ssh-agent-setup" ]
"$TOOL" uninstall >/dev/null 2>&1; rc=$?
check "uninstall repetido no falla" [ "$rc" -eq 0 ]

echo "== 8. adopcion de un LaunchAgent manual"
reset_home
printf '%s\n' 'export SSH_AUTH_SOCK="'"$PPSA_SOCKET"'"' > "$RC"; cp "$RC" "$SANDBOX/rc.orig"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$PPSA_LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$REAL_PASS_CLI</string><string>ssh-agent</string><string>start</string>
    <string>--vault-name</string><string>$VAULT</string>
    <string>--socket-path</string><string>$PPSA_SOCKET</string>
  </array>
  <key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
</dict></plist>
EOF
cp "$PLIST" "$SANDBOX/manual.plist"
launchctl bootstrap "$DOMAIN" "$PLIST"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do agent_keys && break; sleep 1; done
check "agente manual responde" agent_keys
SSH_AUTH_SOCK="$PPSA_SOCKET" "$TOOL" status >"$SANDBOX/out" 2>&1
check "status reconoce la config manual" grep -q 'manual (no creado por la herramienta)' "$SANDBOX/out"
check "status ve la persistencia manual" grep -q 'persistente: ~/.zshrc:1 (manual)' "$SANDBOX/out"
"$TOOL" install --vault "$VAULT" </dev/null >"$SANDBOX/out" 2>&1; rc=$?
check "install sin --adopt se niega" [ "$rc" -eq 1 ]
check "plist manual intacto" cmp -s "$PLIST" "$SANDBOX/manual.plist"
check "agente manual sigue respondiendo" agent_keys
"$TOOL" install --vault "$VAULT" --adopt </dev/null >"$SANDBOX/out" 2>&1; rc=$?
check "install --adopt devuelve 0" [ "$rc" -eq 0 ] || cat "$SANDBOX/out"
check "un solo job tras adoptar" [ "$(count_jobs)" -eq 1 ]
check "no duplica SSH_AUTH_SOCK equivalente" [ "$(grep -c SSH_AUTH_SOCK "$RC")" -eq 1 ]
check "agente responde tras adoptar" agent_keys
"$TOOL" status >"$SANDBOX/out" 2>&1
check "status lo marca adoptado" grep -q 'adoptado por pass-cli-ssh-agent-setup' "$SANDBOX/out"
"$TOOL" uninstall >"$SANDBOX/out" 2>&1; rc=$?
check "uninstall devuelve 0" [ "$rc" -eq 0 ] || cat "$SANDBOX/out"
check "plist manual restaurado" cmp -s "$PLIST" "$SANDBOX/manual.plist"
check "agente manual cargado de nuevo" loaded
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do agent_keys && break; sleep 1; done
check "agente manual responde de nuevo" agent_keys
check "rc intacto" cmp -s "$RC" "$SANDBOX/rc.orig"

echo "== 9. fallo a mitad de install: se restaura todo"
reset_home
FAKE="$SANDBOX/fake-pass-cli"
cat > "$FAKE" <<EOF
#!/bin/bash
# pass-cli real para info/vault/--version; el agente sale con error.
case "\$1" in ssh-agent) echo "simulated failure" >&2; exit 1 ;; *) exec "$REAL_PASS_CLI" "\$@" ;; esac
EOF
chmod +x "$FAKE"
PPSA_PASS_CLI="$FAKE" "$TOOL" install --vault "$VAULT" --replace-sock </dev/null >"$SANDBOX/out" 2>&1; rc=$?
check "install falla" [ "$rc" -eq 1 ]
check "informa la reversion" grep -q 'se restauro la configuracion anterior' "$SANDBOX/out"
check "rc restaurado" cmp -s "$RC" "$SANDBOX/rc.orig"
check "sin plist" [ ! -e "$PLIST" ]
check "job descargado" not_loaded
check "sin estado" [ ! -e "$PPSA_HOME/Library/Application Support/pass-cli-ssh-agent-setup/state" ]

echo "== 10. sin sesion: muestra pass-cli login"
cat > "$FAKE" <<EOF
#!/bin/bash
case "\$1" in info) echo "not logged in" >&2; exit 1 ;; *) exec "$REAL_PASS_CLI" "\$@" ;; esac
EOF
PPSA_PASS_CLI="$FAKE" "$TOOL" install --vault "$VAULT" </dev/null >"$SANDBOX/out" 2>&1; rc=$?
check "install falla sin sesion" [ "$rc" -eq 1 ]
check "indica pass-cli login" grep -q 'pass-cli login' "$SANDBOX/out"
PPSA_PASS_CLI="$SANDBOX/no-existe" "$TOOL" doctor >"$SANDBOX/out" 2>&1; rc=$?
check "doctor sin pass-cli devuelve 1" [ "$rc" -eq 1 ]
check "doctor indica como instalar" grep -q 'brew install protonpass/tap/pass-cli' "$SANDBOX/out"

echo "== 11. ejecucion con curl | bash (servidor HTTP local)"
reset_home
PORT=$((20000 + $$ % 20000))
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$ROOT" >/dev/null 2>&1 &
HTTP_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do curl -fsS "http://127.0.0.1:$PORT/README.md" >/dev/null 2>&1 && break; sleep 0.5; done
export PPSA_BASE_URL="http://127.0.0.1:$PORT"
curl -fsSL "$PPSA_BASE_URL/macos/pass-ssh-agent.sh" | bash -s -- install --vault "$VAULT" --replace-sock >"$SANDBOX/out" 2>&1; rc=$?
check "install por tuberia devuelve 0" [ "$rc" -eq 0 ] || cat "$SANDBOX/out"
check "ssh-add -l devuelve huellas" agent_keys
check "un bloque en el rc" [ "$(count_blocks)" -eq 1 ]
curl -fsSL "$PPSA_BASE_URL/macos/pass-ssh-agent.sh" | bash -s -- install --vault "$VAULT" >"$SANDBOX/out" 2>&1; rc=$?
check "install por tuberia repetido devuelve 0" [ "$rc" -eq 0 ] && check "un solo job" [ "$(count_jobs)" -eq 1 ]
SSH_AUTH_SOCK="$PPSA_SOCKET" bash -c "curl -fsSL '$PPSA_BASE_URL/macos/doctor.sh' | bash -s -- --vault '$VAULT'" >"$SANDBOX/out" 2>&1; rc=$?
check "doctor.sh por tuberia devuelve 0" [ "$rc" -eq 0 ] || cat "$SANDBOX/out"
SSH_AUTH_SOCK="$PPSA_SOCKET" bash -c "curl -fsSL '$PPSA_BASE_URL/macos/doctor.sh' | bash -s -- --vault 'otra'" >"$SANDBOX/out" 2>&1; rc=$?
check "doctor.sh por tuberia detecta otra boveda" [ "$rc" -eq 1 ]
check "las pistas muestran el comando curl" grep -q "curl -fsSL $PPSA_BASE_URL/macos/pass-ssh-agent.sh | bash -s -- install" "$SANDBOX/out"
curl -fsSL "$PPSA_BASE_URL/macos/pass-ssh-agent.sh" | bash -s -- uninstall >"$SANDBOX/out" 2>&1; rc=$?
check "uninstall por tuberia devuelve 0" [ "$rc" -eq 0 ]
check "rc restaurado" cmp -s "$RC" "$SANDBOX/rc.orig"
check "job descargado" not_loaded
kill "$HTTP_PID" 2>/dev/null; unset PPSA_BASE_URL

echo
echo "Resultado: $PASS ok, $FAILED fallos"
[ "$FAILED" -eq 0 ]
