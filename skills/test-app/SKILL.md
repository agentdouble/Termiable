---
name: test-app
description: Tester Termiable (application macOS Swift/AppKit, ex-Mimpli) avant de valider une modification. Compilation, tests ciblés, suite complète en parallèle, rendus visuels, intégrations facultatives et précautions avec les instances ouvertes.
---

# Tester Termiable

Skill interne au dépôt. Ne pas l’ajouter à `skills/manifest.json` : `build-app.sh` copie tout le dossier `skills/`, mais l’app n’installe chez l’utilisateur que les skills listés.

## Prérequis

- macOS 13 ou plus, Xcode avec Swift 6. Lancer les commandes depuis la racine du dépôt.
- Aucun service local n’est requis. Les tests unitaires travaillent dans des dossiers temporaires.
- Windows et Linux ont leurs propres guides : `Windows/TESTING.md` et `Linux/TESTING.md`.

## Vérifications rapides

```bash
swift build --build-tests
```

Il n’y a pas de linter dans le dépôt : la compilation ne doit ajouter aucun avertissement.

## Tests unitaires

```bash
./scripts/test-parallel.py CTO ChatableTests   # classes dont le nom contient un filtre
./scripts/test-parallel.py                     # suite complète, environ une minute hors compilation
swift test --filter CTOWorkerLifecycleTests/testNomDuTest
```

Le script compile, répartit les tests en trois lots et garde un journal par lot. `--no-build` réutilise la dernière compilation. Il échoue aussi quand un lot s’arrête avant d’avoir exécuté tous ses tests.

## Rendu visuel

Pour un changement d’interface, produire les images puis les regarder, en clair et en sombre :

```bash
CTO_SNAPSHOT_DIR=/tmp/cto-snap swift test --filter CTOWorkerLifecycleTests
TERMISH_PREVIEW_DIR=/tmp/previews swift test --filter WindowPreviewTests
```

`TERMISH_SF_PREVIEW_DIR` fait de même pour `SoftwareFactoryHubTests`. Supprimer ces images avant le commit.

## Intégrations facultatives

Ces tests sont ignorés par défaut. Les lancer quand la zone concernée change :

| Zone | Commande |
| --- | --- |
| SSH réel | définir `TERMISH_TEST_SSH_HOST`, `TERMISH_TEST_SSH_USER`, `TERMISH_TEST_SSH_KEY`, puis `swift test --filter SSH` |
| Agent de session distante | `python3 scripts/remote-session/test_agent.py` |
| Chrome avec profil jetable | `TERMISH_BROWSER_INTEGRATION_TESTS=1 swift test --filter AgentBrowserCoreTests` |
| Chromium embarqué | `python3 scripts/test-chromium-integration.py` |
| Mots de passe | `python3 scripts/test-passwords-integration.py` |

Ne jamais inscrire d’hôte, de clé ou de jeton dans le dépôt.

## Application réelle

`./scripts/run-dev.sh` compile, remplace l’instance **Termiable Dev** et vérifie que le nouveau build tourne. Parcourir ensuite le flux modifié dans la fenêtre.

**Ne pas le lancer si la session en cours ou une session CTO tourne dans Termiable Dev** : la relance la couperait. Dans ce cas, le signaler et laisser Jeremy relancer. Ne jamais arrêter `/Applications/Termiable.app`, qui est la version stable.

## Avant un commit

- La compilation et la suite complète passent, à l’exception connue ci-dessous.
- Après un rebase qui apporte des commits, recompiler et relancer les tests de la zone.
- Une modification de `skills/mimpli` impose d’augmenter sa `revision` dans `skills/manifest.json`, sinon les copies installées ne sont pas mises à jour.
- Aucun journal, image ou processus de test ne reste.

## Pièges connus

- `TerminalCompatibilityTests.testRealAGYNegotiatesModernTerminalProtocolsAndHandlesKittyShiftTab` utilise le vrai CLI `agy` et échoue si celui-ci demande de faire confiance au dossier. Cet échec existait avant le 28 décembre 2026. Tout autre échec est à traiter.
- Les tests vocaux du CTO sont ignorés si l’environnement vocal local ou le modèle français d’Apple manque.
