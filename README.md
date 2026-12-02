# pass-cli-ssh-agent-setup

Configura el agente SSH de [Proton Pass CLI](https://protonpass.github.io/pass-cli/commands/ssh-agent/)
para que arranque al iniciar sesión y cualquier terminal nueva lo use con `ssh`.
Basta un comando por equipo. Las claves privadas permanecen en Proton Pass. La
herramienta solo registra el inicio automático, define `SSH_AUTH_SOCK` y lee
huellas públicas con `ssh-add -l`. No exporta claves, no guarda credenciales y no
toca `sshd`, el firewall ni `authorized_keys`.

| | macOS | Windows |
|---|---|---|
| Script | `macos/pass-ssh-agent.sh` (Bash 3.2+) | `windows/pass-ssh-agent.ps1` (PowerShell 5.1 y 7) |
| Diagnóstico | `macos/doctor.sh` | `windows/doctor.ps1` |
| Inicio automático | LaunchAgent `com.proton.pass-cli.ssh-agent` en `~/Library/LaunchAgents`, cargado con `launchctl bootstrap gui/<uid>` | Tarea programada `ProtonPassSSHAgent` al iniciar sesión del usuario actual |
| Comando | `pass-cli ssh-agent start --vault-name "<bóveda>"` bajo launchd (`RunAtLoad`, se reinicia si falla) | `pass-cli ssh-agent daemon start --vault-name "<bóveda>"` (segundo plano, sin ventana abierta) |
| `SSH_AUTH_SOCK` | Bloque identificado en `~/.zshrc` (`~/.bash_profile` con bash): `$HOME/.ssh/proton-pass-agent.sock` | Variable persistente del usuario: `\\.\pipe\openssh-ssh-agent` |

Requisitos previos: tener instalado `pass-cli` y haber iniciado sesión de forma
interactiva con `pass-cli login`. Si falta alguno de los dos, los scripts muestran
el paso oficial para resolverlo.

## Ejecutar sin clonar (`curl | bash` / `irm`)

Los scripts se pueden ejecutar directamente desde la URL raw del repositorio.
Esto requiere que el repositorio esté publicado y sea público en
`github.com/kev95p/pass-cli-ssh-agent-setup` (rama `main`). Para usar otra URL,
define `PPSA_BASE_URL`; `doctor` y los mensajes de ayuda la usan.

**macOS** (los argumentos van después de `bash -s --`):

```bash
curl -fsSL https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main/macos/pass-ssh-agent.sh | bash -s -- install --vault "SSH Macbook"
curl -fsSL https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main/macos/pass-ssh-agent.sh | bash -s -- status
curl -fsSL https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main/macos/doctor.sh | bash -s -- --vault "SSH Macbook"
curl -fsSL https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main/macos/pass-ssh-agent.sh | bash -s -- uninstall
```

Las preguntas (adoptar, reemplazar `SSH_AUTH_SOCK`) se leen de la terminal
(`/dev/tty`), así que funcionan aunque stdin sea el script. Sin terminal, la
respuesta es "no" y hay que usar `--adopt` o `--replace-sock`. El script se
ejecuta solo cuando termina de descargarse: una descarga cortada no hace nada.

**Windows**: el equivalente es `irm`. Como el script recibe parámetros, se
ejecuta como scriptblock (`irm … | iex` no admite parámetros):

```powershell
$u = 'https://raw.githubusercontent.com/kev95p/pass-cli-ssh-agent-setup/main/windows'
& ([scriptblock]::Create((irm "$u/pass-ssh-agent.ps1"))) install -VaultName "SSH Windows"
& ([scriptblock]::Create((irm "$u/pass-ssh-agent.ps1"))) status
& ([scriptblock]::Create((irm "$u/doctor.ps1"))) -VaultName "SSH Windows"
& ([scriptblock]::Create((irm "$u/pass-ssh-agent.ps1"))) uninstall
```

No necesita `-ExecutionPolicy Bypass` ni cambia la política de ejecución. En este
modo el código de salida queda en `$LASTEXITCODE` y no se cierra la ventana de
PowerShell.

Revisa el contenido antes de ejecutarlo; también puedes fijar una versión
concreta usando un tag o un commit en lugar de `main` en la URL.

## macOS

```bash
cd macos
./pass-ssh-agent.sh install --vault "SSH Macbook"
./pass-ssh-agent.sh status
./doctor.sh --vault "SSH Macbook"     # o ./doctor.sh sin comparar bóveda
./pass-ssh-agent.sh uninstall
```

- `--adopt`: toma el control de un LaunchAgent `com.proton.pass-cli.ssh-agent`
  creado a mano. Guarda una copia y `uninstall` la restaura y la vuelve a cargar.
  Sin esta opción, `install` no modifica la configuración manual.
- `--replace-sock`: si el rc del shell ya define otro `SSH_AUTH_SOCK`, la
  herramienta lo muestra y no hace nada sin esta opción. Con ella, comenta esas
  líneas y `uninstall` las restaura. Si el rc ya define el mismo valor, no se
  añade nada.
- `install` no arranca un segundo agente si otro proceso ya atiende el socket.
- La ruta de `pass-cli` es la del PATH (Homebrew en `/opt/homebrew/bin` o
  `/usr/local/bin`, o el instalador en `~/.local/bin`). Se guarda como ruta
  absoluta en el plist, que se valida con `plutil -lint`.
- Log del agente gestionado: `~/Library/Logs/pass-cli-ssh-agent-setup/agent.log`.

## Windows

Desde PowerShell, sin elevar privilegios. `-ExecutionPolicy Bypass` afecta solo
a ese proceso y no cambia la política del equipo:

```powershell
cd windows
powershell -ExecutionPolicy Bypass -File .\pass-ssh-agent.ps1 install -VaultName "SSH Windows"
powershell -ExecutionPolicy Bypass -File .\pass-ssh-agent.ps1 status
powershell -ExecutionPolicy Bypass -File .\doctor.ps1 -VaultName "SSH Windows"
powershell -ExecutionPolicy Bypass -File .\pass-ssh-agent.ps1 uninstall
```

(Con PowerShell 7, usa `pwsh` en lugar de `powershell`.)

- `-Adopt`: toma el control de la tarea `ProtonPassSSHAgent` creada a mano sin
  crear una segunda. Exporta su XML y `uninstall` la restaura.
- `-ReplaceSshAuthSock`: reemplaza un `SSH_AUTH_SOCK` de usuario con otro valor.
  `uninstall` restaura el valor anterior. Si un perfil de PowerShell ya define la
  misma variable, se informa y no se añade nada al perfil. La herramienta nunca
  edita perfiles.
- `-DisableWindowsSshAgent`: el servicio `ssh-agent` de Windows usa el mismo
  named pipe. Si está en marcha o tiene inicio automático, `install` se detiene y
  lo explica. Con esta opción lo detiene y lo deshabilita tras pedir UAC.
  `uninstall` ofrece restaurarlo. El servicio `sshd` no se toca.
- `-PassCliPath C:\ruta\pass-cli.exe`: úsalo si `pass-cli.exe` no está en el PATH.
- La verificación usa `C:\Windows\System32\OpenSSH\ssh-add.exe`, no el
  `ssh-add` de Git for Windows. `doctor` avisa si el `ssh`/`ssh-add` del PATH
  es otro. Para Git:
  `git config --global core.sshCommand C:/Windows/System32/OpenSSH/ssh.exe`.

## Qué comprueban `status` y `doctor`

`status` muestra un resumen. `doctor` funciona también antes de `install`, en
modo de solo lectura y sin elevar privilegios. Marca cada comprobación como
`OK`, `WARN` o `FAIL`, propone un paso concreto y devuelve `0`, o `1` si falla
algo esencial. Ambos reconocen configuraciones manuales y las creadas por la
herramienta.

1. `pass-cli`: presencia, versión y sesión activa (`pass-cli info`).
2. Inicio automático: si está registrado para el usuario actual, la ruta del
   ejecutable y la bóveda configurada. Con `--vault`/`-VaultName` compara el
   nombre exacto, distinguiendo mayúsculas.
3. Estado del agente y del socket o del named pipe. Compara el `SSH_AUTH_SOCK`
   de la terminal actual con el valor persistente.
4. `ssh-add -l`: distingue entre agente inaccesible, agente sin llaves y agente
   con huellas.
5. Conflictos: otros agentes de `pass-cli`, el estado del LaunchAgent y su
   último código de salida, o el servicio `ssh-agent` de Windows.

Nunca se muestran claves privadas, tokens ni contraseñas.

## Verificar en un equipo real

1. `install` con el nombre exacto de la bóveda. Debe terminar mostrando la huella.
2. **Terminal nueva**: abre una ventana nueva de Terminal o PowerShell, porque las
   abiertas antes de `install` no heredan la variable. Ejecuta:
   ```
   ssh-add -l
   ```
   Debe aparecer la huella esperada sin arrancar el agente a mano.
3. **Cierre de sesión**: cierra sesión en el sistema, vuelve a entrar, abre una
   terminal y repite `ssh-add -l`. En macOS, cierra también Terminal por completo
   (⌘Q): el agente lo mantiene launchd. En Windows no debe quedar ninguna ventana
   de consola abierta.
4. Si algo falla: `doctor` (o `doctor.ps1`) indica la causa y el siguiente paso.
5. Para probar una conexión: `ssh -T git@github.com` u otro host donde esté
   autorizada la llave pública.

## Pruebas automatizadas

- `tests/macos-sandbox-test.sh "SSH Macbook"` ejecuta install, idempotencia,
  adopción, reversión y uninstall con un HOME simulado, la etiqueta
  `com.example.ppsa-test` y un socket propio. También prueba `curl | bash` con un
  servidor HTTP local. Arranca un agente real temporal y no toca el LaunchAgent
  real ni `~/.zshrc`.
- `pwsh -File tests/windows-mock-test.ps1` ejercita la lógica de Windows con
  Task Scheduler, el servicio, las variables de entorno, `pass-cli` y `ssh-add`
  simulados. Se puede ejecutar en cualquier sistema, pero no sustituye una
  prueba en Windows real.
