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
