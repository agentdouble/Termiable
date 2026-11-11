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

Le **+** en haut de la barre latérale propose **Add Project**, **Existing Folder…** et **New Space**.
Le **+** d’un espace ajoute un projet dans cet espace. Le menu contextuel
d’un projet permet de choisir **Move to Space** pour le déplacer dans
la barre latérale ou **Remove Project…** pour le retirer de Termia.
Le retrait ferme les terminaux du projet et conserve ses fichiers sur le disque.

Choisir **Add Project** et saisir un nom pour créer un dossier sous la racine
des projets. **Existing Folder…** rattache un dossier déjà présent. Coller son
chemin complet (ou un chemin commençant par `~/`) ou le choisir avec **Browse…**.
Le menu contextuel d’un espace permet aussi de rattacher un dossier à cet espace. Cliquer
ensuite sur le **+** du projet pour ouvrir directement un shell. Termia nomme
la session automatiquement. Le terminal démarre dans le dossier du
projet. On peut y lancer les commandes et les agents de son choix.

Chaque session garde son terminal quand on en sélectionne une autre.
Sélectionner une session inactive ouvre son
shell. Si le shell de la session affichée se ferme, Termia le relance dans le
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
attachée à la session pendant l’exécution de Termia.

Quand Codex transmet son état au terminal, une roue indique une réponse en
cours. Un **?** signale une réponse terminée, une question, une autorisation
ou une connexion attendue. Avec le format de titre par défaut de Codex, Termia reprend le nom
de conversation transmis et le garde dans la barre latérale.

Lancez `termia-codex` pour afficher aussi un titre quand Codex transmet
l’identifiant d’une conversation encore sans nom. Termia consulte alors
uniquement les métadonnées locales de cette conversation. Les options de
Codex, comme `resume --last`, restent disponibles.

Claude Code 2.1.295 et versions ultérieures transmettent directement leurs
états et leur titre avec la commande `claude`. Pour une version antérieure,
`termia-claude` charge les hooks d’activité pour cette invocation.
Les options comme `--name` et `--resume` restent disponibles.

L’onglet **Agents**, en bas de la barre latérale, regroupe les terminaux
des agents actifs dans le panneau principal. Cliquez dans un terminal pour
y répondre. **Open** revient à la session et sélectionne le panneau de
l’agent. **Hide** masque la carte
sans arrêter l’agent et **Show Hidden** réaffiche les cartes masquées.

Termia conserve les dossiers et les noms des sessions entre les lancements.
Les shells actifs gardent leur sortie en mémoire, même en arrière-plan.

L’onglet **Settings**, en bas de la barre latérale, ouvre **Shortcuts** et **Personalization** dans le panneau principal.
Dans **Personalization → Terminal appearance**, choisir un thème ou
**Custom** pour régler le fond, le texte et la sélection. L’aperçu se met
à jour avant **Apply**, qui enregistre le style et l’applique aux terminaux ouverts.
Cliquer sur un raccourci, puis saisir une combinaison avec ⌘ et une lettre ou
un chiffre. Les changements prennent effet immédiatement.
Dans **Personalization**, **Projects folder** définit la racine des nouveaux
projets et vaut `~/Projects` par défaut. Par exemple, avec `~/projets`, le
projet `Démo` ouvre ses shells dans `~/projets/Démo`.
