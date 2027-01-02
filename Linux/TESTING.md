# Vérifier Termiable sous Linux

Le même commit compile le moteur terminal Swift (`libMimpliTerminalNative.so`), le pont natif C11 GTK4 / Cairo / POSIX `forkpty` / WebKitGTK 6.0 (`libtermiable_linux_native.so`), le socle partagé `Termiable.Core`, l’application graphique Linux (`Termiable`, affichée sous le nom **Termiable** ou **Termiable Dev**), le CLI local `Mimpli.Control` (ainsi que le lien `mimpli`), les scripts shell (`Shell/`, `RemoteSession/`), le démon vocal Linux (`Voice/`) et le catalogue de skills embarqué (`Skills/`).

## Prérequis système (Wayland et X11)

Installer le SDK .NET 10, Swift 6 pour Linux, GCC, `pkg-config`, Git, Python 3, `tmux` et les bibliothèques de développement GTK4, WebKitGTK 6.0 et SQLite 3. Pour les notifications bureau et la dictée locale, `libnotify-bin` (`notify-send`) et un utilitaire de capture audio (`pw-record`, `parecord`, `arecord` ou `ffmpeg`) sont utilisés s’ils sont présents.

### Ubuntu 24.04+ / Debian 13+

```bash
sudo apt-get update
sudo apt-get install -y \
  build-essential pkg-config git curl python3 tmux xdg-utils xvfb \
  libgtk-4-dev libwebkitgtk-6.0-dev libsqlite3-dev libnotify-bin pipewire-audio-client-libraries
```

### Fedora 40+

```bash
sudo dnf install -y \
  gcc make pkgconf-pkg-config git curl python3 tmux xdg-utils xorg-x11-server-Xvfb \
  gtk4-devel webkitgtk6.0-devel sqlite-devel libnotify pipewire-utils
```

## Matrice de parité Linux vs macOS / Windows

| Zone | Couverture Linux | Tests automatiques | Contrôle sur hôte Linux réel |
| --- | --- | --- | --- |
| **Mode CTO (rail, barre latérale, chat)** | Bouton CTO en haut du rail gauche, groupes machines repliables (Ce PC + SSH), activation/désactivation, création rapide de projet vierge depuis `+`, import d’un dossier de projets en un clic, archivage/restauration/retrait et section Archivés dépliable, historique des conversations, mentions `@projet`, file d’attente au-dessus du compositeur, `/new`, `/clear`, `/goal`, `/history`, `/model`, `/effort`, `/terminal`, `/help`, filtrage `GOAL_COMPLETE`/`GOAL_CANCELLED` | `Termiable.Core.Tests` (`CtoCommandsTests`, `CtoCompletionsTests`, `CtoLinuxParityTests`, `ProjectFolderImporterTests`), `Mimpli.Smoke --linux-ui` | Interaction GTK4 complète, rendu Jour/Nuit et captures PNG (`TERMIABLE_SCREENSHOT_DIR`) |
| **Workers CTO** | Bandeau workers actifs, temps écoulé en direct (`0s`, `42s`, `3m 45s`, `1h 04m`), couleur machine (`MachineColors`), preuves cliquables/captures, inspecteur modal, workers terminés, reprise/arrêt/clôture/suppression, intégration panneau Agents | `Termiable.Core.Tests`, `Mimpli.Smoke --linux-ui` | Exécution réelle d’un worker CLI local ou SSH |
| **Agents & modèles** | Support complet `AGY`, `Claude`, `Codex` (dont `GPT-6.1 Terra`), `OpenCode` et `Pi` dans Chatable et CTO ; sélecteur d’agent CTO ; mode fixe, auto et dynamique 3 niveaux (`Simple`, `Standard`, `Complexe`) ; Computer Use (`peekaboo`) | `CtoAgentChoicesTests`, `CtoAgentSelectionTests`, `OpenCodePiTests` | Découverte réelle des CLI installés (`agy`, `claude`, `codex`, `opencode`, `pi`) |
| **Contrôle local / RPC** | **42 outils `mimpli_*`** câblés dans `LinuxControlDispatcher` (`cto_state/send/stop`, 8 `cto_project_*`, 6 `cto_worker_*`, 2 `cto_memory_*`, 5 `cto_kanban_*`, `cto_peekaboo`, `view: "cto"`, `chatable_open` 5 agents, workspace, terminal) + **13 outils `browser_*`** sur socket Unix `AF_UNIX` | `WslSshCtoTests`, `CtoLinuxParityTests`, `CtoStrategyMemoryTests`, `CtoKanbanTests`, `Mimpli.Smoke --linux-ui` | Appels `mimpli call ...` sur instance vivante |
| **Réglages, Notifications CTO & Vue MCP** | Réglages recherchables (Apparence & Terminal, CTO, Notifications CTO configurables, Serveurs MCP CTO/Workers en lecture seule sans secrets, Voix & Dictée, Connexions SSH, Raccourcis, Agents & Skills) | `CtoLinuxParityTests` (`McpServerInspector`, `CtoNotificationTracker`) | Notification bureau réelle `notify-send` + son `paplay`/`pw-play`/`aplay` |
| **Voix / Dictée Linux** | `scripts/voice/linux_voice_daemon.py` (protocole `VoiceWire` NDJSON, capture micro `pw-record`/`parecord`/`arecord`/`ffmpeg`, STT local `faster-whisper`/`whisper-cli`/`openai-whisper`, filtre anti-hallucination), bouton micro dans CTO (`Ctrl+Shift+M`) + diagnostic dans Réglages | `VoiceTests`, `python3 scripts/voice/linux_voice_daemon.py --probe` | Micro réel + transcription locale après `./scripts/voice/setup_linux_voice_env.sh` |
| **Terminaux, Navigateur, Explorateur & Git Diff** | POSIX `forkpty` + SSH `tmux`, héritage CWD `/proc`, worktrees Git isolés, WebKitGTK 6.0 MCP + `AES-256-GCM`, Explorateur 14 langages + récupération brouillons, Git Diff Unified/Split | `Mimpli.Smoke`, `Mimpli.Smoke --linux-ui` | Session Wayland / X11 native |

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

## Tests unitaires et suite cross-plateforme (`Termiable.Core.Tests`)

Exécutables depuis macOS, Linux ou Windows :

```bash
dotnet test Windows/Termiable.Core.Tests/Termiable.Core.Tests.csproj -c Release
```

## Parcours graphique automatisé (`Mimpli.Smoke --linux-ui`)

La suite `Mimpli.Smoke` exécute d’abord les groupes de vérifications multiplateformes sur `libMimpliTerminalNative.so` et `Termiable.Core`, puis pilote une instance graphique jetable (`--data`) sous Wayland, X11 ou `xvfb-run` :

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

- Le serveur de contrôle local sur socket Unix privé (`AF_UNIX`, permissions `0700`/`0600`) et les **42 outils `mimpli_*`**.
- La création d’espaces, de projets avec accents et espaces, de deux panneaux POSIX `forkpty` divisés avec héritage du répertoire courant lu dans `/proc/<fg_pgrp>/cwd`, ainsi que la création et l’archivage d’un worktree Git isolé (`termish/*`).
- L’ouverture d’un onglet **Chatable** divisé côte à côte depuis l’intérieur d’un shell POSIX via la commande `cta --split agy` (ainsi que le support `opencode` et `pi`).
- Le mode **CTO** : bascule `view: "cto"`, lecture `cto_state`, gestion des projets `cto_project_list`, `cto_project_create`, `cto_project_search`, `cto_project_set_enabled`, `cto_project_archive`, `cto_project_remove`, et `cto_worker_list`.
- Le navigateur intégré **WebKitGTK 6.0** piloté en arrière-plan via MCP (`browser_open`, `browser_read`, refus d’accès croisé depuis un second panneau terminal, `browser_fill`, `browser_click` déclenchant un dialogue JavaScript différé, `browser_dialog`, capture PNG `browser_screenshot` et `browser_navigate`).
- La fermeture propre sur `SIGTERM`, le chiffrement `AES-256-GCM` des cookies de session (`Browser/session.enc`), la réouverture de l’application et la restauration effective du cookie `HttpOnly` dans `WebKitGTK 6.0`.
- La navigation entre les vues `CTO`, `Settings` et `Projects`, avec capture PNG automatique des fenêtres lorsque `TERMIABLE_SCREENSHOT_DIR` est défini.

## Dictée vocale sous Linux

Pour préparer la transcription locale hors ligne sur Linux (`faster-whisper` + `numpy` dans `~/.local/share/termish/linux-voice-venv`) :

```bash
./scripts/voice/setup_linux_voice_env.sh
python3 scripts/voice/linux_voice_daemon.py --probe
```

Sans environnement STT installé, Termiable reste totalement fonctionnel et affiche l’état des outils audio/STT dans **Réglages → Voix et dictée** (avec commande d’installation).

## Vérification croisée depuis macOS

Depuis macOS (sans GTK4/WebKitGTK), on peut compiler et tester le code managé partagé, Linux et Windows :

```bash
dotnet test Windows/Termiable.Core.Tests/Termiable.Core.Tests.csproj -c Release
dotnet build Linux/Termiable.Linux/Termiable.Linux.csproj -c Release
dotnet build Windows/Mimpli.Windows/Mimpli.Windows.csproj -c Release -r win-x64
```

La compilation de `Linux/Native/termiable_linux_native.c`, du moteur Swift `libMimpliTerminalNative.so` et l’exécution GTK4/WebKitGTK 6.0 (`build-linux.sh --desktop-smoke` / `Mimpli.Smoke --linux-ui`) requièrent un hôte Linux avec les en-têtes `gtk4` et `webkitgtk-6.0`.
