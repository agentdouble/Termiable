# Mimpli

Dans une session, le **+** en haut à droite ouvre le menu des onglets.
**Terminal** ajoute un shell indépendant dans le dossier de la session ; les
autres onglets gardent leurs processus, leur historique et leurs panneaux divisés.
La croix ferme uniquement l’onglet concerné et ses shells. Le dernier onglet de
terminal reste ouvert. **Chrome** ajoute un navigateur Chromium dans les sessions
locales, partagé avec les outils de leur agent. Onglets et panneaux sont
sauvegardés à la fermeture puis rouverts à la demande.

Juste après les trois commandes macOS, l'icône de barre latérale la masque ou
la réaffiche, et **New** ouvre le menu de création. Les deux gardent cette place,
barre latérale masquée comme en plein écran. Le masquage est conservé.

Glissez un onglet Terminal ou Chrome vers le bord gauche, droit, haut ou bas
du contenu pour créer un groupe visible à côté. La zone de dépôt est surlignée.
Déposez-le au centre d'un autre groupe pour les réunir, ou dans sa barre pour
réordonner les onglets. Les séparateurs se redimensionnent à la souris. Chaque
session conserve ses groupes, leur sélection et leurs proportions. Le déplacement
conserve les processus et le propriétaire des pages ; les onglets restent dans
leur session. Le dernier terminal de la session reste protégé.

Le moteur de terminal macOS est écrit depuis zéro, sans dépendance tierce.
Le moteur VT et la session shell sont indépendants de la fenêtre AppKit.
Le navigateur utilise un module CEF séparé, chargé au premier usage.

## Lancer

Avec Xcode et Swift 6, sur macOS 13 ou plus récent. Le build complet du navigateur
requiert aussi Python 3.12+ et CMake 3.21+.

- **Dev** (`dev`, icône en trame sépia) se lance avec `./scripts/run-dev.sh`. La
  commande construit et relance `dist/Mimpli Dev.app`.
- **Stable** (`prod`, icône en trame encre et crème) est installée dans Applications.
  Jeremy décide quand promouvoir un commit vers `prod`. Depuis un checkout
  propre de cette branche, `./scripts/build-app.sh --prod --universal --install`
  construit et installe `/Applications/Mimpli.app`.

Les deux versions ont des réglages et listes de projets séparés. La stable
retrouve les données existantes de Termia et Termish. Les bundles universels Apple
Silicon et Intel sont signés localement avec une signature ad hoc par défaut.

### Windows Dev

Depuis Windows 11, avec le SDK .NET 10, Swift 6 et les outils de compilation
Windows requis par Swift, lancer depuis la racine du dépôt. Le navigateur
intégré utilise le runtime Microsoft Edge WebView2.

```powershell
.\scripts\build-windows.ps1 -DesktopSmoke -Distribution Ubuntu -Run
```

Le test utilise la distribution indiquée si elle figure en version 2 dans
`wsl -l -v`. `-Smoke` couvre le moteur partagé et ConPTY hors interface.
`-DesktopSmoke` ajoute un parcours dans une instance graphique jetable.
Le build Dev place l'exécutable dans
`dist/windows/win-x64` ou `dist/windows/win-arm64` selon le compilateur,
et charge l'espace de travail depuis `%LOCALAPPDATA%\Termiable\Dev` (avec reprise transparente d'un profil `%LOCALAPPDATA%\Mimpli\Dev` existant).

Le choix de machine propose Windows, les distributions WSL détectées et les
connexions SSH enregistrées. Les terminaux, worktrees, l'explorateur de fichiers,
Git Diff, Chatable, le Kanban à 7 colonnes et SoftwareFactory suivent ce choix.
Le CLI `Mimpli.Control.exe` fonctionne également depuis un terminal WSL.
Voir [les essais Windows](Windows/TESTING.md).

### Linux Dev

Depuis une distribution Linux Wayland ou X11 (Ubuntu 24.04+, Debian 13+, Fedora 40+),
avec le SDK .NET 10, Swift 6, GCC et les bibliothèques de développement `gtk4` et
`webkitgtk-6.0`, lancer depuis la racine du dépôt :

```sh
./scripts/build-linux.sh --desktop-smoke
./scripts/run-linux-dev.sh
```

Le build Dev place l'application GTK4 `Termiable`, le CLI `Mimpli.Control` (`mimpli`),
la bibliothèque Swift `libMimpliTerminalNative.so` et le pont natif
`libtermiable_linux_native.so` dans `dist/linux/linux-x64` ou `dist/linux/linux-arm64`,
et charge l'espace de travail depuis `~/.local/share/termiable/dev`. Le navigateur
intégré utilise WebKitGTK 6.0 avec chiffrement local AES-256-GCM des cookies de session,
et le contrôle local utilise un socket Unix privé (`AF_UNIX`).
Voir [les essais Linux](Linux/TESTING.md).

Le défilement remonte dans l’historique.
Les applications plein écran, dont Codex, reçoivent la molette lorsqu’elles
activent le protocole souris du terminal. Maj + molette garde l’historique local.
Sélectionner le texte à la souris, puis utiliser ⌘C et ⌘V.
Les flèches, les touches de navigation et F1–F12 transmettent les modificateurs
Maj, Option et Ctrl aux applications du terminal, dont **⇧←** dans Codex.

## Modules

- `TerminalCore` reçoit les octets du shell et expose la grille, le curseur, les
  lignes modifiées et les réponses VT. Le module Swift est indépendant de macOS.
- `TerminalSession` lance un shell de connexion, transmet les entrées et les
  sorties, et redimensionne le pseudo-terminal. Les appels POSIX sont isolés
  dans `TerminalPTY`.
- `BrowserModel` contient les identités et métadonnées persistées des pages.
- `NativeChromium` relie CEF à AppKit via une petite API C ;
  `ChromiumBrowser` gère les vues, le cycle de vie et le contrôle des pages.
  `MimpliChromiumHelper` héberge les sous-processus sandboxés du moteur.
- `Mimpli` dessine avec Core Text dans une vue AppKit, à la demande. L’historique est borné à 2 000 lignes par défaut.

La première version couvre les séquences ANSI usuelles, les couleurs
256 et RGB, l’écran alternatif et le collage encadré. La compatibilité VT
complète, les graphèmes complexes et la saisie IME restent à couvrir.

Les nouveaux shells activent les couleurs automatiques des commandes macOS
(`CLICOLOR=1`), sans les forcer dans les fichiers ou les pipes. Les préférences
`CLICOLOR` et `NO_COLOR` héritées sont conservées ; les fichiers de configuration
du shell restent prioritaires. Le lanceur Dev écarte le `NO_COLOR` des outils de
compilation pour éviter de désactiver les couleurs dans l’app.

```sh
swift test
```

`TERMISH_PREVIEW_DIR=/un/dossier swift test --filter WindowPreviewTests` rend
la fenêtre principale hors écran, de nuit et de jour, en PNG ; sans cette
variable, ce test est ignoré.

Les mesures reproductibles de débit et de mémoire et leurs limites sont dans
[PERFORMANCE.md](PERFORMANCE.md).
Le périmètre des machines, comptes et usages vérifiés est dans
[COMPATIBILITY.md](COMPATIBILITY.md).

## Projets et sessions

### Quotas Codex et Claude

Les jauges du pied de barre latérale interrogent les installations réelles des
CLI, même avec le PATH minimal fourni par Finder. Les lanceurs interactifs
embarqués de Mimpli sont exclus de cette résolution.

Si la connexion Claude existe mais que son jeton d'accès a expiré, Mimpli demande
au CLI officiel de l'initialiser avec `--safe-mode --init-only`, sans conversation,
inférence, hooks, plugins ou MCP, puis relit sa connexion. Claude Code gère seul
le renouvellement et l'écriture des identifiants. Si cette opération échoue,
la jauge indique que la session a expiré et invite à ouvrir le CLI.

### Machines distantes

**Settings → Connections** permet d’ajouter une connexion SSH : nom, hôte ou
alias SSH, utilisateur, port, clé locale facultative et dossier de projets.
La configuration OpenSSH existante reste utilisée. La clé d’hôte doit déjà
être vérifiée dans `known_hosts` ; les clés privées restent sur le Mac et les
connexions des agents restent sur la machine distante.

Dans **Project → Create…** ou **Existing Folder…**, choisir **This Mac** ou une
connexion. **Browse…** parcourt les dossiers de cette machine. Le projet distant
porte une icône réseau ; son survol indique la machine et le chemin. Le **+**
ouvre un terminal sur cette machine, et le petit **+** y crée un worktree Git.
Déplacer le projet ou sa session dans un autre espace conserve sa machine.

La machine distante doit fournir OpenSSH, Python 3 et **tmux 3.3 ou plus récent**,
ainsi que les CLI des agents souhaités. Mimpli installe ses petits lanceurs sous
`~/.local/share/termish/ssh-v1` et utilise un serveur tmux dédié, sans charger la
configuration tmux de l’utilisateur. `codex` et `claude` gardent leurs terminaux
interactifs ; les titres et signaux d’activité reviennent dans Mimpli.

**Disconnect** et quitter Mimpli détachent les terminaux distants : leurs
processus continuent. **Reconnect** retrouve les mêmes processus, onglets et
panneaux. Fermer un panneau/onglet ou supprimer une session termine ses processus
distants ; si la machine est inaccessible, l’élément reste disponible pour réessayer.
Le retrait d’un projet termine également ses sessions distantes et garde ses fichiers.

Depuis un autre Mac, ajouter la connexion avec les accès propres à ce Mac, puis
rattacher le même dossier distant. Les sessions encore actives sont découvertes
sur la machine distante ; **Refresh Remote Sessions** dans le menu du projet
actualise la liste. Les espaces restent organisés dans chaque installation.
Seuls les noms, dossiers et dispositions de terminaux sont partagés : les
historiques des agents et les authentifications ne sont pas copiés.

Le test SSH réel est facultatif : définir `TERMISH_TEST_SSH_HOST`,
`TERMISH_TEST_SSH_USER` et `TERMISH_TEST_SSH_KEY`, puis exécuter
`swift test -c release --filter RemoteSSHIntegrationTests`. Il crée et nettoie
son propre projet temporaire distant. `python3 scripts/remote-session/test_agent.py`
vérifie la transmission des métadonnées même quand les séquences sont fragmentées.

### Projets locaux et rangement

Le bouton **+** en haut de la barre latérale, à hauteur des boutons de la fenêtre, propose **Space**, **Project**
et **Terminal**. **Project → Create…** crée un projet ; **Existing Folder…**
rattache un dossier. **Terminal** ouvre un terminal dans la fenêtre principale,
à la racine de la barre latérale, dans le dossier personnel. Son nom est conservé
entre les lancements ; il propose les mêmes commandes de panneaux qu’une session de projet.
L’écran vide permet aussi de créer ou rattacher un projet directement,
sans créer d’espace au préalable.
Le **+** d’un espace propose les deux choix directement dans cet espace.
Le menu contextuel d’un projet propose **Remove Project…** pour le retirer de Mimpli.
Le retrait ferme les terminaux du projet et conserve ses fichiers sur le disque.
Au survol d’un espace ou d’un projet, le bouton **…** apparaît à gauche des +
et propose **Rename…**. Ces actions gardent leur place lorsqu’elles sont masquées.
Le nom est conservé dans Mimpli ; renommer un projet ne déplace ni ne renomme
son dossier sur le disque et conserve ses sessions.
Glisser une ligne dans la barre latérale pour déplacer un projet dans un espace,
ou un terminal dans un projet, un espace ou à la racine. Déposer entre deux lignes
pour changer leur ordre au sein du groupe. Le rangement est sauvegardé et chaque
terminal conserve son shell, sa sortie et son dossier de travail. Une session
isolée garde sa copie Git lorsqu’elle change de groupe.

Choisir **New Project** et saisir un nom pour créer un dossier sous la racine
des projets. **Existing Folder…** rattache un dossier déjà présent. Coller son
chemin complet (ou un chemin commençant par `~/`) ou le choisir avec **Browse…**.
Le menu contextuel d’un espace permet aussi de rattacher un dossier à cet espace. Cliquer
ensuite sur le **+** du projet pour ouvrir directement un shell. Mimpli nomme
la session automatiquement. Le terminal démarre dans le dossier du
projet. On peut y lancer les commandes et les agents de son choix.

Chaque session garde son terminal quand on en sélectionne une autre.
Le petit **+**, à gauche du **+** d’un projet, ouvre directement un terminal
dans une copie isolée du dépôt Git, sur une nouvelle branche locale. La copie
part du dernier commit local ; les modifications non commitées et les fichiers
locaux non suivis ne sont pas repris. Le chemin et la branche sont visibles au
survol de la session. Les panneaux créés dans cette session utilisent la même
copie, qui reste disponible après relance. Retirer une session déplace sa copie
isolée dans le dossier **Archives** de Mimpli, sur la machine du worktree, en
conservant ses fichiers et sa branche. **Settings → Personalization → Archived
worktrees** affiche le nombre de copies et leur taille ; **Open Local Folder** ouvre
les archives locales. **Empty Archives…** demande confirmation avant de supprimer
les dossiers archivés, y compris leurs fichiers non commités. Les branches Git
restent conservées. Les worktrees encore utilisés par un projet ou un terminal
ne sont ni déplacés ni nettoyés. Un déplacement impossible reste enregistré et
signalé dans les réglages, puis sera retenté à leur prochaine ouverture.
Sélectionner une session inactive ouvre son
shell. Si le shell de la session affichée se ferme, Mimpli le relance dans le
projet. Le menu contextuel permet de redémarrer le panneau actif ou d’arrêter
les shells d’une session en arrière-plan. La poubelle retire la session de
la liste et ferme ses shells. Par défaut, ⌘N crée une session et ⇧⌘N ouvre
une fenêtre shell autonome.

Dans un terminal, **Split Right** (⌘D) ajoute un panneau à droite et
**Split Down** (⇧⌘D) en ajoute un en dessous. Les deux commandes sont aussi
dans **File** et le menu contextuel du terminal. Chaque panneau ouvre son
shell dans le dossier du projet ou dans le dossier personnel pour une fenêtre
autonome. Glisser le séparateur pour ajuster les tailles et utiliser
**Close Pane** (⇧⌘K) pour fermer le panneau actif. La disposition reste
attachée à la session pendant l’exécution de Mimpli.

Quand Codex transmet son état au terminal, une roue indique une réponse en
cours. Un **?** signale une réponse terminée, une question, une autorisation
ou une connexion attendue. Avec le format de titre par défaut de Codex, Mimpli reprend le nom
de conversation transmis et le garde dans la barre latérale.

Lancez `mimpli-codex` pour afficher aussi un titre quand Codex transmet
l’identifiant d’une conversation encore sans nom. Mimpli consulte alors
uniquement les métadonnées locales de cette conversation. Les options de
Codex, comme `resume --last`, restent disponibles.

Claude Code 2.1.295 et versions ultérieures transmettent directement leurs
états et leur titre avec la commande `claude`. Pour une version antérieure,
`mimpli-claude` charge les hooks d’activité pour cette invocation.
Les options comme `--name` et `--resume` restent disponibles.

### Pilotage de Mimpli par les agents

Au premier lancement, Mimpli installe son skill **mimpli** pour les agents locaux
dans `~/.agents/skills/mimpli` (Codex) et `~/.claude/skills/mimpli` (Claude Code).
Il est disponible dans tous les projets de ce compte, y compris pour un agent
lancé en dehors de Mimpli. Les instructions détaillées sont lues à l'utilisation
du skill ; le pilotage de l'app n'ajoute plus automatiquement de serveur MCP.

Le skill utilise le CLI natif pour créer et ranger espaces/projets, ouvrir des
sessions et worktrees, piloter leurs onglets et panneaux, lire les terminaux et
leur envoyer une saisie. Les connexions SSH doivent déjà être configurées dans
Mimpli. L'app doit être ouverte pour répondre aux commandes.

Les sources livrées sont dans `skills/` : `manifest.json` déclare les skills,
leurs révisions et les agents destinataires ; chaque sous-dossier contient un
`SKILL.md` et ses ressources. Le build les embarque dans `Contents/Resources/Skills`.
Le module `AgentSkills` gère l'installation au lancement et les mises à jour,
sans dépendre d'un catalogue personnel ou d'un outil à installer séparément.
Incrémenter la révision du manifeste lorsqu'un skill change.

Mimpli met à jour uniquement ses propres copies non modifiées. Une version
personnelle, des éditions locales ou une copie plus récente sont conservées.
Les liens créés par un gestionnaire de skills restent utilisables ; une copie
gérée est reconnue par son reçu et les empreintes de ses fichiers. `mimpli skills`
affiche leur état. Les chemins des apps sont enregistrés au lancement dans
`~/Library/Application Support/Mimpli/AgentIntegration/runtimes/` : déplacer puis
rouvrir l'app actualise le lanceur, même hors du dossier Applications.

Les commandes utilisent les UUID renvoyés par `mimpli state`. Les actions passent
par la fenêtre active et sauvegardent l'organisation. Retirer un projet ferme
ses terminaux et conserve ses fichiers ; retirer un espace remet son contenu
à la racine. Envoyer une saisie peut exécuter une commande ou répondre à l'agent
du panneau : la réponse indique seulement les octets transmis. Lire ensuite le
terminal pour vérifier le résultat. `MIMPLI_PANE_ID` identifie le panneau d'origine.

Dans un terminal Mimpli, la commande `mimpli` cible automatiquement cette app.
Depuis le checkout de développement, utiliser explicitement le canal :

```sh
./scripts/mimpli --dev state
./scripts/mimpli --dev state projects
./scripts/mimpli --dev tools project_create
./scripts/mimpli --dev call space_create '{"name":"Mon espace"}'
./scripts/mimpli --dev tools
```

Le lanceur `scripts/mimpli` du skill installé fonctionne depuis n'importe quel
dossier. En dehors des terminaux Mimpli, choisir explicitement `--prod` ou `--dev`.
`state` donne un aperçu compact ; `state spaces`, `state projects [SPACE_UUID]`,
`state sessions [PROJECT_UUID]` et `state panes SESSION_UUID` ciblent le résultat.
`tools` liste seulement les actions, `tools ACTION` donne un seul schéma.
Les sorties complètes restent accessibles avec `state --full` et `tools --full`.

Un client MCP extérieur peut toujours lancer `./scripts/mimpli --dev mcp`.
Pour l'enregistrer explicitement dans sa propre configuration Codex :

```sh
codex mcp add mimpli -- /chemin/vers/termia/scripts/mimpli --dev mcp
```

Mimpli ne modifie pas la configuration globale MCP des agents. Le navigateur
des agents garde son activation distincte dans Settings. Le service natif utilise un
socket Unix privé, un accès renouvelé à chaque lancement et aucun port réseau.
Dev et stable ont des accès distincts ; `--prod` sélectionne explicitement la
stable. Ce contrôle vise l'espace principal de Mimpli ; les fenêtres shell
autonomes et l'édition des réglages/connexions restent dans l'interface.
Les agents SSH peuvent être pilotés via leurs panneaux, mais ne reçoivent pas
automatiquement le MCP du Mac distant. Comme le navigateur des agents, ce
service local n'isole pas un programme qui s'exécute déjà sous votre compte macOS.

### Navigateur intégré

Dans une session locale, **+ → Chrome** ouvre un vrai onglet Chromium dans
Mimpli. Le terminal continue de tourner lorsque vous passez au navigateur.
Précédent, suivant, rechargement, **⌘L**, formulaires, popups et téléchargements
sont disponibles ; les fichiers téléchargés vont dans **Downloads**.

Dans **Settings → Agents**, **Agent Browser** donne aux nouvelles sessions locales
Codex et Claude les outils MCP qui contrôlent ces mêmes pages. Aucun compte ou
réglage MCP global n'est modifié. Les commandes `codex` et `claude` sont branchées
dans zsh après les fichiers habituels ; `mimpli-codex` et `mimpli-claude` restent
accessibles explicitement dans les autres shells. Les outils naviguent, lisent,
cliquent, remplissent, défilent, capturent et répondent aux dialogues JavaScript.
Leurs actions restent en arrière-plan et vérifient le propriétaire de chaque page.
Les popups gardent leur lien `window.opener` et leur propriétaire.

Chaque onglet conserve son identifiant, sa session et son panneau d'agent dans
le document de travail. Au redémarrage, les pages se rouvrent à la demande ;
restaurer un onglet Chrome ne lance pas son terminal. Fermer un panneau révoque
son accès ; ses pages restent consultables manuellement. Désactiver **Agent
Browser** révoque les outils sans fermer les onglets utilisés à la main.

Le profil navigateur et sa clé de chiffrement macOS sont propres au canal Dev
ou stable. Le navigateur personnel n'est pas importé. Connectez-vous directement
dans Mimpli et saisissez vous-même mots de passe et 2FA. Les onglets du même
canal partagent les cookies : l'appartenance évite les erreurs de cible entre
agents, sans isoler leurs comptes sur un même site. Ce filtrage ne constitue
pas une sandbox pour les programmes exécutés sous votre compte macOS.

Le moteur est **Chromium/CEF**, avec le sandbox de ses sous-processus actif et
sans port CDP public. Google Chrome n'est pas requis pour les sessions de
l'espace principal. CEF est embarqué pour fonctionner hors ligne et respecter
le sandbox macOS ; il est chargé uniquement au premier onglet et arrêté à la
fermeture de Mimpli. Les ressources communes ARM/Intel sont présentes une seule
fois dans le bundle universel, avec les deux instantanés V8.

Ce navigateur ne propose pas la synchronisation Google Chrome ni son catalogue
d'extensions. Les iframes d'autres origines et les sélecteurs de fichiers demandent
une intervention manuelle. Les sessions SSH ne reçoivent pas le navigateur local.
Les fenêtres shell autonomes conservent le précédent contrôleur Chrome séparé,
qui requiert une installation de Google Chrome.

Le build télécharge les SDK CEF épinglés et vérifie leur SHA-256 avant compilation
(`scripts/prepare-chromium.py`, Python 3.12+ et CMake 3.21+). Le manifeste versionné
est dans `Sources/ChromiumBrowser/Resources/manifest.json`. Les licences sont
embarquées. Les tests unitaires peuvent compiler un pont inactif sans télécharger
CEF ; `build-app.sh` refuse de distribuer ce pont inactif.

La signature Dev reste locale par défaut. Pour conserver une identité reconnue
par le trousseau au fil des recompilations, fournir une identité accessible avec
`MIMPLI_CODE_SIGN_IDENTITY`. Une recompilation ad-hoc peut demander une nouvelle
autorisation macOS pour la clé de chiffrement **Mimpli**, distincte du stockage
Chromium générique. Aucun mot de passe n'est récupéré par les scripts.

Parcours réel dans une copie jetable de Dev, via MCP, avec serveur loopback,
deux agents, contrôles croisés, popup liée, dialogue, téléchargement, persistance
chiffrée, restauration et arrêt des sous-processus. Son fichier de contrôle est
séparé ; les instances Dev et stable déjà ouvertes restent indépendantes :

```sh
python3 scripts/test-chromium-integration.py
python3 scripts/test-chromium-integration.py --arch x86_64
```

Le précédent contrôleur Chrome dispose aussi de son test réel avec un profil
jetable distinct :

```sh
TERMISH_BROWSER_INTEGRATION_TESTS=1 swift test -c release
```

L’onglet **Agents**, en bas de la barre latérale, regroupe les terminaux
des agents actifs dans le panneau principal. Cliquez dans un terminal pour
y répondre. **Open** revient à la session et sélectionne le panneau de
l’agent. **Hide** masque la carte
sans arrêter l’agent et **Show Hidden** réaffiche les cartes masquées.

Mimpli conserve les dossiers et les noms des sessions entre les lancements.
Les shells actifs gardent leur sortie en mémoire, même en arrière-plan.

### Explorateur de fichiers

Le menu **+ → File Explorer** ouvre une arborescence et un éditeur dans la session.
Les racines sont les dossiers actuels de ses terminaux, sans doublons, y compris
les terminaux des autres onglets. Pour SSH, les dossiers et fichiers sont lus
sur la machine distante ; aucun chemin distant n'est interprété sur le Mac.

- Clic simple : aperçu réutilisable, titre en italique. Double-clic ou première
  modification : onglet conservé. Les fichiers cachés sont visibles, les dossiers
  se déplient à la demande et l'arborescence s'actualise pendant son affichage.
- Édition native avec numéros de ligne, coloration simple, recherche `⌘F`,
  annulation/rétablissement et sauvegarde `⌘S`. Le bouton Split Editor et
  **Open to the Side** affichent un second éditeur. `⌘W` ferme le fichier actif.
- Le menu contextuel permet création, renommage, déplacement par glisser-déposer,
  mise à la corbeille, copie du chemin et, en local, ouverture externe/Finder.
- Images et PDF ont un aperçu ; les autres binaires restent non éditables.
  L'ouverture est limitée à 10 Mo. Les encodages UTF-8/UTF-16, BOM et fins de ligne
  existantes sont conservés. Une sauvegarde refuse d'écraser une version modifiée
  sur disque depuis l'ouverture.
- Les onglets conservés sont restaurés par session. Les modifications non
  enregistrées sont récupérables dans des fichiers privés `ExplorerRecovery`
  propres au canal ; elles ne sont pas stockées dans `workspace.json`.

L'éditeur ne comprend pas le moteur d'extensions, IntelliSense ou le débogueur de
VS Code. Le test SSH opt-in `FileExplorerSSHTests` crée et nettoie son propre
dossier distant, vérifie les chemins littéraux, les sauvegardes via stdin et le
dossier courant d'un terminal tmux.

### Reprise des terminaux locaux

Quitter l’application arrête les processus locaux et sauvegarde la disposition
des onglets et des panneaux, leurs proportions, le dossier courant de chaque
shell et l’identifiant de sa conversation active (**Codex**, **Claude Code** ou
**AGY**). Le dernier terminal sélectionné est rouvert au lancement ; les autres
sessions restent fermées. Dans une session restaurée, seul le panneau sélectionné
démarre. Cliquer dans un autre panneau ou sélectionner un autre onglet le rouvre
à la demande.

Codex est repris avec `codex resume <identifiant> --cd <dossier>`, Claude Code
avec `claude --resume <identifiant>` et AGY avec `agy --resume <identifiant>`,
sans envoyer de message ni changer les permissions. Un agent quitté
volontairement, une session vide sans historique enregistré ou une conversation
supprimée sur disque n’est pas reprise. L’identifiant est retrouvé uniquement
depuis le processus au premier plan du panneau (fichier rollout/verrou Codex,
fichier de session PID Claude avec transcription `.jsonl`, verrou de présence ou
base de conversation AGY), jamais en devinant la dernière conversation d’un
dossier. Les réglages et l’authentification sont ceux de la machine au moment de
la reprise. Aucun processus local n’est gardé par cette fonction après fermeture.
L’historique visuel du shell, ses variables temporaires, une saisie non envoyée
et une commande interrompue ne sont pas restaurés. Chaque agent reconstruit sa
propre conversation depuis son historique enregistré. Les sessions SSH conservent
leur fonctionnement avec tmux sur la machine distante.

L’onglet **Settings**, en bas de la barre latérale, ouvre **Shortcuts** et **Personalization** dans le panneau principal,
en sections homogènes : raccourcis par Sessions, Panes, Window et Agents ; Appearance, Terminal et Projects folder.
**Personalization → Appearance → Day / Night** change immédiatement l’interface
et conserve le choix après relance. L’ambiance **Trame** imprime toute la
fenêtre comme un ciel en sérigraphie : une grille de points et de croix, de
l’encre marine au crème. La nuit, ciel d’encre et nuages ardoise éclairés de
crème ; le jour, ciel ardoise sous des nuages crème. Un banc de nuages monte en
bas à droite et un autre pend en haut à droite. Le terminal flotte seul dans un
panneau à peine arrondi, papier crème le jour et encre la nuit ; la bande du haut
reste libre pour déplacer la fenêtre. Le décor est calculé au lancement, sans
image embarquée. Le thème de terminal **Mimpli** suit ce mode ;
les autres thèmes et les couleurs personnalisées restent disponibles.
Dans **Personalization → Terminal appearance**, choisir un thème ou
**Custom** pour régler le fond, le texte et la sélection. L’aperçu se met
à jour avant **Apply**, qui enregistre le style et l’applique aux terminaux ouverts.
Cliquer sur un raccourci, puis saisir une combinaison avec ⌘ et une lettre ou
un chiffre. Les changements prennent effet immédiatement.
**Agent 1** à **Agent 9** (⌘⌥1 à ⌘⌥9 par défaut) ouvrent les agents actifs
dans l’ordre de la barre latérale, puis des panneaux de chaque session, comme
dans l’onglet Agents. Les agents masqués restent accessibles. Ces raccourcis
sont personnalisables dans **Shortcuts**.
Une icône de branche repère les terminaux ouverts dans une copie isolée via
le petit **+** ; elle reste visible à côté de l’état de l’agent. Son survol
affiche la branche et le dossier de la copie.
Un petit logo **Codex** ou **Claude** apparaît à gauche du titre tant que l’agent
est ouvert, y compris lorsqu’il attend une réponse. Le nom est disponible au
survol. À sa sortie, son logo et son titre disparaissent : la session retrouve
son nom de terminal. Une session avec deux agents conserve le logo et le titre
de celui qui reste ouvert. Un nouveau shell ou une relance de Mimpli ne reprend
pas les titres et logos d’agents des processus précédents.
Dans **Personalization**, **Projects folder** définit la racine des nouveaux
projets et vaut `~/Projects` par défaut. Par exemple, avec `~/projets`, le
projet `Démo` ouvre ses shells dans `~/projets/Démo`.

## Nom et compatibilité

Mimpli est le nouveau nom de Termish. Les identifiants macOS restent
`com.agentdouble.termia` pour la stable et `com.agentdouble.termish.dev` pour
la Dev : projets, réglages et profil du navigateur sont conservés. Le thème
Mimpli garde sa clé enregistrée `termia`. Les dossiers distants et le serveur
tmux conservent leur nom technique `termish` pour retrouver les sessions
existantes. Les anciens lanceurs `termia-codex`, `termia-claude`,
`termish-codex` et `termish-claude` restent des alias des lanceurs Mimpli.
Les clés de provenance du bundle restent `TermishChannel` et `TermishCommit`.

### Password for Agents

Le navigateur embarqué propose un panneau natif via son bouton de clé. Le coffre
et ses autorisations restent dans le compagnon indépendant Password for Agents.
Voir [le connecteur natif](docs/PasswordForAgents.md) pour l’appairage, le contrat
versionné et les tests. Aucun dépôt ni code du coffre n’est requis pour compiler Mimpli.
