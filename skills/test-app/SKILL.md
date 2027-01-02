---
name: test-app
description: Tester Termiable (application macOS Swift/AppKit, ex-Mimpli) avant de valider une modification. Compilation, tests ciblés, suite complète en parallèle, rendus visuels, intégrations facultatives et précautions avec les instances ouvertes.
---

# Tester Termiable

Skill interne au dépôt. Ne pas l’ajouter à `skills/manifest.json` : `build-app.sh` copie tout le dossier `skills/`, mais l’app n’installe chez l’utilisateur que les skills listés.

## Prérequis

- macOS 13 ou plus, Xcode avec Swift 6. Lancer les commandes depuis la racine du dépôt.
- Compiler le navigateur requiert Python 3.12+ et CMake 3.21+ (`scripts/prepare-chromium.py`). Le `python3` d’Apple est trop ancien : mettre `/opt/homebrew/bin` en tête (`export PATH="/opt/homebrew/bin:$PATH"`). Le premier build télécharge le SDK CEF dans `~/Library/Caches/Mimpli/ChromiumSDK`.
- Depuis un terminal ou une session CTO de Termiable, retirer les variables qui visent l’instance ouverte, ainsi que `NO_COLOR` : `unset MIMPLI_CONTROL_CONFIG MIMPLI_CONTROL_HELPER MIMPLI_CTO_TAB_ID NO_COLOR`.
- Aucun service local n’est requis. Les tests unitaires travaillent dans des dossiers temporaires.
- Le socle partagé `Platform/Termiable.Core` se teste aussi sur Mac : `dotnet test Windows/Termiable.Core.Tests` (SDK .NET 10 dans `~/.dotnet`). Le lancer pour tout changement des prompts, outils ou formats communs aux trois systèmes.
- Windows et Linux ont leurs propres guides : `Windows/TESTING.md` et `Linux/TESTING.md`.

## Vérifications rapides

Sur un checkout neuf, préparer Chromium avant de compiler. Sans ce SDK, SwiftPM compile sans le moteur embarqué.

```bash
python3 scripts/prepare-chromium.py
swift build --build-tests
```

Il n’y a pas de linter dans le dépôt : la compilation ne doit ajouter aucun avertissement.

## Tests unitaires

```bash
./scripts/test-parallel.py CTO ChatableTests   # classes dont le nom contient un filtre
./scripts/test-parallel.py                     # suite complète, environ une minute hors compilation
swift test --filter CTOWorkerLifecycleTests/testNomDuTest
```

Le script compile, répartit les grandes cibles en lots, en exécute trois à la fois et garde un journal par lot. `--no-build` réutilise la dernière compilation. Il échoue aussi quand un lot s’arrête avant d’avoir exécuté tous ses tests.

Pour une cible entière, `swift test --filter TerminalCoreTests`. `swift test` seul reste la référence en cas de doute sur le découpage. Avec `--filter`, chaque bundle affiche son total : un dernier « Executed 0 tests » ne signifie pas que rien n’a tourné.

## Rendu visuel

Pour un changement d’interface, produire les images puis les regarder, en clair et en sombre :

```bash
out="$(mktemp -d)" && mkdir "$out/cto" "$out/window" "$out/tabs"
CTO_SNAPSHOT_DIR="$out/cto" swift test --filter 'CTOWorkerLifecycleTests|ChatTranscriptScrollTests'
TERMISH_PREVIEW_DIR="$out/window" swift test --filter 'WindowPreviewTests|GitDiffTests|FileExplorerTests'
TERMISH_TAB_PREVIEW_DIR="$out/tabs" swift test --filter TabClosingTests
```

Le dossier de sortie doit exister, sinon les tests échouent. Une vue sans rendu reçoit son propre test de capture, sur le modèle de `CTOWorkerLifecycleTests.testRenderSnapshots`. Supprimer `"$out"` après relecture et ne commiter aucune image.

Les captures ne couvrent ni le micro, ni la dictée, ni l’overlay vocal, ni l’accès à l’écran. Ces parcours se vérifient à la main dans Termiable Dev, avec les autorisations macOS (Microphone, Enregistrement de l’écran, Accessibilité). Signaler ce qui n’a pas été essayé.

## Intégrations facultatives

Ces tests sont ignorés par défaut. Les lancer quand la zone concernée change :

| Zone | Commande |
| --- | --- |
| SSH réel (POSIX) | définir `TERMISH_TEST_SSH_HOST` (et au besoin `TERMISH_TEST_SSH_USER`, `TERMISH_TEST_SSH_KEY`), puis `swift test --filter SSH` |
| SSH réel Windows (lecture seule) | définir `TERMISH_TEST_WINDOWS_SSH_HOST` (ex. `windows`), puis `swift test --filter RemoteSSHIntegrationTests/testLiveWindowsRemoteProbeFoldersAndInteractiveTerminalReadOnly` |
| Sessions distantes (`scripts/remote-session/`) | `python3 scripts/remote-session/test_agent.py` puis `python3 scripts/remote-session/test_rpc.py` (avec `tmux` installé, sinon un test est ignoré) |
| Chrome avec profil jetable | `TERMISH_BROWSER_INTEGRATION_TESTS=1 TERMISH_BROWSER_TEST_HEADLESS=1 swift test --filter AgentBrowserCoreTests` (Chrome installé ; ne pas changer d’application pendant le test, qui contrôle le premier plan) |
| Chromium embarqué | `./scripts/build-app.sh --universal`, puis `python3 scripts/test-chromium-integration.py` (ouvre une app jetable à l’écran) |
| Mots de passe | `python3 scripts/test-passwords-integration.py --pfa <dépôt PFA>`, après compilation des fixtures debug des deux dépôts |
| Reprise des agents | `MIMPLI_CHECKPOINT_BENCHMARK=1 swift test -c release --filter AgentCheckpointTests` |
| Fluidité du CTO (longue conversation, mesures) | `CTO_PERF=1 swift test -c release -Xswiftc -enable-testing --scratch-path .build/perf --filter CTOPerformanceTests` ; `CTO_PERF_TRANSCRIPT=<copie d’un transcript>` pour des données réelles |
| Débit du moteur VT | `./scripts/benchmark-terminal.sh` (voir `PERFORMANCE.md`) |
| Intel, avant une promotion | `./scripts/test-intel.sh` (Rosetta) |

Ne jamais inscrire d’hôte, de clé ou de jeton dans le dépôt.

## Application réelle

`./scripts/build-app.sh` compile le bundle `dist/Termiable Dev.app` pour l’architecture du Mac, sans le lancer ; `--universal` ajoute l’autre architecture. Dans le checkout principal, ce bundle est celui de l’instance Dev ouverte et il est remplacé. Un worktree a son propre `dist/`.

`./scripts/run-dev.sh` compile, remplace l’instance **Termiable Dev** et vérifie que le nouveau build tourne. Parcourir ensuite le flux modifié dans la fenêtre.

**Ne pas le lancer si la session en cours ou une session CTO tourne dans Termiable Dev** : la relance la couperait. Dans ce cas, le signaler et laisser Jeremy relancer. Ne jamais arrêter `/Applications/Termiable.app`, qui est la version stable.

## Matrice des fonctionnalités

État de couverture des parcours clés sur macOS :

| Fonctionnalité | Couverture | Tests automatiques | Contrôle manuel / limites |
| --- | --- | --- | --- |
| Machines distantes : ajout, modification, validation, doublons, test, compatibilité Windows OpenSSH (PowerShell) et annulation | Automatique + manuel | `ConnectionsSettingsTests`, `WindowsRemoteSSHTests`, `SSHConnectionTests`, `RemoteConnectionLifecycleTests`, `SubprocessRunnerTests` | Connexion SSH réelle opt-in (`TERMISH_TEST_SSH_HOST`, `TERMISH_TEST_WINDOWS_SSH_HOST`) ; ne jamais modifier l’hôte distant ou `~/.ssh` de l’utilisateur |
| Machines distantes : suppression (rail, Réglages → Connexions, éditeur), hors ligne, nettoyage complet et détachement sans interrompre le travail distant | Automatique | `RemoteConnectionLifecycleTests`, `ConnectionsSettingsTests` | Vérifie la confirmation, le rollback sur échec disque, l’absence d’orphelins et la préservation des fichiers distants/SSH |
| Machines distantes : erreurs SSH (clé d’hôte modifiée/inconnue, auth refusée, hôte injoignable) et reconnexion | Automatique + manuel | `ConnectionsSettingsTests`, `RemoteReconnectTests`, `RemoteSSHIntegrationTests` (opt-in) | Classification et `StrictHostKeyChecking=yes` vérifiés par doublures ; mise en veille réelle macOS à confirmer à la main |
| Machines : distinction Ce Mac / distantes (rail, en-tête, sections CTO) et en-tête sans chevauchement, barre latérale ouverte ou repliée | Automatique + manuel | `MachinePresentationTests`, `WorkspaceWindowTests`, `WindowPreviewTests` (opt-in, scènes `remote` et `cto`) | Plein écran natif macOS à vérifier à la main |
| Espaces (création local/SSH, renommage, déplacement, retrait) | Automatique | `SSHMachineSpacesTests`, `WorkspaceDocumentTests`, `WorkspaceMoveTests`, `WorkspaceControlTests`, `RemoteConnectionLifecycleTests` | — |
| Projets (création rapide vierge, dossier existant, renommage, archivage/restauration, retrait local et SSH hors ligne) | Automatique | `QuickNewProjectTests`, `WorkspaceDocumentTests`, `ArchivedProjectsTests`, `WorkspaceControlTests`, `RemoteConnectionLifecycleTests`, `WorktreeArchiveControllerTests` | — |
| Sessions et terminaux (création, Nouveau terminal `⌘T`, suppression, splits, onglets et fermeture directe, reprise locale, titres/états d’agents, moteur VT/PTY) | Automatique | `TerminalCoreTests`, `TerminalModuleTests`, `TerminalSessionTests`, `LocalTerminalRestoreTests`, `SessionTabTests`, `SessionDockTests`, `TabClosingTests`, `NewTerminalCreationTests`, `TerminalSplitViewTests`, `SessionConversationTitleTests`, `AgentConversationResumeTests`, `RemoteConnectionLifecycleTests` | `testRealAGYNegotiates…KittyShiftTab` échoue si `agy` demande la confiance du dossier |
| Worktrees isolés et archives (création, archivage, vidage local/orphelin) | Automatique + manuel | `GitWorktreeTests`, `WorktreeArchiveTests`, `WorktreeArchiveControllerTests`, `RemoteConnectionLifecycleTests`, `WorktreeArchiveRemoteTests` (opt-in) | Nettoyage d’archive distante sur vrai hôte SSH opt-in |
| Vue CTO, persistance singleton, groupes de machines repliables, archivage/restauration/retrait de projets, actions RPC `cto_project_*` et cibles supplémentaires (activation, dossiers locaux/SSH, repli/dépli persisté, badge d’actifs, section Archivés, oubli, périmètre, reprise après redémarrage) | Automatique | `CTOViewTests`, `CTOScopeSidebarTests`, `CTOPersistenceTests`, `CTOProjectControlTests`, `MachinePresentationTests`, `RemoteConnectionLifecycleTests`, `WindowPreviewTests` (opt-in, scènes `cto`, `cto-collapsed` et `cto-archived`) | — |
| Workers CTO (lancement, envoi, arrêt, clôture, suppression, relance, grille dynamique, preuves cliquables liens/captures, vue Agents latérale) | Automatique | `CTOWorkerLifecycleTests`, `CTOWorkerTestArtifactsTests`, `CTOWorkerSettingsTests`, `CTOWorkerModelTests`, `CTOSidebarAgentsTests`, `ChatableCTOTests`, `CTOContextCompactionTests`, `RemoteConnectionLifecycleTests` | Exécution réelle d’un CLI agent distant opt-in |
| Jauge de contexte du CTO (en-tête `64k / 170k` : métrique et seuil effectif de la compaction, teintes > 75 % et > 90 %, état sans mesure, remise à zéro après compaction ou nouveau fil, menu « Compacter maintenant ») | Automatique + manuel | `CTOContextGaugeTests` (captures `cto-contexte-*` avec `CTO_SNAPSHOT_DIR`) ; `CtoContextGaugeTests` (.NET) | Fixer les modèles dans les tests de vue, sinon la fenêtre suit la configuration des CLI de la machine. En-têtes WPF et GTK à relire sur leurs OS. Codex par SSH n’a pas de rollout local : la mesure reste le cumul du fil |
| Rôle C-level du CTO (actions rapides et questions ciblées en direct ; pas d’exploration ni de plan technique avant de déléguer un développement ; contrat Objectif / Contraintes / Critères d’acceptation / Preuve) et mémoire stratégique par projet dans Obsidian (`cto_memory_read`, `cto_memory_update` : ajout, remplacement avec révision, préservation des notes, synchronisation `work-sync`) | Automatique | `CTOExecutivePromptTests`, `CTOStrategyMemoryTests`, `CTOStrategyControlTests` ; `CtoStrategyMemoryTests` (.NET) | Un vault temporaire est toujours injecté : `WorkspaceController.ctoStrategyMemory` reste `nil` hors de l’app réelle, ne jamais utiliser `CTOStrategyMemory.shared` dans un test. Le respect du contrat par le modèle se juge dans une vraie conversation |
| Mode Kanban du CTO : réglage persistant, marque de la pilule, prompt par tickets (4 niveaux, contrat), outils `cto_kanban_*` vers Factory Studio, application fermée, suivi des tickets et réveil du CTO | Automatique + manuel | `CTOKanbanPromptTests`, `CTOKanbanBridgeTests`, `CTOKanbanModeTests` (captures `cto-kanban-*` avec `CTO_SNAPSHOT_DIR`), `CTOKanbanContractTests` (opt-in) ; `CtoKanbanTests` (.NET) | Les tests utilisent `FactoryStudioStub`, sur un port éphémère : `WorkspaceController.ctoFactoryStudio` reste `nil` hors de l’app réelle. Ne jamais créer de ticket d’essai dans le vrai Factory Studio, où une station lancerait un agent. Après un changement du client ou du contrat, lancer `CTOKanbanContractTests` contre un `FactoryCore` isolé : un petit hôte avec `PersistenceStore(baseDirectory:)` temporaire, `seedIfMissing: false`, une station `.shell` nommée « Dev simple » (colonne `todo`, niveau `simple`, succès vers `merge`) et `startServices(preferredPort: 0)`, puis `CTO_KANBAN_CONTRACT_URL` et `CTO_KANBAN_CONTRACT_PROJECT`. Le serveur ne lit que les corps avec `Content-Length`. Le respect du mode par le modèle se juge dans une vraie conversation |
| Mode vocal CTO et mode Goal (micro, dictée, annulation Échap / délai de grâce, raccourci global Goal, `/goal`, VAD/barge-in, anti-boucle transcription, overlay flottant, voix) | Automatique + manuel | `CTOVoiceAudioCaptureTests`, `CTOVoiceTranscriptSanitizerTests`, `CTODictationRouterTests`, `CTOPushToTalkGestureTests`, `CTOSpeechFloorTests`, `CTOGoalModeTests`, `CTOVoiceCancelTests`, `ChatableCTOTests`, `~/.local/share/termish/voice-venv/bin/python -m unittest scripts/voice/test_cto_voice_daemon.py` | Micro réel, raccourcis globaux macOS, audio haut-parleurs, annulation d’écho VPIO, transparence overlay et autorisations macOS nécessitent un contrôle manuel |
| CTO à distance (app iOS) : état, envoi de texte et d’images, arrêt, projets, synthèse vocale (`mimpli_cto_tts` M4A/AAC avec la voix du Mac) et filtrage des marqueurs internes Goal | Automatique | `CTORemoteControlTests`, `ControlProtocolTests`, `ControlCLITests` | Le bridge SSH et l’interface mobile sont testés dans le dépôt `mimpli-app` |
| Conversation CTO et Chatable : stabilité du défilement (streaming, sorties d’outils, workers, fin de tour, redimensionnement), position conservée quand l’utilisateur remonte, rendu clair/sombre | Automatique + manuel | `ChatTranscriptScrollTests` (captures `conversation-*` avec `CTO_SNAPSHOT_DIR`) | Inertie du trackpad à vérifier à la main. `NSTextView` fait défiler son parent dès que sa taille change : `KanbanMarkdownTextView` neutralise ce comportement, ne pas le retirer |
| Fluidité avec une longue conversation : fenêtre de messages affichés, retour des anciens messages au défilement, cartes de workers, vignettes, écriture des fichiers d’état en arrière-plan | Automatique + manuel | `CTOPerformanceTests`, `StateFileWriterTests`, `CTOPersistenceTests` | Inertie du trackpad pendant l’arrivée des anciens messages à vérifier à la main. `saveLater` écrit en arrière-plan : lire un fichier d’état par son store, jamais directement, sauf après `StateFileWriter.shared.flush()` |
| Chatable (onglets directs, pièces jointes, file d’attente, historique, agents AGY/Claude/Codex/OpenCode/Pi) | Automatique + manuel | `ChatableTests`, `ChatableModuleTests`, `OpenCodeAndPiAgentTests` | L’action UI « Effacer l’historique de ce dossier » n’a pas encore de test UI dédié |
| Listes de modèles : alias et identifiants exacts Claude (cache `~/.claude/cache/model-catalog`), efforts par modèle, identifiant saisi à la main | Automatique + manuel | `ClaudeModelCatalogTests` (Swift et .NET) | Après une mise à jour de la CLI `claude`, vérifier dans Termiable Dev que le menu suit le catalogue, et essayer un lancement avec `claude -p --model <id> --effort <niveau>` |
| Explorateur de fichiers et Git Diff (création, renommage, corbeille, édition, diff) | Automatique + manuel | `FileExplorerTests`, `GitDiffTests`, `CodeToolsModuleTests`, `FileExplorerSSHTests` (opt-in) | Opérations sur vrai serveur SSH opt-in |
| Navigateur intégré Chromium/CEF et navigateur agent | Automatique + manuel | `ChromiumTabTests`, `BrowserModuleTests`, `AgentBrowserCoreTests` (opt-in), `scripts/test-chromium-integration.py` (opt-in) | Test intégration Chromium ouvre une fenêtre jetable et peut être sensible sur la persistance cookies |
| Password for Agents (courtier natif, suppression de compte, déconnexion) | Automatique + manuel | `NativePasswordsTests`, `scripts/test-passwords-integration.py` (opt-in) | Boutons SwiftUI `PasswordPanel` (`Supprimer le compte`, `Déconnecter Mimpli`) non couverts en test UI automatisé |
| Réglages (recherche, apparence, barre latérale, raccourcis et réinitialisation, dossier projets) | Automatique | `SettingsSearchTests`, `InterfaceAppearanceTests`, `TerminalAppearanceTests`, `ShortcutTests`, `RemoteConnectionLifecycleTests` | — |
| Pilotage CLI/MCP (`mimpli`) et skills embarqués | Automatique | `WorkspaceControlTests`, `MimpliControlCoreTests`, `SkillInstallerTests` | — |
| Quotas des agents et accès écran (Peekaboo / Computer Use) | Automatique + manuel | `AgentUsageTests`, `ClaudeUsageCredentialsTests`, `UsageCommandTests`, `CTOPeekabooBridgeTests`, `CTOComputerUseTests`, `ChatableCTOTests` | Autorisations macOS (Enregistrement d’écran, Accessibilité) et renouvellement OAuth réel à vérifier à la main |
| Fenêtre, rail, barre latérale, glisser-déposer et rendus clair/sombre | Automatique + manuel | `WorkspaceWindowTests`, `SidebarWidthTests`, `SidebarHoverTests`, `SidebarDisclosureTests`, `SidebarDraggingTests`, `SidebarAgentsPanelTests`, `CTOSidebarAgentsTests`, `SidebarCreateControlTests`, `TabClosingTests` (opt-in), `WindowPreviewTests` (opt-in) | Relecture visuelle humaine des PNG générés en clair et en sombre |
| Applications Windows et Linux | Non couvert (macOS) | — | Voir `Windows/TESTING.md` et `Linux/TESTING.md` sur leurs OS dédiés |

## Avant un commit

- La compilation et la suite complète passent, à l’exception connue ci-dessous.
- Après un rebase qui apporte des commits, recompiler et relancer les tests de la zone.
- Une modification de `skills/mimpli` impose d’augmenter sa `revision` dans `skills/manifest.json`, sinon les copies installées ne sont pas mises à jour.
- Aucun journal, image ou processus de test ne reste.

## Pièges connus

- `TerminalCompatibilityTests.testRealAGYNegotiatesModernTerminalProtocolsAndHandlesKittyShiftTab` utilise le vrai CLI `agy` et échoue si celui-ci demande de faire confiance au dossier. Cet échec existait avant le 28 décembre 2026. Tout autre échec est à traiter.
- La suite écrit dans le presse-papiers du Mac.
- Le test Chromium embarqué peut échouer par intermittence sur la persistance des cookies. Son app jetable peut aussi réenregistrer le CLI `mimpli` des agents ; vérifier ensuite `mimpli` dans Termiable Dev.
- `scripts/benchmark-workspace.sh` cite d’anciens chemins sous `Sources/Termia/` et ne compile plus.
- Les tests vocaux du CTO sont ignorés si l’environnement vocal local ou le modèle français d’Apple manque.
