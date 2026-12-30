# Vérifier Termiable sous Windows

Le même commit compile le moteur terminal Swift (`MimpliTerminalNative.dll`), le socle partagé `Termiable.Core`, l’application WPF Windows (`Mimpli.exe`, affichée sous le nom **Termiable** / **Termiable Dev**), le CLI local `Mimpli.Control.exe`, les scripts shell (`Shell/`) et le catalogue de skills embarqué (`Skills/`).

## Prérequis Windows 11 et WSL 2

Installer le SDK .NET 10 Desktop, Swift 6 avec ses composants Visual Studio C++, Git et le runtime Microsoft Edge WebView2. Préparer une distribution WSL 2 avec Python 3 et Git pour les opérations fichiers et Git Diff. Le client OpenSSH Windows et `tmux` 3.3+ côté serveur permettent les sessions SSH persistantes.
[Installer Swift sur Windows](https://www.swift.org/install/windows/) · [Runtime WebView2](https://learn.microsoft.com/en-us/microsoft-edge/webview2/concepts/distribution)

```powershell
wsl --list --verbose
dotnet test Windows/Termiable.Core.Tests/Termiable.Core.Tests.csproj -c Release
.\scripts\build-windows.ps1 -Smoke
.\scripts\build-windows.ps1 -DesktopSmoke -Distribution Ubuntu
```

## Vérification croisée depuis macOS

La compilation croisée complète (.NET 10 WPF `win-x64` / `win-arm64` + `Termiable.Core`) se vérifie directement depuis macOS :

```bash
dotnet build Windows/Mimpli.Windows/Mimpli.Windows.csproj -c Release -r win-x64
```

## Captures de l’interface

Après un changement visuel, produire les captures puis les regarder en Nuit et en Jour. La commande ouvre la vraie fenêtre sur un profil jetable et fonctionne aussi depuis une session SSH.

```powershell
$app = 'dist\windows\win-x64\Mimpli.exe'
Start-Process $app -ArgumentList '--capture-preview', "$env:TEMP\termiable-captures" -Wait
```

Elle couvre les terminaux (barre latérale ouverte et repliée), une machine WSL, le CTO vide et en conversation, les menus `@` et `/`, ses réglages sur chaque agent et en mode dynamique, la dictée (enregistrement, transcription, microphone absent), l’indicateur flottant et les réglages. Elle ne montre ni les ombres ni le cadre natif de la fenêtre. Ne commiter aucune image.

## Dictée vocale

`Mimpli.Voice.exe` possède le microphone et le modèle ; l’application le pilote par ses flux standard. `build-windows.ps1` télécharge les modèles une fois dans `.build/voice-models`, vérifie leur empreinte et les copie dans `models/`. Si ce dossier manque, la première dictée les télécharge dans `%LOCALAPPDATA%\Termiable\models`. Ne jamais les commiter.

```powershell
$voice = 'dist\windows\win-x64\Mimpli.Voice.exe'
# Texte d’un enregistrement WAV 16 kHz mono, sur la carte graphique puis sur le processeur.
& $voice transcribe phrase.wav
& $voice transcribe phrase.wav --cpu
# Un enregistrement de silence doit donner un texte vide.
& $voice transcribe silence.wav
```

Sans microphone, `Mimpli.Voice.exe serve --loopback` enregistre ce que jouent les haut-parleurs avec le même code de capture. Le lancer dans la session du bureau (une session SSH n’a pas de périphérique audio), écrire `{"op":"start"}`, jouer un fichier, puis écrire `{"op":"stop"}`.

Avec un microphone : cliquer sur le microphone du CTO ou `Ctrl+Maj+M`, parler, valider avec `Entrée` ; le texte s’insère sans être envoyé. Vérifier aussi `Échap`, le changement de page pendant l’enregistrement, le débranchement et l’accès refusé dans les paramètres de confidentialité.

### Raccourci global

Réglages, **Dictée à CTO** : choisir la combinaison, le mode, puis essayer depuis une autre application, Termiable étant réduit.

- `Ctrl+Alt+Espace` par défaut. Le curseur doit rester dans l’application en cours et l’indicateur apparaître sur l’écran utilisé.
- Mode « Maintenir » : l’envoi suit le relâchement ; un appui de moins de 0,3 s n’envoie rien.
- `Échap` annule, y compris pendant la transcription, et redevient libre ensuite.
- Un raccourci déjà pris par une autre application est signalé dans les réglages.
- Pendant une réponse de CTO, le message attend et part à la fin de celle-ci.

## Installation

`scripts\install-windows.ps1` installe le build pour l’utilisateur courant dans `%LOCALAPPDATA%\Programs\Termiable`, met à jour les raccourcis et prépare la carte graphique. Il demande à Termiable de se fermer sans jamais l’arrêter de force, et garde la version remplacée dans `Termiable.previous`.

## Conversation avec CTO

`Mimpli.exe --verify-cto-conversation` ouvre la vraie fenêtre sur un profil jetable et parle au CTO par son compositeur : message tapé, texte dicté, arrêt suivi d’un nouvel envoi, puis dictée par le raccourci global (page CTO masquée, message mis en attente, `Échap`, raccourci déjà pris). Le dernier point demande le bureau : par SSH, il est annoncé comme ignoré. Un faux agent et un faux moteur de dictée répondent, sans réseau, compte ni microphone. `build-windows.ps1 -Smoke` lance cette vérification, qui fonctionne aussi par SSH.

### Agents, modèles et efforts

La même commande ouvre ensuite le menu de la pastille d’agent, puis les réglages du CTO, et passe par AGY, Claude, Codex, OpenCode, Pi, puis de nouveau AGY, pour l’orchestrateur, les workers fixes et la grille dynamique. À chaque bascule, elle contrôle la liste des modèles, le modèle et l’effort retenus, le fichier enregistré et la commande réellement lancée vers cinq faux agents. Les listes y sont fixes (`CtoSampleCatalog`) ; les règles sont couvertes par `CtoAgentChoicesTests` et `CtoAgentSelectionTests`.

Dans l’application, les listes viennent du PC : `agy models`, les alias de Claude, `~/.codex/models_cache.json`, `opencode models` et `pi --list-models --offline`. À vérifier à la main après un changement de découverte :

- la pastille en haut à droite du CTO propose les agents installés et connectés, et retient le choix après un redémarrage ;
- dans les réglages, à côté d’elle, les modèles de chaque agent correspondent à ceux des CLI ;
- un modèle AGY porte son effort dans son nom, le menu Effort disparaît donc ;
- un agent absent ou déconnecté est signalé, et la grille le remplace.

### Agents installés dans WSL

Un dossier Windows garde l’agent installé sous Windows. S’il n’y est pas, ou si une distribution est choisie dans « Exécution », l’agent de WSL travaille sur le même dossier (`/mnt/<lettre>/…`, ou le point de montage de `wsl.conf`). `WslAgentTests` couvre la recherche, son cache, le choix, les chemins et le script de lancement sans WSL. Lancer aussi cette suite sous Linux : l’arrêt d’un tour y est vérifié sur de vrais processus.

`wsl.exe` lui-même demande un PC où WSL est installé. À vérifier à la main :

- installer `opencode` ou `pi` seulement dans WSL : la pastille du CTO le propose avec « WSL · distribution », sans figer la fenêtre pendant la recherche ;
- lui confier une tâche dans un projet Windows : il répond, lit et écrit dans le bon dossier ;
- arrêter la réponse : `wsl --exec ps aux` ne montre plus l’agent ;
- `/terminal` reprend la conversation dans la distribution ;
- un worker isolé lancé dans WSL sur un dépôt Windows peut exécuter `git status` dans son worktree.

La distribution par défaut est interrogée même arrêtée, ce qui la démarre ; les autres seulement si elles tournent déjà ou sont choisies.

### `@projet` et commandes `/`

La même commande tape aussi dans le compositeur : liste et filtre des projets, `↑` `↓` `Entrée` `Tab` `Échap` et clic, puis l’effet de chaque commande. Le faux `codex` garde ce qui lui est demandé, ce qui prouve la directive du mode Goal, son rappel après un worker et la reprise d’une conversation. Les règles sont couvertes par `CtoCommandsTests`.

- `/` propose les commandes en début de message ou après un espace. Une commande choisie en cours de phrase passe en tête, là où elle prend effet ; un chemin comme `/etc` ne propose rien.
- `/new`, `/clear`, `/history`, `/model`, `/effort`, `/terminal` et `/help` agissent aussi pendant une réponse. `/new` et `/clear` gardent la conversation quittée dans `/history`.
- Après `/goal`, CTO reçoit en plus la consigne de vérifier ses critères à chaque fin de worker. Un message sans `/goal`, l’arrêt de la réponse ou une nouvelle conversation y met fin.

### Fin d’un worker

La même commande lance des workers dont le faux agent écrit une étape puis une conclusion. Elle contrôle ce que CTO reçoit, la ligne `↳` et la synthèse affichées, l’attente et le regroupement quand CTO répond déjà, et le repli quand CTO échoue. Les règles sont couvertes par `CtoCompletionsTests`.

- Un worker terminé ou en erreur réveille CTO avec sa **conclusion**, c’est-à-dire le texte écrit après son dernier outil. Le `result` de AGY contient aussi les étapes : il ne suffit pas.
- Les workers qui finissent à moins de 350 ms d’écart, ou pendant une réponse, sont annoncés ensemble. Un message déjà en attente passe avant eux. Un worker arrêté à la main ne réveille pas CTO.
- Si CTO échoue, la conversation montre la conclusion des workers et l’erreur.
- Aucun aperçu ne coupe un mot (`CtoText`).

## Couverture de la suite automatique (`Mimpli.Smoke`)

Le parcours `-DesktopSmoke` démarre une instance isolée (`--data`) et valide de bout en bout :

- Les **24 outils de contrôle `mimpli_*`** via Named Pipe (`space_create`, `project_create`, `project_attach`, `session_create`, `terminal_split`, `terminal_read`, `terminal_send`, `chatable_open`, `cto_worker_spawn/send/list/read/stop/remove`, `cto_peekaboo`, `view`, `select`, `tab_move`, `remove`).
- Deux vrais panneaux **ConPTY** divisés héritant du répertoire courant et exécutant PowerShell (`pwsh`, `powershell`, `cmd.exe`) + WSL 2 (avec traduction bidirectionnelle des chemins Windows ↔ WSL).
- La vue **CTO** (barre latérale multi-machines repliable Windows/WSL/SSH, sélecteur d'exécution CTO Windows/WSL, réponses Courtes/Détaillées, grille dynamique de workers, cartes teintées par machine, Computer Use `peekaboo-win`, preuves cliquables liens/captures) et sa persistance dans `workspace.json`.
- L’ouverture d’un onglet **Chatable** multi-agent (`AGY`, `Claude`, `Codex`, `OpenCode`, `Pi`) en vue divisée et sa persistance dans `workspace.json`.
- La navigation entre les vues principales (`Projects`, `CTO`, `Settings`).
- Le navigateur **WebView2** intégré (`mimpli_browser` MCP) : ouverture d’onglet en arrière-plan sans voler le focus clavier du terminal, isolation stricte par panneau propriétaire, interception des dialogues JavaScript, capture PNG et restauration chiffrée DPAPI des cookies de session après redémarrage.

## Parcours interactifs à contrôler sur Windows 11

- **Design System Mistral & Thème `System` / `Day` / `Night`** : basculer le thème Windows sombre/clair en mode `System`, puis choisir **Apparence** dans le menu `⋯` de la barre du haut ; vérifier que la barre latérale, les onglets, les terminaux (Mode 2031), l’explorateur de fichiers, Git Diff et Chatable basculent immédiatement avec un contraste net.
- **Fenêtre et rail (`48px`)** : déplacer, agrandir (y compris par ancrage au survol du bouton) et réduire la fenêtre depuis la barre du haut ; vérifier l’ordre du rail (CTO, Ce PC, WSL, SSH) ; basculer entre `Ce PC`, les distributions WSL détectées et les machines SSH dans le rail gauche ; replier la barre latérale (`Ctrl+Shift+B`) en vérifiant que le rail `48px` reste accessible ; contrôler les 3 jauges de quota (`Codex`, `Claude`, `AGY`) et leurs popups de fenêtres de réinitialisation, ainsi que le panneau persistant **Agents** en bas de la colonne projets (tri par état / activité récente et navigation `Ctrl+1..9`).
- **Terminal & Protocoles avancés** : tester les polices italiques, soulignements (`Single`, `Double`, `Curly`, `Dotted`, `Dashed`), tracés vectoriels `U+2500..U+259F`, protocole clavier Kitty (`CSI u`), `modifyOtherKeys`, `Alt+Entrée` / `Alt+Retour arrière` / `Alt+Échap`, clavier AZERTY (`AltGr`), `OSC 52` (presse-papiers), `OSC 7503` (`cta` ouvrant Chatable), reprise automatique des conversations **Codex, Claude Code et AGY**, héritage du CWD lors d’un split, reconnexion automatique SSH après coupure/veille, et actions du menu contextuel (`Open in Explorer`, `Create Project from Folder`, y compris dans une fenêtre terminal détachée).
- **Les 5 types d’onglets de session (`+`)** :
  - **Terminal** : splits horizontaux/verticaux, glisser-déposer d’onglets entre groupes du dock.
  - **Chatable** : streaming `AGY` / `Claude` / `Codex`, sélecteurs dynamiques Modèle & Effort, collage d’image `Ctrl+V` depuis le presse-papiers, autocomplétion `@fichier` et `/commande`, rendu Markdown GFM (tableaux, blocs de code colorés avec bouton Copier), boutons de choix interactifs, historique et `Reprendre dans un terminal` (y compris exécution distante détachée sur SSH).
  - **Chrome (WebView2)** : bouton `🔑` Password for Agents, bannière d’approbation de redirection cross-origin, popups interceptées sans perte de focus terminal et fermeture automatique des onglets appartenant à un agent lorsque son panneau terminal est fermé.
  - **File Explorer** : coloration syntaxique nette sans double rendu, récupération automatique des brouillons non sauvegardés (`ExplorerRecovery`), aperçu PDF/images et `Reveal in Explorer`.
  - **Git Diff** : modes `Unified` et `Split` (défilement vertical synchronisé), filtres `All` / `Unstaged` / `Staged`, compteurs `+add / -del`, navigation entre hunks (`Alt+Haut` / `Alt+Bas`), recherche `Ctrl+F`, `Stage` / `Unstage` / `Discard` / corbeille sur Windows, WSL et SSH.
- **Projets archivés** : vérifier l’archivage et la restauration depuis **Projets archivés**.
