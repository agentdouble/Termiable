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
out="$(mktemp -d)" && mkdir "$out/cto" "$out/window" "$out/sf"
CTO_SNAPSHOT_DIR="$out/cto" swift test --filter CTOWorkerLifecycleTests
TERMISH_PREVIEW_DIR="$out/window" swift test --filter 'WindowPreviewTests|GitDiffTests|FileExplorerTests'
TERMISH_SF_PREVIEW_DIR="$out/sf" swift test --filter SoftwareFactoryHubTests
```

Le dossier de sortie doit exister, sinon les tests échouent. Une vue sans rendu reçoit son propre test de capture, sur le modèle de `CTOWorkerLifecycleTests.testRenderSnapshots`. Supprimer `"$out"` après relecture et ne commiter aucune image.

Les captures ne couvrent ni le micro, ni la dictée, ni l’overlay vocal, ni l’accès à l’écran. Ces parcours se vérifient à la main dans Termiable Dev, avec les autorisations macOS (Microphone, Enregistrement de l’écran, Accessibilité). Signaler ce qui n’a pas été essayé.

## Intégrations facultatives

Ces tests sont ignorés par défaut. Les lancer quand la zone concernée change :

| Zone | Commande |
| --- | --- |
| SSH réel | définir `TERMISH_TEST_SSH_HOST` (et au besoin `TERMISH_TEST_SSH_USER`, `TERMISH_TEST_SSH_KEY`), puis `swift test --filter SSH` |
| Sessions distantes (`scripts/remote-session/`) | `python3 scripts/remote-session/test_agent.py` puis `python3 scripts/remote-session/test_rpc.py` (avec `tmux` installé, sinon un test est ignoré) |
| Chrome avec profil jetable | `TERMISH_BROWSER_INTEGRATION_TESTS=1 TERMISH_BROWSER_TEST_HEADLESS=1 swift test --filter AgentBrowserCoreTests` (Chrome installé ; ne pas changer d’application pendant le test, qui contrôle le premier plan) |
| Chromium embarqué | `./scripts/build-app.sh --universal`, puis `python3 scripts/test-chromium-integration.py` (ouvre une app jetable à l’écran) |
| Mots de passe | `python3 scripts/test-passwords-integration.py --pfa <dépôt PFA>`, après compilation des fixtures debug des deux dépôts |
| Reprise des agents | `MIMPLI_CHECKPOINT_BENCHMARK=1 swift test -c release --filter AgentCheckpointTests` |
| Débit du moteur VT | `./scripts/benchmark-terminal.sh` (voir `PERFORMANCE.md`) |
| Intel, avant une promotion | `./scripts/test-intel.sh` (Rosetta) |

Ne jamais inscrire d’hôte, de clé ou de jeton dans le dépôt.

## Application réelle

`./scripts/build-app.sh` compile le bundle `dist/Termiable Dev.app` pour l’architecture du Mac, sans le lancer ; `--universal` ajoute l’autre architecture. Dans le checkout principal, ce bundle est celui de l’instance Dev ouverte et il est remplacé. Un worktree a son propre `dist/`.

`./scripts/run-dev.sh` compile, remplace l’instance **Termiable Dev** et vérifie que le nouveau build tourne. Parcourir ensuite le flux modifié dans la fenêtre.

**Ne pas le lancer si la session en cours ou une session CTO tourne dans Termiable Dev** : la relance la couperait. Dans ce cas, le signaler et laisser Jeremy relancer. Ne jamais arrêter `/Applications/Termiable.app`, qui est la version stable.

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
