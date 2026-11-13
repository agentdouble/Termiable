# Performance du terminal

Le moteur reste indépendant de l’interface AppKit. Aucun historique, panneau,
protocole d’agent ou réglage n’est supprimé pour réduire la consommation.

## Reproduire les mesures

Sur le Mac principal, en dehors d’une compilation ou d’une autre charge importante :

```sh
./scripts/benchmark-terminal.sh
./scripts/benchmark-terminal.sh memory
./scripts/benchmark-terminal.sh short-memory
./scripts/benchmark-terminal.sh --measure-memory short-memory
swift test -c release
./scripts/benchmark-workspace.sh
```

Le script compile le moteur en Release dans un module séparé, comme dans l’app,
sans modifier le bundle ni ouvrir de shell. Les flux arrivent par blocs de
4 Kio. `--sequence` permet de mesurer l’ancienne voie générique `Data`.
`--measure-memory` applique `/usr/bin/time -l` au binaire du benchmark après
compilation ; le pic d’un compilateur ne mesure pas l’app.

## Optimisations du 12 novembre 2026

- Les lignes de l’écran forment un tampon circulaire. Un défilement complet
  change leur origine au lieu de décaler toutes les références de lignes.
  Les marges partielles, le défilement inverse et le redimensionnement gardent
  leur ordre logique.
- L’historique stocke une seule fois le remplissage vide à droite lorsqu’il
  représente au moins la moitié d’une ligne, avec un minimum de huit cellules.
  Texte, espaces explicites, largeur d’origine, caractères larges et tous les
  styles sont restitués à l’identique. Les lignes denses restent partagées.
  La limite d’historique reste de 2 000 lignes par défaut.
- Le flux PTY passe par un tampon contigu consommé immédiatement. Le moteur
  peut ainsi spécialiser cette lecture malgré la séparation des modules Swift.
  L’API acceptant une séquence d’octets reste disponible.

Comparaison avec `1c687eb`, Mac Apple Silicon, Swift 6.4.2, optimisation `-O`,
médianes de huit passages alternés pour le débit :

| Flux, grille 120×40 | Avant | Après | Évolution |
| --- | ---: | ---: | ---: |
| Logs ASCII, 12 Mio | 110,17 Mio/s | 145,50 Mio/s | +32 % |
| Interface ANSI, 10 Mio | 62,36 Mio/s | 74,53 Mio/s | +20 % |
| Unicode, 6 Mio | 34,67 Mio/s | 35,14 Mio/s | +1 % |

Pic RSS du **processus de benchmark**, comprenant 32 moteurs avec leur historique
plein, sans interface ni agents externes ; médianes de six passages alternés :

| Scénario | Avant | Après |
| --- | ---: | ---: |
| Lignes de 72 caractères, grille 100×35 | 177,86 Mio | 178,55 Mio |
| Lignes de 14 caractères, grille 120×40 | 211,88 Mio | 35,73 Mio (−83 %) |

Le gain mémoire dépend donc du contenu. La compression a un coût : sur les
32 moteurs du scénario à lignes courtes, le débit passe de 34,80 à 31,85 Mio/s.
Le parcours intégral de leurs historiques passe d’environ 6 à 21 ms, soit
environ 0,01 ms par écran de 40 lignes. Ces mesures ne représentent ni la
mémoire totale de l’application avec ses shells, ni la latence d’un agent réseau.

Vérification de conservation du comportement : 61 tests Debug et Release,
dont de vrais PTY et `vi` ; comparaison d’une trace déterministe de 65 536
opérations avec la version précédente (cellules, historique, curseur, styles,
dommages et réponses) ; quatre rendus Core Text identiques pixel par pixel
(texte, couleurs, sélection et historique).

Le build Dev universel a aussi été essayé avec un flux de 100 000 lignes,
retour au prompt, séparation en deux panneaux et saisie de texte coloré avec
accents et caractères larges. Le geste physique de molette n’a pas pu être
piloté (`noWindowsAvailable`) ; son comportement est couvert par les tests
AppKit et la comparaison du rendu d’historique.

Le binaire universel passe de 1 426 576 à 1 459 552 octets (+32 Kio).
Ces changements réduisent la mémoire et le travail du moteur, avec ce léger
coût de code supplémentaire ; ils n’ajoutent aucune dépendance.

## Index des sessions et montée en charge — 12 novembre 2026

L’index reconstruisait l’ordre des sessions en parcourant tous les projets et
terminaux pour chaque espace. Il regroupe maintenant leurs références une fois
par espace et réserve la capacité du dictionnaire de résultats. Le coût devient
linéaire dans le nombre d’espaces, de projets et de sessions. L’ordre visible et
le traitement des membres sans espace ou pointant vers un espace absent restent
identiques. Les groupes temporaires partagent les objets existants.

`scripts/benchmark-workspace.sh` mesure uniquement la reconstruction de cet index,
avec 10 000 projets contenant chacun une session et 10 000 terminaux autonomes.
Il ne crée ni vue AppKit ni shell. Comparaison contre `fc65607`, Swift 6.4.2,
Mac M5 Pro, compilation `-O` : médianes de trois passages alternés, chaque passage
contenant neuf reconstructions ; les contrôles d’ordre concordent.

| Espaces / 20 000 sessions enregistrées | Avant | Après |
| --- | ---: | ---: |
| 1 | 2,06 ms | 2,01 ms |
| 100 | 34,57 ms | 2,41 ms |
| 1 000 | 337,53 ms | 2,81 ms |

Le gain à 1 000 espaces est d’environ 120 fois pour cette opération. Il ne
représente pas le coût de l’affichage de 20 000 lignes ni celui de 20 000 shells.
Les sauvegardes JSON complètes et la reconstruction de la barre latérale restent
des opérations proportionnelles au document ; une volumétrie extrême doit être
mesurée sur les parcours complets avant de promettre leur fluidité.

Un test lance aussi 16 vrais PTY simultanément, chacun avec 2 000 lignes Unicode
colorées et un dossier distinct. Il contrôle la fin exacte de chaque sortie,
l’historique borné et la libération des sessions, sans réseau ni agent distant.
Voir [COMPATIBILITY.md](COMPATIBILITY.md) pour le périmètre des vérifications.

Le décor Soleil, comme Trame et Cumulus avant lui, n’alloue aucune image à la
taille de la fenêtre. Le papier brun est une couleur de calque sous une tuile de
grain de 256 × 256 points (256 Kio), répétée par des `CAReplicatorLayer`. Le
panneau reçoit son propre grain, plus discret, posé par-dessus le terminal :
Core Animation le compose sans redessiner le texte, et une mise à jour du
terminal ne coûte rien de plus. Deux tuiles au plus par mode, partagées par toutes
les vues. Le soleil des panneaux vides est un tracé vectoriel de taille fixe ; le
petit soleil d’un agent actif tourne par une animation Core Animation, sans timer
ni redessin. Une couleur motif (`NSColor(patternImage:)`) en fond de calque était
rasterisée sur toute la surface. Mesure de Cumulus sur le Mac principal, Termish
Dev fenêtre affichée et active (1 040 × 640, panneau vide, aucun shell),
`vmmap -summary` : avec la couleur motif, 57 à 59 Mio d’empreinte et un pic de
224,6 Mio ; avec les réplicateurs, 29,8 Mio et un pic de 30,1 Mio, dont 4,3 Mio
Core Animation. Une mesure prise avant l’affichage de la fenêtre sous-estime ce
coût.

Contrôle ponctuel du moteur inchangé : 32 historiques remplis de lignes courtes
occupent un pic RSS de 35,75 Mio dans le processus de benchmark. Ce chiffre
n’inclut ni AppKit, ni shells, ni agents externes.
