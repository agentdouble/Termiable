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

Le décor Trame, comme Cumulus avant lui, n’alloue aucune image à la taille de la
fenêtre. Le ciel est une tuile de 256 × 256 points (256 Kio) répétée par des
`CAReplicatorLayer` ; le banc de nuages (960 × 240 points, environ 0,9 Mio) et le
voile du haut (640 × 120 points, environ 0,3 Mio) sont calculés une fois par mode,
partagés par tous les ciels et affichés pixel pour pixel (`magnificationFilter`
au plus proche), jamais redimensionnés. La vignette des panneaux vides est dessinée
en rectangles vectoriels à taille fixe. Une couleur motif (`NSColor(patternImage:)`)
en fond de calque était rasterisée sur toute la surface. Mesure de Cumulus sur le
Mac principal, Termish Dev fenêtre affichée et active (1 040 × 640, panneau vide,
aucun shell), `vmmap -summary` : avec la couleur motif, 57 à 59 Mio d’empreinte et
un pic de 224,6 Mio ; avec les réplicateurs, 29,8 Mio et un pic de 30,1 Mio, dont
4,3 Mio Core Animation. Une mesure prise avant l’affichage de la fenêtre
sous-estime ce coût.

Contrôle ponctuel du moteur inchangé : 32 historiques remplis de lignes courtes
occupent un pic RSS de 35,75 Mio dans le processus de benchmark. Ce chiffre
n’inclut ni AppKit, ni shells, ni agents externes.


## Audit et rework du 14 novembre 2026

La référence est `7f8c84b` sur `dev`. Le moteur VT, le rendu Core Text,
les limites d'historique et les protocoles restent identiques. Aucun framework,
runtime ou service permanent n'est ajouté.

### Sauvegarde des notifications d'agents

Les titres, identités et métadonnées d'une notification sont appliqués avant
une seule sauvegarde atomique et synchrone du document. Auparavant, une même
notification pouvait écrire séparément le titre, les métadonnées et la disposition.
La recherche de l'identité Codex dans les fichiers ouverts est effectuée pour
le panneau concerné ; le checkpoint ne la répète plus pour tous les panneaux.
Les sauvegardes de disposition et de fermeture gardent l'inspection complète.
Une réponse de titre arrivée après le début de fermeture est ignorée.

Le module `WorkspaceController+AgentMetadata` sépare ce traitement du contrôleur.
Le test `AgentCheckpointTests` vérifie la persistance immédiate, l'effacement
à la sortie, les sessions enregistrées, les archives et l'identifiant Codex d'un
panneau sauvegardé qui ne doit pas démarrer. Pour reproduire le scénario chargé :

```sh
MIMPLI_CHECKPOINT_BENCHMARK=1 swift test -c release --filter AgentCheckpointTests
```

Sur le Mac principal Apple Silicon, Swift 6.4.2, médianes de cinq passages
avant/après alternés, 1 001 sessions enregistrées, deux panneaux dont un
sauvegardé, 200 cycles de titre/sortie d'agent (399 notifications) :
**830,98 → 557,80 ms, soit −32,9 %**. Le test appelle les callbacks réels du
contrôleur avec des notifications Claude synthétiques et sauvegarde dans un
dossier temporaire. Ce scénario mesure le traitement et les écritures des
notifications, pas la latence de génération d'un agent ou le rendu d'une image.

### Taille du code hors moteur

Les modules d'interface, de navigateur, de CLI et d'installation des skills
utilisent `-Osize` en Release. `TerminalCore` et `TerminalSession` conservent
l'optimisation de débit standard de SwiftPM. Comparaison des exécutables
universels arm64/x86_64, après strip et signature ad hoc, même contenu hors
réglage de compilation (`266ee92`) :

| Exécutable | Avant, octets | Après, octets |
| --- | ---: | ---: |
| Mimpli | 3 601 392 | 3 470 800 |
| MimpliBrowser | 571 344 | 506 528 |
| MimpliControl | 541 984 | 509 952 |
| **Total** | **4 714 720** | **4 487 280** |

Soit **227 440 octets de code en moins (−4,8 %)**. Les ressources et fonctions
embarquées sont conservées. Cela ne représente pas une baisse mesurée de 4,8 %
de la RAM de l'app ou de ses agents.

### Mesures d'espaces rétablies

Le script `benchmark-workspace.sh` compile à nouveau les modèles de connexion,
de disposition, de reprise et d'archives ajoutés depuis sa création. La direction
d'un split et les métadonnées d'archive sont séparées des vues AppKit et des
opérations Darwin : l'ensemble des modèles utilisés par le benchmark compile
avec Foundation seule. Résultat de contrôle, 20 000 sessions enregistrées :
2,69 / 2,59 / 2,78 ms pour 1 / 100 / 1 000 espaces, checksum 199 990 000.
Ce rétablissement ne change pas l'algorithme d'indexation.


### Packaging et contrôles de conservation

Un test natif intercalé entre les étapes de l'ancien packaging a produit un
Mimpli ARM seul, alors que les helpers étaient encore universels. Les produits
SwiftPM des bundles sont désormais dans un cache séparé des tests. Un seul build
compile les produits ; chaque architecture des trois exécutables est contrôlée
avant et après leur copie, avant de remplacer le bundle précédent. Le contrôle
rejette aussi un binaire de test volontairement réduit à ARM. `run-dev.sh` a
produit et relancé un bundle ARM/Intel vérifié pendant des tests dans l'autre cache.

Le rework modulaire et la matrice des fonctions conservées sont documentés dans
[COMPATIBILITY.md](COMPATIBILITY.md). Les 160 tests ARM passent avec Chrome réel,
SSH réel et dix aperçus ; les dix PNG sont identiques octet par octet à la
référence. Les 160 cas Intel exécutés sous Rosetta comptent 156 réussites et
quatre contrôles optionnels ignorés. Le script `scripts/test-intel.sh` rend
cette exécution reproductible malgré le helper SwiftPM ARM seul de ce Xcode.


## Suite de l'audit : Chromium intégré — 14 novembre 2026

Le navigateur ajoute une dépendance importante sur disque : environ **594 Mio
alloués pour le bundle universel Dev** sur le Mac de développement. Ce chiffre
inclut CEF pour ARM et Intel et ses licences ; il ne décrit pas la consommation
RAM. Le terminal et l'interface restent natifs, sans migration vers Electron.
Les ressources communes CEF sont copiées une fois, avec les deux instantanés V8.

Le moteur n'est ni chargé ni démarré avant le premier onglet Chrome. Ce point
est vérifié dans le parcours réel par l'absence de helpers Chromium avant cet
usage. Les métadonnées des autres onglets sont restaurées sans créer leurs
pages. Les pages ouvertes restent actives pour les agents ; leurs renderers sont
fermés avec les onglets. Le moteur partagé reste initialisé jusqu'à la fermeture
de Mimpli, conformément au cycle de vie de CEF.

Le pompage CEF suit les demandes de travail et conserve le watchdog de 33 ms
requis par son exemple officiel lorsqu'il existe des pages. Aucun timer CEF
n'existe avant son démarrage. Les appels MCP ont une échéance, annulée dès leur
réponse ; les actions de propriétaires différents peuvent progresser en parallèle.

Les changements de titre mettent à jour le seul bouton concerné. Les changements
d'URL/titre sont regroupés dans un checkpoint de document par seconde ; création,
sélection, fermeture d'onglet et fermeture de l'app sauvegardent immédiatement.
La barre d'adresse et les métadonnées en mémoire restent actualisées sans attendre
ce checkpoint. Un site qui anime son titre ne reconstruit plus le panneau et
n'entraîne pas une écriture du document à chaque animation.

Avant l'arrêt, le magasin de cookies est explicitement vidé vers le disque
pendant que ses contextes sont encore vivants. Les vues CEF sont ensuite détruites
par le run loop AppKit, y compris lors d'un SIGTERM reçu sur la queue principale.
Le parcours rapide quitter/rouvrir prouve la conservation de cookies persistants
et de session, chiffrés dans SQLite, ainsi que l'absence de helpers restants.

Les coûts RAM/CPU d'une page dépendent du site et de son activité. Aucune baisse
de RAM avec un navigateur actif n'est déduite de l'audit du terminal seul. Les
connexions du précédent profil Chrome séparé sont conservées dans ce profil ;
elles ne sont pas importées dans CEF. Les mises à jour du moteur passent par le
manifeste épinglé et une nouvelle compilation vérifiée des deux architectures.


## Fluidité du CTO sur une longue conversation — 30 décembre 2026

Échantillonnage de l'app et reproduction sur une copie du transcript réel (847 messages, 110 workers,
2,4 Mio), en Release, fenêtre 1100×800 :

| Thread principal | Avant | Après |
| --- | ---: | ---: |
| Ouverture de la conversation | 2 916 ms | 51 ms |
| Lancement d'un worker | 3 671 ms | 21 ms |
| Envoi d'un message | 2 906 ms | 18 ms |
| Fin d'une réponse, blocage le plus long | 2 842 ms | 11 ms |
| Un worker en streaming, occupation | 65 % | 1 % |
| Nom de 12 projets sous `/home/…` | 124 ms | < 1 ms |

- Seule la fin de la conversation a des vues (60 messages, puis par pages en remontant) : toutes les lignes
  partagent un même moteur Auto Layout, dont le coût croît bien plus vite que leur nombre.
- Une carte de worker n'est refaite que si son worker change. Chaque activité d'un seul worker refaisait le
  Markdown du résumé de tous les autres.
- `StateFileWriter` encode et écrit transcripts, `cto.json` et historique hors du thread principal, dans l'ordre,
  en sautant les instantanés déjà remplacés. La fermeture de l'app attend la dernière écriture.
- Le nom d'un dossier distant ne passe plus par `URL(fileURLWithPath:)`, qui interroge l'automonteur de macOS
  pour `/home/…` (environ 6 ms par appel).
- Les vignettes sont décodées à leur taille d'affichage, en arrière-plan.

La réponse en streaming est rendue en entier à chaque passage ; l'intervalle s'allonge avec son coût.
Reproduire : voir « Intégrations facultatives » dans `skills/test-app/SKILL.md`.
