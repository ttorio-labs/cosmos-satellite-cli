# Cosmos Satellite CLI

Manual para dejar listo un satélite de Cosmos: un Mac en el que trabajan agentes de IA mientras tú los diriges. Va de
principio a fin: primero la cuenta de administrador y después la cuenta del agente. Cada parte se puede hacer de dos
formas:

- **con el instalador**, una línea que ejecuta `cosmos` y lo hace todo;
- **a mano**, con las mismas órdenes que ejecuta `cosmos`, una a una.

Este repositorio publica el instalador: cada versión `vX.Y.Z` es una etiqueta con su paquete firmado. **Sin probar aún
en un Mac real**: hasta ahora solo con órdenes simuladas. La primera vez, ve despacio y comprueba cada paso.

En las órdenes:

- `<admin>` es tu cuenta de administrador;
- `<agente>` es la cuenta de los agentes;
- `<repos>` es la carpeta de los repositorios;
- `<sesiones>` es la carpeta de sesiones.

Los nombres los eliges tú. Las órdenes con `sudo` van solo en la cuenta de administrador.

## 0. Antes de empezar

- Un Mac con chip de Apple y macOS 26 o posterior, recién instalado.
- Al instalar macOS:
  - sin Apple ID ni iCloud, y «Ahora no» al traspaso de datos;
  - la primera cuenta que crees es la de administrador;
  - enciende FileVault cuando lo ofrezca y guarda la clave de recuperación fuera del Mac.
- Pantalla y teclado conectados al Mac el primer día. Todo se hace en su consola, no por SSH.
- Una cuenta de Claude y una de GitHub.
- Opcional, para entrar por cable desde un iPad o un iPhone: un adaptador de USB-C a Ethernet y un cable de red.

Abre Terminal con Comando y Espacio, escribe `Terminal` y pulsa Intro. Al escribir la contraseña no se ve nada; es
normal.

## Parte 1. Cuenta de administrador

### 1.1 Crear la cuenta del agente

Una cuenta estándar, sin permisos de administrador. Pide la contraseña nueva al ejecutarla:

```sh
sudo sysadminctl -addUser <agente> -fullName "<nombre visible>" -password -
dsmemberutil checkmembership -U <agente> -G admin
```

La segunda orden debe decir `is not a member`. La cuenta se crea sin entrar en FileVault, pero el paso 1.3.4 lo
comprueba igualmente.

### 1.2 Opción A: con el instalador

Primero un ensayo, que no cambia el Mac, y después la instalación. Sin `sudo` delante: la línea pide la contraseña
cuando la necesita.

```sh
curl -fsSL https://raw.githubusercontent.com/ttorio-labs/cosmos-satellite-cli/main/installer.sh | bash -s -- --check
curl -fsSL https://raw.githubusercontent.com/ttorio-labs/cosmos-satellite-cli/main/installer.sh | bash
```

Contesta lo que pregunta:

- **Tipo de máquina:** servidor (siempre encendida, entra por cable) o uso mixto (también la usas tú).
- **Acceso por cable**, solo en un servidor. Lee el aviso, escribe `yes` si lo aceptas y da el puerto del cable, como
  `en5`.
- **Si esta cuenta trabaja también con el agente:** no.

Si al terminar muestra `sudo cosmos confirm` con una hora límite, ejecútalo antes de esa hora. Si no, la entrada al Mac
vuelve a como estaba.

Después, el aislamiento de la cuenta del agente:

```sh
sudo cosmos set agent-account <agente>
sudo cosmos set isolate-internal-disk on
sudo cosmos set personal-volumes Personal
sudo cosmos set startup-check on
sudo cosmos apply --check
sudo cosmos apply
```

Qué hace cada opción:

- `isolate-internal-disk` deja sin montar el disco interno. Solo vale si el Mac arranca desde un disco externo.
- `personal-volumes` deja sin montar los volúmenes que nombres, separados por comas.
- `startup-check` comprueba al arrancar que el Mac arranca el macOS correcto.

Las tres son opcionales.

Sigue en 1.4.

### 1.3 Opción B: a mano

Son las órdenes que ejecuta `cosmos apply`, en el mismo orden. A mano no hay cuenta atrás que deshaga un error en la
entrada, así que hazlo en la consola. Lo que no tiene equivalente razonable a mano son las vistas previas (Caddy) y
Nebula: para ellas, usa la opción A. Si más tarde instalas con la línea, `cosmos` lee el estado del Mac y solo cambia
lo que falte.

#### 1.3.1 FileVault

```sh
fdesetup status
```

Debe decir `FileVault is On`. Si no, `sudo fdesetup enable`, y apunta la clave de recuperación.

#### 1.3.2 Cortafuegos de macOS

Encendido, en modo invisible y dejando entrar solo los servicios firmados del sistema:

```sh
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setglobalstate on
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setblockall off
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setallowsigned on
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setallowsignedapp off
sudo /usr/libexec/ApplicationFirewall/socketfilterfw --setstealthmode on
```

#### 1.3.3 Máquina dedicada (solo servidores)

Que no se duerma, que arranque sola tras un corte de luz y que Spotlight no indexe:

```sh
sudo pmset -a sleep 0 disksleep 0 powernap 0 standby 0 autorestart 1
sudo mdutil -a -i off
```

#### 1.3.4 Cuentas

**El agente, fuera de FileVault.** Primero mira la lista: tiene que quedar al menos un administrador en ella, o nadie
podrá desbloquear el disco. Si `<agente>` no aparece, sáltate la segunda orden.

```sh
sudo fdesetup list
sudo fdesetup remove -user <agente>
```

**Acceso remoto y Compartir pantalla, solo para administradores.** macOS deja entrar solo a los miembros de
`com.apple.access_ssh` y `com.apple.access_screensharing` cuando esos grupos existen. Mira si existen:

```sh
dscl . -read /Groups/com.apple.access_ssh GroupMembership
dscl . -read /Groups/com.apple.access_screensharing GroupMembership
```

Si un grupo no existe, créalo y añade un administrador enseguida, en este orden: un grupo vacío deja fuera a todas las
cuentas.

```sh
sudo dseditgroup -o create -q com.apple.access_ssh
sudo dseditgroup -o edit -a <admin> -t user com.apple.access_ssh
sudo dseditgroup -o create -q com.apple.access_screensharing
sudo dseditgroup -o edit -a <admin> -t user com.apple.access_screensharing
```

Repite el `-a` con cada administrador; uno nuevo no entra solo. Si `<agente>` está en algún grupo, sácalo:

```sh
sudo dseditgroup -o edit -d <agente> -t user com.apple.access_ssh
sudo dseditgroup -o edit -d <agente> -t user com.apple.access_screensharing
```

**Carpetas personales cerradas** a las demás cuentas, la del agente y la de cada administrador:

```sh
sudo chmod 700 /Users/<agente> /Users/<admin>
```

#### 1.3.5 Volúmenes que macOS no monta solo

Opcional. Para dejar sin montar el disco interno, el Mac tiene que arrancar desde un disco externo. Mira desde qué
contenedor arranca y qué volúmenes hay:

```sh
diskutil info / | grep "APFS Container Reference"
diskutil apfs list
```

En `diskutil apfs list` busca:

- los volúmenes con rol `(System)` y `(Data)` del disco interno, que debe ser otro contenedor que el de arriba;
- cada volumen personal que quieras dejar sin montar, como `Personal`.

Saca el UUID de cada uno:

```sh
diskutil info <diskXsY> | grep "Volume UUID"
```

Abre `/etc/fstab` con el editor que macOS trae para él, `sudo vifs`, y añade una línea por volumen, con su nombre
encima:

```text
# BEGIN cosmos: volumes not mounted
# Macintosh HD
UUID=<uuid> none apfs rw,noauto
# Personal
UUID=<uuid> none apfs rw,noauto
# END cosmos: volumes not mounted
```

Las marcas `BEGIN` y `END` son las que usa `cosmos`, que así reconoce el bloque. Quita Spotlight de los volúmenes que
estén montados ahora; seguirán montados hasta que reinicies:

```sh
sudo mdutil -i off /Volumes/<nombre>
```

#### 1.3.6 Disco de arranque

El Mac debe arrancar por defecto el macOS que estás usando. Las dos órdenes deben dar el mismo contenedor:

```sh
diskutil info "$(bless --getBoot)" | grep "APFS Container Reference"
diskutil info / | grep "APFS Container Reference"
```

Si no coinciden, elígelo en Ajustes del Sistema → General → Disco de arranque.

#### 1.3.7 Acceso por cable (solo servidores)

Hazlo solo después de 1.3.4, cuando `com.apple.access_ssh` tiene un administrador y no tiene al agente.

Acceso remoto también acepta la contraseña de FileVault tras un corte de luz, antes de que se carguen las reglas de
entrada. Usa una contraseña fuerte.

Busca el servicio del puerto del cable, como `en5`:

```sh
networksetup -listnetworkserviceorder
```

Deja que tome la dirección solo y enciende Acceso remoto:

```sh
sudo networksetup -setdhcp "<servicio del cable>"
sudo launchctl enable system/com.openssh.sshd
sudo launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist
```

Sin acceso por cable, Acceso remoto va apagado:

```sh
sudo launchctl disable system/com.openssh.sshd
sudo launchctl bootout system/com.openssh.sshd
```

#### 1.3.8 Regla de entrada

`cosmos` carga en pf el ancla `com.apple/250.cosmos-entry` y la vuelve a calcular cada vez que cambia la red. A mano,
la regla es fija:

- entra solo por `lo0` y por el cable (`en5` en el ejemplo), desde direcciones locales, a SSH y Bonjour;
- Compartir pantalla no entra desde ninguna red;
- Bonjour no sale más que por el cable.

Sin cable, borra las líneas que nombran `en5`.

```sh
sudo mkdir -p /etc/cosmos
sudo tee /etc/cosmos/entry.rules >/dev/null <<'EOF'
block drop in quick on ! lo0 proto { tcp, udp } from any to any port 5900
pass out quick on lo0 all keep state
pass out quick on en5 all keep state
block drop out quick proto udp from any to any port 5353
block drop out quick proto udp from any port 5353 to any
pass out quick all keep state
pass in quick on lo0 all
pass in quick inet proto icmp all
pass in quick inet6 proto icmp6 all
pass in quick inet proto udp from any port 67 to any port 68
pass in quick inet6 proto udp from fe80::/10 port 547 to fe80::/10 port 546
pass in quick on en5 reply-to en5 inet proto tcp from 169.254.0.0/16 to any port 22 keep state
pass in quick on en5 reply-to en5 inet proto udp from 169.254.0.0/16 to any port 5353 keep state
pass in quick on en5 reply-to en5 inet6 proto tcp from fe80::/10 to any port 22 keep state
pass in quick on en5 reply-to en5 inet6 proto udp from fe80::/10 to any port 5353 keep state
block drop in quick all
EOF
sudo pfctl -a com.apple/250.cosmos-entry -f /etc/cosmos/entry.rules
sudo pfctl -E
```

Las reglas cargadas así se pierden al reiniciar. Para que se carguen al arrancar, crea un trabajo de launchd. Lleva la
misma etiqueta y la misma ruta que el de `cosmos`, que lo sustituye si instalas después.

```sh
sudo tee /Library/LaunchDaemons/com.cosmos.network-entry.plist >/dev/null <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.cosmos.network-entry</string>
  <key>ProgramArguments</key>
  <array><string>/sbin/pfctl</string><string>-E</string><string>-a</string>
    <string>com.apple/250.cosmos-entry</string><string>-f</string><string>/etc/cosmos/entry.rules</string></array>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
EOF
sudo launchctl bootstrap system /Library/LaunchDaemons/com.cosmos.network-entry.plist
```

Para dejar entrar desde una red de confianza:

1. Añade `pass in quick on <puerto> all` antes de la última línea.
2. Vuelve a cargar las reglas con `pfctl -a`.

Ojo: a mano, eso abre ese puerto en cualquier red a la que se conecte. `cosmos` lo abre solo en la red que marcas
como privada, reconocida por su nombre y su router.

### 1.4 Reiniciar y comprobar

Cierra la sesión de la cuenta del agente si estaba abierta y reinicia el Mac. Después, en la cuenta de administrador:

- **Con el instalador:** `sudo cosmos check`. Dice `ok`, `MISSING` o `skipped` de cada medida y sale con 1 si falta
  alguna.
- **A mano:**

  ```sh
  fdesetup status
  sudo fdesetup list
  /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate --getstealthmode
  dscl . -read /Groups/com.apple.access_ssh GroupMembership
  dscl . -read /Groups/com.apple.access_screensharing GroupMembership
  stat -f '%Lp %N' /Users/*
  diskutil info <diskXsY> | grep "Mounted"
  sudo pfctl -a com.apple/250.cosmos-entry -s rules
  sudo pfctl -s info | head -n 1
  ```

  Lo esperado:

  - FileVault encendido, con `<agente>` fuera de su lista.
  - El cortafuegos encendido y en modo invisible.
  - `<agente>` fuera de los dos grupos, y los administradores dentro.
  - `700` en las carpetas personales.
  - `Mounted: No` en cada volumen que dejaste sin montar.
  - Las reglas cargadas y pf en `Status: Enabled`.

## Parte 2. Cuenta del agente

Entra en la cuenta `<agente>` en la consola del Mac. La primera vez macOS crea su carpeta personal. Nada de esta parte
usa `sudo`: si algo lo pide, lo hace un administrador desde su cuenta.

### 2.1 mise y Claude Code

**Con el instalador**, la misma línea, sin `--check`:

```sh
curl -fsSL https://raw.githubusercontent.com/ttorio-labs/cosmos-satellite-cli/main/installer.sh | bash
```

Instala mise en `~/.local/bin` y Claude Code, y deja la guía `~/cosmos-agent.md`.

**A mano.** Baja mise, compara la suma e instálalo. La versión y el SHA-256 son los que fija `installer.sh`; hoy,
`2026.11.15`.

```sh
cd "$(mktemp -d)"
curl -fsSLO https://github.com/jdx/mise/releases/download/v2026.11.15/mise-v2026.11.15-macos-arm64.tar.gz
shasum -a 256 mise-v2026.11.15-macos-arm64.tar.gz
```

La suma debe ser `67b3b4ed4cbef2b67f077ca2f418886bc0ede86c88dcd606d8a7c3c908046b1a`. Si coincide:

```sh
tar -xzf mise-v2026.11.15-macos-arm64.tar.gz
mkdir -p ~/.local/bin
install -m 755 mise/bin/mise ~/.local/bin/mise
curl -fsSL https://claude.ai/install.sh | bash
```

En los dos casos, deja mise y `~/.local/bin` en cada terminal nueva:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zprofile
echo 'eval "$(mise activate zsh)"' >> ~/.zshrc
```

Cierra Terminal y ábrelo otra vez. `mise --version` y `claude --version` deben responder.

### 2.2 Entrar en Claude

```sh
claude
```

La primera vez te pide entrar con tu cuenta de Claude. Al terminar, sal con `/exit`.

### 2.3 GitHub e identidad de Git

```sh
mise use -g gh
gh auth login
gh auth setup-git
git config --global user.name "<tu nombre>"
git config --global user.email "<id>+<usuario>@users.noreply.github.com"
```

- `gh auth login`: elige GitHub.com, HTTPS y entrar con el navegador.
- El correo `noreply` está en GitHub, en Settings → Emails.

### 2.4 Carpetas y repositorios

Elige dónde van los repositorios y la carpeta de sesiones. Los repositorios van en una carpeta llamada `workspaces`:

```sh
mkdir -p <repos>/workspaces <sesiones>
gh repo clone ttorio-labs/cosmos-conventions <repos>/workspaces/cosmos-conventions
```

Clona igual cada repositorio con el que vayan a trabajar los agentes, uno junto a otro. En cada clon:

```sh
cd <repos>/workspaces/<repositorio>
mise trust
mise install
```

Después ejecuta el bloque de *New clone* de `docs/machine-setup.md`, que está en el propio repositorio. Ese bloque:

- crea `develop`;
- instala los hooks de pre-commit;
- fija los ajustes de Git;
- avisa si la identidad no es `noreply`.

Instala las dependencias como dice el `docs/development.md` de cada repositorio.

### 2.5 Carpeta de sesiones

La carpeta de sesiones enlaza los ajustes de una copia principal de Cosmos, para que las tareas trabajen en sus
espacios de trabajo. La orden que la prepara está en *Sessions folder* de `docs/machine-setup.md`.

1. Ejecútala desde `<sesiones>`.
2. En su primera línea, pon la ruta de `<repos>/workspaces/cosmos-conventions`.
3. Si no imprime nada, la carpeta queda preparada; si imprime algo, te dice qué falta.

Otra forma: abre Claude Code en `<sesiones>` con la orden de 2.7 y pídele que prepare la carpeta de sesiones con esa
copia.

### 2.6 Plugin de TypeScript y datos de uso

Una vez por cuenta, desde un repositorio con sus dependencias instaladas:

```sh
npm install -g typescript-language-server@6.1.0 typescript@5.9.3
claude plugin install typescript-lsp --marketplace anthropics/claude-plugins-official
DO_NOT_TRACK=1 TURBO_NO_UPDATE_NOTIFIER=1 npx --no turbo telemetry disable
DO_NOT_TRACK=1 npx --no openspec config set telemetry.enabled false
```

Las versiones son las que fija `docs/machine-setup.md` en *Agent plugins*.

### 2.7 Arrancar las sesiones

Una sesión de Cosmos arranca con el archivo de ajustes de las convenciones:

```sh
cd <sesiones>
claude --settings <repos>/workspaces/cosmos-conventions/.claude/settings.json
```

La primera vez, Claude Code pregunta si confías en la carpeta: sí. Para dirigir las sesiones desde la app de Claude,
usa Remote Control desde la misma carpeta:

```sh
claude remote-control --settings <repos>/workspaces/cosmos-conventions/.claude/settings.json --remote-control-session-name-prefix cosmos
```

Remote Control solo se usa cuando está admitido. `docs/machine-setup.md`, en *Remote sessions*, dice cuándo y cómo
dejarlo siempre en marcha.

### 2.8 Comprobar

```sh
mise --version
claude --version
gh auth status
git config --global user.email
cd <repos>/workspaces/cosmos-conventions
node -v
cat .nvmrc
```

Lo esperado:

- mise y Claude Code responden.
- GitHub dice que has entrado.
- El correo es el `noreply`.
- `node -v` coincide con `.nvmrc`.

Una sesión abierta en `<sesiones>` no avisa de nada al empezar.

## Si algo no sale

- **Con el instalador:** vuelve a escribir la línea, porque lo que ya está hecho no se repite. El último mensaje dice
  qué comprobación falló.
- **A mano:** repite solo el paso que falló. Cada orden se puede repetir sin efectos extra, salvo `dseditgroup -o
  create`, que falla si el grupo ya existe.
