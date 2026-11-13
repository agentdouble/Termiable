# Compatibilité et limites vérifiées

Mimpli est une application **macOS**, avec un moteur Swift indépendant de
l’interface. Aucun framework tiers ni runtime serveur n’est embarqué.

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
