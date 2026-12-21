# Vérifier Termiable sous Windows

Le même commit compile le moteur terminal Swift (`MimpliTerminalNative.dll`), le socle partagé `Termiable.Core`, l’application WPF Windows (`Mimpli.exe`, affichée sous le nom **Termiable** / **Termiable Dev**), le CLI local `Mimpli.Control.exe`, les scripts shell (`Shell/`) et le catalogue de skills embarqué (`Skills/`).

## Prérequis Windows 11 et WSL 2

Installer le SDK .NET 10 Desktop, Swift 6 avec ses composants Visual Studio C++, Git et le runtime Microsoft Edge WebView2. Préparer une distribution WSL 2 avec Python 3 et Git pour les opérations fichiers, Git Diff, Kanban distant et SoftwareFactory. Le client OpenSSH Windows et `tmux` 3.3+ côté serveur permettent les sessions SSH persistantes.
[Installer Swift sur Windows](https://www.swift.org/install/windows/) · [Runtime WebView2](https://learn.microsoft.com/en-us/microsoft-edge/webview2/concepts/distribution)

```powershell
wsl --list --verbose
.\scripts\build-windows.ps1 -DesktopSmoke -Distribution Ubuntu
```

## Vérification croisée depuis macOS

La compilation croisée complète (.NET 10 WPF `win-x64` / `win-arm64` + `Termiable.Core`) se vérifie directement depuis macOS :

```bash
dotnet build Windows/Mimpli.Windows/Mimpli.Windows.csproj -c Release -r win-x64
```

## Couverture de la suite automatique (`Mimpli.Smoke`)

Le parcours `-DesktopSmoke` démarre une instance isolée (`--data`) et valide de bout en bout :

- Les **21 outils de contrôle `mimpli_*`** via Named Pipe (`space_create`, `project_create`, `project_attach`, `session_create`, `terminal_split`, `terminal_read`, `terminal_send`, `chatable_open`, `kanban_create`, `kanban_update`, `kanban_list`, `kanban_delete`, `view`, `select`, `tab_move`, `remove`).
- Deux vrais panneaux **ConPTY** divisés héritant du répertoire courant et exécutant PowerShell + WSL 2.
- L’ouverture d’un onglet **Chatable** multi-agent (`AGY`, `Claude`, `Codex`) en vue divisée et sa persistance dans `workspace.json`.
- La création, la mise à jour avec réponse utilisateur et le filtrage de tickets sur le **Kanban à 7 colonnes** sous verrou fichier.
- La navigation entre les vues principales (`Projects`, `Kanban`, `SoftwareFactory`, `Settings`).
- Le navigateur **WebView2** intégré (`mimpli_browser` MCP) : ouverture d’onglet en arrière-plan sans voler le focus clavier du terminal, isolation stricte par panneau propriétaire, interception des dialogues JavaScript, capture PNG et restauration chiffrée DPAPI des cookies de session après redémarrage.

## Parcours interactifs à contrôler sur Windows 11

- **Design System Mistral & Thème `System` / `Day` / `Night`** : basculer le thème Windows sombre/clair en mode `System`, puis utiliser le bouton Soleil/Lune du rail gauche ; vérifier que la barre latérale, les onglets, les terminaux (Mode 2031), l’explorateur de fichiers, Git Diff, Chatable, Kanban et SoftwareFactory basculent immédiatement avec un contraste net.
- ** Architecture à 3 colonnes & Rail Machines (`48px`)** : basculer entre `Windows`, les distributions WSL détectées et les machines SSH dans le rail gauche ; replier la barre latérale (`Ctrl+Shift+B`) en vérifiant que le rail `48px` reste accessible ; contrôler les 3 anneaux circulaires de quota (`Codex`, `Claude`, `AGY`) et leurs popups de fenêtres de réinitialisation, ainsi que le panneau persistant **Agents** en bas de la colonne projets (tri par état / activité récente et navigation `Ctrl+1..9`).
- **Terminal & Protocoles avancés** : tester les polices italiques, soulignements (`Single`, `Double`, `Curly`, `Dotted`, `Dashed`), tracés vectoriels `U+2500..U+259F`, protocole clavier Kitty (`CSI u`), `modifyOtherKeys`, `Alt+Entrée` / `Alt+Retour arrière` / `Alt+Échap`, clavier AZERTY (`AltGr`), `OSC 52` (presse-papiers), `OSC 7503` (`cta` ouvrant Chatable), reprise automatique des conversations **Codex, Claude Code et AGY**, héritage du CWD lors d’un split, reconnexion automatique SSH après coupure/veille, et actions du menu contextuel (`Open in Explorer`, `Create Project from Folder`, y compris dans une fenêtre terminal détachée).
- **Les 5 types d’onglets de session (`+`)** :
  - **Terminal** : splits horizontaux/verticaux, glisser-déposer d’onglets entre groupes du dock.
  - **Chatable** : streaming `AGY` / `Claude` / `Codex`, sélecteurs dynamiques Modèle & Effort, collage d’image `Ctrl+V` depuis le presse-papiers, autocomplétion `@fichier` et `/commande`, rendu Markdown GFM (tableaux, blocs de code colorés avec bouton Copier), boutons de choix interactifs, historique et `Reprendre dans un terminal` (y compris exécution distante détachée sur SSH).
  - **Chrome (WebView2)** : bouton `🔑` Password for Agents, bannière d’approbation de redirection cross-origin, popups interceptées sans perte de focus terminal et fermeture automatique des onglets appartenant à un agent lorsque son panneau terminal est fermé.
  - **File Explorer** : coloration syntaxique nette sans double rendu, récupération automatique des brouillons non sauvegardés (`ExplorerRecovery`), aperçu PDF/images et `Reveal in Explorer`.
  - **Git Diff** : modes `Unified` et `Split` (défilement vertical synchronisé), filtres `All` / `Unstaged` / `Staged`, compteurs `+add / -del`, navigation entre hunks (`Alt+Haut` / `Alt+Bas`), recherche `Ctrl+F`, `Stage` / `Unstage` / `Discard` / corbeille sur Windows, WSL et SSH.
- **Kanban 7 colonnes & Dialogue Ticket à 2 onglets** : tester la colonne repliée `Idées refusées`, `Clear All` sur `Idées agent`, les couleurs de cartes par projet (`Couleur des cartes`), les puces PR/MR cliquables, le mode `Aperçu` / `Éditer` (`Ctrl+E`) et l’inspecteur live de logs SoftwareFactory (`Activité` `Lisible` / `Brut`) en local, WSL et SSH.
- **SoftwareFactory (5 onglets) & Projets archivés** : vérifier `Activité` (service, branche cible, Full-Auto, Auto-Merge, jobs, file de fusion), `QA & Bugs` (audits QA, rapports JSON, création/résolution de bugs), `Débloqueur` (préservation des modifications non enregistrées pendant le rafraîchissement auto), `Métriques` (graphiques vectoriels d’évolution des jetons par rôle `Par période` / `Cumulé` avec lecture au survol), `Réglages` (7 rôles IA × 4 fournisseurs `codex`/`claude`/`agy`/`agy2` + compteurs d’allocation + idéateur), ainsi que l’archivage et la restauration depuis **Archived Projects**.
