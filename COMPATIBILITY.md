# Compatibilité et limites vérifiées

Termiable (anciennement Mimpli) fonctionne nativement sur **macOS** (AppKit + Core Text + Chromium/CEF), **Windows 11** (.NET 10 WPF + ConPTY + WSL 2 + Microsoft Edge WebView2) et **Linux** (.NET 10 + GTK4 + Cairo/Pango + POSIX `forkpty` + WebKitGTK 6.0). Les trois plateformes partagent le même moteur terminal Swift (`TerminalCore` / `MimpliTerminalNative`), les mêmes protocoles d'agents et de sessions SSH `tmux`, ainsi que le socle applicatif commun `Platform/Termiable.Core` entre Windows et Linux. Aucun runtime serveur externe n'est nécessaire.

## Machines

- Le paquet et le bundle ciblent **macOS 13 ou plus récent**. Le build universel
  contient les tranches Apple Silicon et Intel. Les API plus récentes utilisées
  dans l’interface ont un garde de disponibilité.
- Revue du 12 novembre 2026 : **84 tests Release** réussis en ARM natif et les
  mêmes **84 tests x86_64 exécutés sous Rosetta**, sur un Mac M5 Pro en macOS
  26.6.2 avec Swift 6.4.2. Cela inclut les vrais shells, le rendu AppKit, les
  caractères Unicode, le clavier, les panneaux et la persistance du modèle.
- L’exécution sur un Mac Intel physique et sur macOS 13 n’a pas été vérifiée
  lors de cette revue. Le build universel ne suffit pas à prouver ces usages.
  L’interface complète n’est pas portée sur Windows ou Linux.
- Les bundles actuels sont signés ad hoc. Une distribution publique ordinaire
  nécessite encore la signature Developer ID et la notarisation Apple.

## Comptes et configuration

- Le shell provient du compte macOS, via `getpwuid`, avec `/bin/zsh` en repli.
  Les sessions utilisent le dossier du projet ou le dossier personnel du compte.
  Aucun chemin de Jeremy, de Caffeine, d’Homebrew ARM ou d’Homebrew Intel n’est
  codé en dur dans les sources applicatives.
- Projets et réglages restent dans le domaine macOS et le dossier Application
  Support du compte courant. Dev et stable utilisent des identifiants distincts.
  Les bases Codex sont lues en lecture seule dans `CODEX_HOME` absolu ou dans
  le dossier `.codex` de l’utilisateur, sans parcourir les conversations.
- Les noms de dossiers avec espaces, apostrophes et caractères Unicode passent
  les tests de PTY et de worktree. Les commandes Git utilisent des arguments
  structurés. Les lanceurs d’agents recherchent les CLI dans le PATH du shell.
- Les locales explicites sont conservées. Les valeurs vides de `LANG`,
  `LC_ALL` et `LC_CTYPE` sont omises afin de permettre le repli `en_US.UTF-8`.
  Un choix explicite comme `LC_CTYPE=C` reste prioritaire.
- Les préférences de couleurs explicites sont conservées par le PTY. Le lanceur
  Dev enlève le `NO_COLOR` des outils de compilation avant d’ouvrir l’app.
- La molette suit les modes souris xterm 1000/1002/1003 et l’encodage SGR 1006,
  utilisés par Codex plein écran. Le mode 1007 transmet des flèches sur l’écran
  alternatif quand la capture souris est inactive. Maj conserve le défilement
  local ; les fractions du trackpad sont accumulées et chaque événement produit
  au plus 64 rapports souris, sans file ni timer supplémentaires.

## Ressources et usages

- Rendu à la demande, sans timer de rafraîchissement permanent. Les glyphes sont
  mutualisés entre sessions, avec des caches limités à 512 entrées normales et
  256 entrées grasses. Les historiques et files d’entrée sont bornés.
- Le décor Trame (ciel imprimé en points et croix) se compose d’une tuile de
  ciel partagée de 256 Kio et de deux nuages calculés une fois à taille fixe
  (960 × 240 et 640 × 120 points, environ 1,2 Mio en tout), alignés sur une
  même grille de 4 points et jamais redimensionnés. Aucune image ne grandit avec
  la fenêtre, y compris sur un écran 6K. La vignette des panneaux vides garde une
  taille fixe (236 × 136 points).
- Historique : 2 000 lignes par terminal par défaut, au plus 20 000 via l’API.
  Dimensions du moteur : au plus 512 colonnes et 512 lignes. File de saisie :
  au plus 1 Mio par PTY. Le parseur borne les séquences CSI et OSC.
- Chaque shell actif et chaque agent externe consomment leurs propres
  ressources. La charge totale croît avec leur nombre : les limites du moteur
  ne constituent pas un plafond de RAM global pour l’app et ses descendants.
- L’index est mesuré avec 20 000 sessions **enregistrées** ; l’essai concurrent
  couvre **16 shells actifs**. Ces deux vérifications ont des périmètres distincts.
- La compatibilité VT complète, les graphèmes complexes et la saisie IME restent
  à étendre, comme indiqué dans le README. La prise en charge actuelle d’Unicode
  ne signifie pas que toutes les méthodes de saisie sont compatibles.

Les mesures reproductibles et leurs limites sont dans [PERFORMANCE.md](PERFORMANCE.md).


## Audit de conservation des fonctions — 14 novembre 2026

La mémoire projet Obsidian et le README ont servi d'inventaire, en tenant compte
des décisions les plus récentes qui remplacent les anciennes. Les optimisations
ne retirent aucune fonction ; les limites VT/IME et les plateformes disponibles
restent celles décrites plus haut.

| Fonctions à conserver | Vérifications |
| --- | --- |
| Grille VT, historique, couleurs, DIM, Unicode, souris et réponses aux programmes | TerminalCoreTests, TerminalRenderingTests, TerminalScrollTests |
| Shell de connexion, environnement, saisie, resize, sortie et 16 PTY concurrents | PTYSessionTests, TerminalKeyboardTests, TerminalPaneTests |
| Projets/espaces, dossiers, renommage, rangement, repli et ordre visible des agents | WorkspaceDocumentTests, WorkspaceMoveTests, SidebarDraggingTests, SidebarDisclosureTests, AgentVisibilityTests |
| Onglets, splits, proportions, focus et fenêtres autonomes | SessionTabTests, TerminalSplitViewTests, WorkspaceWindowTests |
| Reprise locale à la demande, cwd et UUID Codex exact, sans processus maintenu après fermeture | LocalTerminalRestoreTests, SessionConversationTitleTests, AgentCheckpointTests |
| Titres, logos et états Codex/Claude, effacement à leur sortie, grille Agents | SessionAgentTests, SessionConversationTitleTests, AgentNavigationTests |
| Raccourcis personnalisés et touches AZERTY | ShortcutTests, TerminalKeyboardTests |
| Apparence Trame jour/nuit, palettes et réglages | HalftoneThemeTests, InterfaceAppearanceTests, TerminalAppearanceTests, dix aperçus PNG |
| Quotas des agents et configuration | AgentUsageTests, ConnectionsSettingsTests |
| Worktrees, fichiers non commités archivés, branches conservées et nettoyage confirmé | GitWorktreeTests, WorktreeArchiveTests, WorktreeArchiveControllerTests |
| Dossiers et terminaux SSH persistants, découverte distante et archives sur leur machine | SSHConnectionTests, RemoteSSHIntegrationTests et WorktreeArchiveRemoteTests sur Caffeine, trois tests Python |
| Chrome des agents séparé, propriétaires des onglets, concurrence et focus utilisateur | BrowserProtocolTests et BrowserIntegrationTests avec un vrai profil temporaire Chrome |
| CLI compact, contrôle local et skill installé avec conservation des éditions personnelles | WorkspaceControlTests, ControlCLITests, ControlProtocolTests, SkillInstallerTests |
| Dev/prod séparés, anciens identifiants et alias, bundle Intel et ARM | run-dev.sh, signature stricte et vérification lipo des trois exécutables |

Résultats : **160 tests Release ARM réussis, zéro ignoré**, y compris les tests
optionnels Chrome, SSH et aperçus ; **160 cas Intel sous Rosetta, 156 réussis,
quatre contrôles optionnels ignorés**, aucun échec. Les dix PNG jour/nuit sont
identiques octet par octet à ceux de la référence avant rework. Le test Python
remote-session compte trois cas réussis. Les tests réseau n'utilisent que leurs
fixtures ; aucune conversation réelle n'est envoyée à un modèle.

Le contrôleur principal passe de 1 270 à 365 lignes en séparant projets,
cycle des terminaux, sessions SSH et métadonnées d'agents. Pour les trois
premiers modules, les corps déplacés sont identiques à la référence après
normalisation des seules visibilités Swift. La sauvegarde des notifications
fait l'objet des optimisations décrites dans PERFORMANCE.md.

### Refaire la vérification Intel

```sh
./scripts/test-intel.sh
```

Le script compile les tests x86_64 dans `.build/tests-x86_64`, puis exécute les
bundles avec `arch -x86_64` et le runner XCTest fourni par Xcode. Sur cette
installation, le compilateur et le helper de tests SwiftPM sont ARM seuls :
`swift test --arch x86_64` compile bien mais lance un helper ARM incapable de
charger ces bundles. La suite utilise XCTest, et n'a pas besoin de ce helper.
La compilation active `-enable-testing` pour les imports `@testable`.
Les variables optionnelles SSH/Chrome/aperçus restent disponibles.

Le build d'app utilise désormais `.build/app-universal` ou
`.build/app-native-<architecture>`. Un build de tests dans le cache par défaut
ne peut plus remplacer un exécutable entre la compilation et la copie du bundle.
Les deux architectures sont vérifiées avant et après la copie des trois
exécutables universels ; une erreur interrompt le build avant le remplacement
de l'app. Les binaires vérifiés conservent un minimum macOS 13.0.

Ces essais ne prouvent toujours pas l'exécution sur macOS 13, sur un Mac Intel
physique ou une interface Linux/Windows. Aucune promotion de production n'est
incluse dans cet audit.


## Navigateur intégré — 14 novembre 2026

CEF `156.0.30+g6028375`, Chromium `156.0.8078.96`, avec pont Objective-C++
et vues AppKit natives. SDK ARM et Intel épinglés par SHA-256 ; bundle universel
avec ressources communes et instantanés V8 pour chaque architecture. Le sandbox
Chromium reste actif, le contrôle CDP passe par CEF sans port réseau public.
Les fenêtres shell autonomes conservent le contrôleur Chrome séparé.

- **164 tests ARM réussis**, avec les cas réels Chrome séparé, SSH et les dix
  aperçus jour/nuit activés.
- **164 cas Intel sous Rosetta : 160 réussis, quatre optionnels ignorés**.
- **Parcours CEF réel complet ARM et Intel sous Rosetta réussi** : mêmes outils
  MCP que Codex/Claude, agents concurrents, refus d'accès croisés, saisie en
  arrière-plan, capture PNG, popup avec `window.opener`, `window.close`, dialogue
  JavaScript, téléchargement, défilement, navigation, cookies persistants et
  de session chiffrés, redémarrage, identités conservées, terminal restant arrêté
  lors d'une restauration Chrome et arrêt de tous les helpers.
- `scripts/test-chromium-integration.py` lance une copie jetable distincte avec
  des pages loopback, son fichier de contrôle et sa propre clé de chiffrement.
  Il nettoie uniquement ses données de test.
- Vérification native supplémentaire : menu **+ → Chrome**, aller/retour entre
  terminal et navigateur avec accessibilité conservée, saisie humaine et agent
  sur la même page, **⌘L**, précédent/suivant et saisie terminal pendant une action
  de l'agent sur une page en arrière-plan.

Les sessions locales restaurées conservent leurs dispositions, dossiers et
conversations Codex exactes. La gestion SSH/tmux reste indépendante du navigateur
local. Les iframes d'autres origines et les sélecteurs de fichiers restent manuels.
Google Sync, extensions Chrome et DRM ne sont pas annoncés comme pris en charge.
Les authentifications des comptes réels ne sont pas couvertes par les fixtures.
Un Mac Intel physique et macOS 13 réel restent à vérifier ; Rosetta et les cibles
Mach-O ne constituent pas cette vérification matérielle.

## Agencement des onglets — 15 novembre 2026

- Barre latérale repliable depuis la barre de titre, état conservé ; bouton
  **Nouveau** aligné sur les commandes de fenêtre et visible sans barre de titre.
- Groupes Terminal/Chrome imbriqués, dépôt aux quatre bords, regroupement central,
  réorganisation dans la barre et séparateurs redimensionnables. Identités,
  sélection et proportions sont sauvegardées dans chaque session.
- **170 tests ARM réussis** ; **166 réussis en Intel/Rosetta et quatre optionnels
  ignorés**. Le routage natif du dépôt rejette les autres sessions et sources
  externes ; 1 000 déplacements conservent tous les onglets sans duplication.
- Parcours réel Chromium/MCP ARM et Intel réussi avec déplacement du navigateur
  à droite puis dessous, restauration des groupes et cookies chiffrés. Le PID
  d'un vrai shell est conservé après déplacement à gauche puis dessous.
- Contrôle visuel natif : repli/réouverture, deux terminaux côte à côte, Chrome
  sous le terminal et saisie du formulaire après déplacement. Le geste physique
  de glisser-déposer n'a pas pu être confirmé par CUA (`noWindowsAvailable`) ;
  les tests natifs du pasteboard/destinataire ne prouvent pas ce geste complet.
- Les copies de test disposent de leur propre fichier de contrôle. Elles ne
  remplacent plus la connexion de contrôle d'une Dev ouverte dans un autre checkout.

## Portage complet Windows et Linux — 21 décembre 2026

- **Moteur Swift C ABI partagé (`Sources/MimpliTerminalNative/TerminalABI.swift`)** : expose l'intégralité des capacités de `TerminalCore` (`libMimpliTerminalNative.dylib` sur macOS, `MimpliTerminalNative.dll` sur Windows, `libMimpliTerminalNative.so` sur Linux), incluant les dimensions pixel par cellule (`CSI 14t`/`16t`), la synchronisation de palette DEC Mode 2031 (`\e[?997;1n`/`2n`), la réinitialisation des modes d'entrée à la fermeture d'un PTY, le protocole clavier Kitty (`CSI u` avec relâchement `:3`), `modifyOtherKeys`, les formes de curseur `DECSCUSR`, les styles de soulignement étendus, les hyperliens `OSC 8` et la file d'événements `OSC 52` (presse-papiers) et `OSC 7503` (`cta` Chatable).
- **Socle multiplateforme partagé (`Platform/Termiable.Core`, .NET 10)** : regroupe la logique métier portable entre Windows et Linux : identité Mistral Jour/Nuit/Système, rendu logiciel SVG/PNG/ICO de l'icône Monolith T Prod/Dev, couleurs machine unifiées (`MachineColors`), encodage clavier Kitty/`modifyOtherKeys`/AZERTY et souris xterm/SGR, géométrie vectorielle `U+2500..U+259F`, espaces par machine et archivage de projets/worktrees, import d'un dossier de projets en un clic (`ProjectFolderImporter`), reconnexion automatique SSH post-veille, serveur de contrôle double transport Named Pipe / socket Unix `AF_UNIX` couvrant les **42 outils `mimpli_*`** (incluant `cto_state/send/stop`, `cto_worker_*`, `cto_project_*`, `cto_memory_*`, `cto_kanban_*` et `cto_peekaboo`) et les 13 outils MCP `browser_*` + client `Password for Agents`, découverte et reprise exacte Codex/Claude/AGY/OpenCode/Pi + jauges de quotas + catalogue GPT-6.1 Terra, moteur CTO complet (`CtoWorkerManager`, `CtoAgentCatalog`, `CtoWorkerSettings` dynamique, `CtoCommands`, `CtoProjectMention`, `CtoConversations`, `CtoCompletions`, `CtoProjectDiscovery`, `CtoGoalMarkerFilter`, `CtoStrategyMemory`, `CtoNotifications`, `McpServerInspector`), explorateur de fichiers UTF-8/UTF-16/BOM avec coloration syntaxique 14 langages et récupération de brouillons, Git Diff Unified/Split avec Stage/Unstage/Discard, parseur Markdown GFM et Chatable multi-agent local/WSL/SSH détaché.
- **Application Windows (`Windows/Mimpli.Windows`, .NET 10 WPF)** : architecture complète à 3 colonnes (rail `48px` avec bouton CTO en tête, Windows, distributions WSL 2 et hôtes SSH + 3 anneaux de quota, barre latérale scopée et panneau persistant d'agents actifs), terminaux ConPTY + WSL + SSH `tmux`, mode CTO complet, dictée vocale native `Mimpli.Voice` (Whisper.net Vulkan/CPU), les 5 types d'onglets dockables (`Terminal`, `Chatable` 5 agents, `Chrome` WebView2 avec coffre DPAPI, `File Explorer`, `Git Diff`), projets archivés et réglages recherchables.
- **Application Linux (`Linux/Termiable.Linux` + `Linux/Native/termiable_linux_native.c`, .NET 10 + GTK4 + Cairo/Pango + POSIX `forkpty` + WebKitGTK 6.0)** : application native Wayland et X11 à parité complète (mode CTO complet avec rail, barre latérale CTO, chat CTO, cartes workers avec temps écoulé et couleur machine, 5 agents AGY/Claude/Codex/OpenCode/Pi, GPT-6.1 Terra, mode dynamique workers, 42 outils RPC `mimpli_*` + 13 outils `browser_*`, réglages CTO, notifications CTO configurables via `notify-send`, vue MCP en lecture seule sans secrets et dictée vocale Linux via `scripts/voice/linux_voice_daemon.py`).

## Matrice d'audit multiplateforme (macOS / Windows / Linux) — 30 décembre 2026

| Domaine / Fonctionnalité | macOS (`Sources/`) | Windows (`Mimpli.Windows` + `Core`) | Linux (`Termiable.Linux` + `Core`) | Notes & limites spécifiques Linux |
| --- | --- | --- | --- | --- |
| **Rail gauche & bouton CTO** | ✅ Bouton CTO en haut du rail, au-dessus de Ce Mac | ✅ Bouton CTO en haut du rail + PC / WSL / SSH + 3 anneaux de quota | ✅ Bouton CTO en haut du rail + Ce PC / SSH + 3 anneaux de quota | Badge d'état des workers actifs en infobulle et bouton actif dédié |
| **Barre latérale CTO** | ✅ Groupes machines repliables, activation, création projet vierge depuis `+`, ajout dossier, section Archivés, retrait/oubli | ✅ Groupes PC/WSL/SSH repliables, activation, ajout dossier, import dossier de projets en un clic | ✅ Groupes Ce PC/SSH repliables, activation, création rapide projet vierge depuis `+`, ajout dossier, import dossier de projets en un clic, archivage/restauration/retrait + section Archivés dépliable | Parité complète avec macOS + import de dossier Windows |
| **Chat CTO** | ✅ Historique, `@projet`, file d'attente au-dessus du compositeur, `/new`, `/clear`, `/goal`, `/history`, `/model`, `/effort`, `/terminal`, `/help`, filtrage `GOAL_COMPLETE`, Court/Détaillé | ✅ Historique, `@projet`, `/new`, `/clear`, `/goal`, `/history`, `/model`, `/effort`, `/terminal`, `/help`, Court/Détaillé, synthèse fin de worker (`CtoCompletions`) | ✅ Historique, `@projet`, file d'attente visuelle au-dessus du compositeur, `/new`, `/clear`, `/goal`, `/history`, `/model`, `/effort`, `/terminal`, `/help`, filtrage propre `GOAL_COMPLETE`/`GOAL_CANCELLED`, Court/Détaillé, pièces jointes images (`Ctrl+V` / `+ Image`), synthèse fin de worker | Filtrage `CtoGoalMarkerFilter` partagé dans `Termiable.Core` (stockage, rendu, RPC et notifications) |
| **Cartes workers CTO** | ✅ Bandeau workers actifs, temps écoulé en direct, couleur machine, inspecteur modal, preuves cliquables, relance/arrêt/clôture/suppression | ✅ Bandeau workers actifs, couleur machine, inspecteur modal, preuves cliquables, relance/arrêt/clôture/suppression | ✅ Bandeau workers actifs, temps écoulé en direct (`0s`, `42s`, `3m 45s`, `1h 04m`), couleur machine (`MachineColors`), inspecteur modal, preuves cliquables/miniatures, workers terminés, relance/arrêt/clôture/suppression, intégration panneau Agents | Horloge 1s mise à jour en direct sans recréer les cartes |
| **Agents & modèles** | ✅ AGY, Claude, Codex (`GPT-6.1 Terra`), OpenCode, Pi ; sélecteur CTO ; mode dynamique workers 4 niveaux | ✅ AGY, Claude, Codex (`GPT-6.1 Terra`), OpenCode, Pi (natif + WSL) ; sélecteur CTO ; mode dynamique workers 4 niveaux | ✅ AGY, Claude, Codex (`GPT-6.1 Terra`), OpenCode, Pi dans Chatable et CTO ; sélecteur d'agent CTO ; mode fixe / auto / dynamique 3 niveaux (`Simple`, `Standard`, `Complexe`) + Computer Use | Effort automatiquement masqué lorsque le modèle porte son effort (AGY) |
| **Contrôle local / RPC (`mimpli_*`)** | ✅ 43 outils (`cto_state/send/stop/tts`, `cto_project_*`, `cto_worker_*`, `cto_memory_read/update`, `cto_kanban_*`, `cto_peekaboo`, workspace/terminal/chatable) | ✅ 42 outils (`ControlTools.json`, sans `cto_tts` macOS) | ✅ 42 outils câblés dans `LinuxControlDispatcher` (`cto_state/send/stop`, 8 `cto_project_*`, 6 `cto_worker_*`, 2 `cto_memory_*`, 5 `cto_kanban_*`, `cto_peekaboo`, `view:"cto"`, `chatable_open` 5 agents, workspace/terminal) + 13 outils `browser_*` | Socket Unix privé `AF_UNIX` (`0700`/`0600`) |
| **Mode Kanban du CTO (tickets Factory Studio, désactivé par défaut)** | ✅ Réglage, pilule, prompt, 5 outils `cto_kanban_*` et réveil du CTO quand un ticket suivi est bloqué, prêt à fusionner ou terminé | ⚠️ Réglage, en-tête, prompt et outils ; suivi à la demande, sans réveil | ⚠️ Réglage, en-tête, prompt et outils ; suivi à la demande, sans réveil | Factory Studio n’existe que sur macOS et n’est joint que sur `127.0.0.1` : ailleurs, les outils répondent qu’il n’est pas ouvert |
| **Réglages CTO, Notifications CTO & Vue MCP** | ✅ Réglages CTO, Notifications macOS (`UNUserNotificationCenter`), Vue MCP lecture seule sans secrets | ✅ Réglages CTO + recherche ; notifications et vue MCP prêtes dans `Core` | ✅ Réglages recherchables (Apparence & Terminal, CTO, Notifications CTO configurables, Serveurs MCP CTO/Workers en lecture seule sans secrets, Voix & Dictée, Connexions SSH, Raccourcis, Agents & Skills) | Notifications bureau Linux via `notify-send` + son optionnel (`paplay`/`pw-play`/`aplay`) |
| **Voix / Dictée CTO** | ✅ `scripts/voice/cto_voice_daemon.py` (MLX Whisper + Qwen3-TTS + Kokoro + Silero VAD + raccourci global + overlay) | ✅ `Windows/Mimpli.Voice` (Whisper.net Vulkan/CPU + NAudio WASAPI + raccourci global + overlay) | ✅ `scripts/voice/linux_voice_daemon.py` (protocole `VoiceWire` NDJSON, capture micro `pw-record`/`parecord`/`arecord`/`ffmpeg`, STT local `faster-whisper`/`whisper-cli`/`openai-whisper`, anti-hallucination) + micro dans CTO (`Ctrl+Shift+M`) + diagnostic dans Réglages | Dictée dans la fenêtre CTO ; raccourci global hors fenêtre Wayland/X11 non imposé pour rester compatible Wayland natif sans privilèges |
| **Navigateur agent intégré** | ✅ CEF / Chromium + Password for Agents | ✅ WebView2 + DPAPI + Password for Agents | ✅ WebKitGTK 6.0 + `AES-256-GCM` + Password for Agents | Isolation stricte par jeton de panneau |
| **Terminaux, Explorateur & Git Diff** | ✅ PTY POSIX + SSH `tmux`, Explorateur, Git Diff | ✅ ConPTY + WSL 2 + SSH `tmux`, Explorateur, Git Diff | ✅ POSIX `forkpty` + SSH `tmux`, Explorateur, Git Diff | Héritage CWD via `/proc/<fg_pgrp>/cwd` |
