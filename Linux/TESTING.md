# Vérifier Termiable sous Linux

Le même commit compile le moteur terminal Swift (`libMimpliTerminalNative.so`), le pont natif C11 GTK4 / Cairo / POSIX `forkpty` / WebKitGTK 6.0 (`libtermiable_linux_native.so`), le socle partagé `Termiable.Core`, l’application graphique Linux (`Termiable`, affichée sous le nom **Termiable** ou **Termiable Dev**), le CLI local `Mimpli.Control` (ainsi que le lien `mimpli`), les scripts shell (`Shell/`, `RemoteSession/`) et le catalogue de skills embarqué (`Skills/`).

## Prérequis système (Wayland et X11)

Installer le SDK .NET 10, Swift 6 pour Linux, GCC, `pkg-config`, Git, Python 3, `tmux` et les bibliothèques de développement GTK4, WebKitGTK 6.0 et SQLite 3.

### Ubuntu 24.04+ / Debian 13+

```bash
sudo apt-get update
sudo apt-get install -y \
  build-essential pkg-config git curl python3 tmux xdg-utils xvfb \
  libgtk-4-dev libwebkitgtk-6.0-dev libsqlite3-dev
```

### Fedora 40+

```bash
sudo dnf install -y \
  gcc make pkgconf-pkg-config git curl python3 tmux xdg-utils xorg-x11-server-Xvfb \
  gtk4-devel webkitgtk6.0-devel sqlite-devel
```

## Construire et lancer Termiable sous Linux

### Build et vérification automatique complète (`--desktop-smoke`)

```bash
./scripts/build-linux.sh --desktop-smoke
```

Le build Dev place l’ensemble des binaires et ressources dans `dist/linux/linux-x64` (ou `dist/linux/linux-arm64`) et utilise le profil isolé `~/.local/share/termiable/dev` (tandis que `--prod` depuis un checkout propre de `prod` produit `dist/linux/stable/<rid>` avec le profil `~/.local/share/termiable/stable`).

### Relancer l’instance Dev locale

```bash
./scripts/run-linux-dev.sh
```

Ce script compile le canal `dev`, arrête proprement l’instance **Termiable Dev** existante détenant `~/.local/share/termiable/dev/instance.lock`, démarre le nouveau binaire et vérifie la disponibilité du socket Unix privé via `mimpli state`.

## Parcours graphique automatisé (`Mimpli.Smoke --linux-ui`)

La suite `Mimpli.Smoke` exécute d’abord les huit groupes de vérifications multiplateformes sur `libMimpliTerminalNative.so` et `Termiable.Core`, puis pilote une instance graphique jetable (`--data`) sous Wayland, X11 ou `xvfb-run` :

```bash
dotnet build Windows/Mimpli.Smoke/Mimpli.Smoke.csproj -c Release
export LD_LIBRARY_PATH="$PWD/dist/linux/linux-x64:${LD_LIBRARY_PATH:-}"
export MIMPLI_TERMINAL_LIBRARY="$PWD/dist/linux/linux-x64/libMimpliTerminalNative.so"
xvfb-run -a -s "-screen 0 1440x900x24" \
  dotnet Windows/Mimpli.Smoke/bin/Release/net10.0/Mimpli.Smoke.dll \
  --linux-ui "$PWD/dist/linux/linux-x64/Termiable" \
  --screenshots /tmp/termiable-linux-shots
```

Ce parcours valide de bout en bout :

- Le serveur de contrôle local sur socket Unix privé (`AF_UNIX`, permissions `0700`/`0600`) et les **21 outils `mimpli_*`**.
- La création d’espaces, de projets avec accents et espaces, de deux panneaux POSIX `forkpty` divisés avec héritage du répertoire courant lu dans `/proc/<fg_pgrp>/cwd`, ainsi que la création et l’archivage d’un worktree Git isolé (`termish/*`).
- L’ouverture d’un onglet **Chatable** divisé côte à côte depuis l’intérieur d’un shell POSIX via la commande `cta --split agy`.
- Le navigateur intégré **WebKitGTK 6.0** piloté en arrière-plan via MCP (`browser_open`, `browser_read`, refus d’accès croisé depuis un second panneau terminal, `browser_fill`, `browser_click` déclenchant un dialogue JavaScript différé, `browser_dialog`, capture PNG `browser_screenshot` et `browser_navigate`).
- La fermeture propre sur `SIGTERM`, le chiffrement `AES-256-GCM` des cookies de session (`Browser/session.enc`), la réouverture de l’application et la restauration effective du cookie `HttpOnly` dans `WebKitGTK 6.0`.
- Les mutations du **Kanban à 7 colonnes** sous verrou `flock` et la navigation entre les vues `Projects`, `Kanban`, `SoftwareFactory` et `Settings`, avec capture PNG automatique des fenêtres lorsque `TERMIABLE_SCREENSHOT_DIR` est défini.

## Vérification croisée de la compilation depuis macOS

```bash
dotnet build Linux/Termiable.Linux/Termiable.Linux.csproj -c Release
```
