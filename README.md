# Termia

Terminal macOS écrit depuis zéro, sans dépendance tierce. Le moteur VT et la
session shell sont accessibles séparément de la fenêtre AppKit pour servir de
base à une future application agentique.

## Lancer

Avec Xcode et Swift 6, sur macOS 13 ou plus récent.

```sh
./scripts/build-app.sh
open dist/Termia.app
```

`./scripts/build-app.sh --universal` génère un bundle Apple Silicon et Intel.
Le bundle est signé localement avec une signature ad hoc.

Le défilement remonte dans l’historique.
Sélectionner le texte à la souris, puis utiliser ⌘C et ⌘V.

## Modules

- `TerminalCore` reçoit les octets du shell et expose la grille, le curseur, les
  lignes modifiées et les réponses VT. Le module Swift est indépendant de macOS.
- `TerminalSession` lance un shell de connexion, transmet les entrées et les
  sorties, et redimensionne le pseudo-terminal. Les appels POSIX sont isolés
  dans `TerminalPTY`.
- `Termia` dessine avec Core Text dans une vue AppKit, à la demande. L’historique est borné à 2 000 lignes par défaut.

La première version couvre les séquences ANSI usuelles, les couleurs
256 et RGB, l’écran alternatif et le collage encadré. La compatibilité VT
complète, les graphèmes complexes et la saisie IME restent à couvrir.

```sh
swift test
```

## Projets et sessions

Ajouter un dossier avec **Add Project** et saisir son chemin ou utiliser
**Browse…**. Cliquer ensuite sur le **+** du projet.
Nommer la session et ouvrir le shell. Le terminal démarre dans le dossier du
projet. On peut y lancer les commandes et les agents de son choix.

Chaque session garde son terminal quand on en sélectionne une autre. Le point
vert indique une session ouverte. Il change d’aspect lorsqu’une session en
arrière-plan reçoit une sortie. **Stop** ferme le shell. ⌘N crée une session et
⇧⌘N ouvre une fenêtre shell autonome.

Termia conserve les dossiers et les noms des sessions. Les processus et leur
sortie vivent jusqu’à la fermeture de Termia. **Open Shell** démarre un nouveau
shell dans une session inactive.
