# Vérifier Mimpli sous Windows

Le même commit sert à la compilation et aux essais. Le script emballe le moteur
Swift, la fenêtre .NET et le CLI pour l’architecture de la machine qui compile.

## Windows 11 et WSL 2

Installer le SDK .NET 10 Desktop, Swift 6 et ses dépendances Visual Studio,
Git et le runtime WebView2. Préparer une distribution WSL 2 avec Python 3 et
Git pour les opérations sur les fichiers. OpenSSH côté Windows et tmux 3.3+
côté distant permettent les essais SSH. [Installer Swift sur Windows](https://www.swift.org/install/windows/) · [Runtime WebView2](https://learn.microsoft.com/en-us/microsoft-edge/webview2/concepts/distribution)

```powershell
wsl --list --verbose
.\scripts\build-windows.ps1 -DesktopSmoke -Distribution Ubuntu
```

Le parcours graphique ouvre une instance avec un profil sous le dossier
temporaire. Il utilise deux vrais panneaux ConPTY, une page HTTP locale, les
outils navigateur depuis les shells et un redémarrage de cette instance.
Il vérifie que l'autre panneau ne peut pas lire l'onglet, puis qu’un cookie
de session fictif est retrouvé avec la même page après fermeture. Le parcours
WSL vérifie la version de la distribution, `pwd`, `stty size` et l’édition
d’un fichier dans un chemin Linux contenant des espaces.

## Parcours interactifs

- Ouvrir un dépôt sous `/home` dans Ubuntu, lancer Codex et Claude, changer de
  dossier et redimensionner deux panneaux. Tester le clavier AZERTY, le collage
  multiligne, Ctrl+C et la molette dans un programme plein écran.
- Créer un worktree à partir du dernier commit, y modifier un fichier, fermer
  la session et retrouver la modification dans les archives. Vérifier que le
  nettoyage garde la branche.
- Quitter Mimpli avec une conversation Codex ouverte, puis retrouver son
  identifiant exact et son dossier. Fermer Codex volontairement et vérifier la
  prochaine réouverture. Préparer un second onglet pour contrôler le démarrage
  des panneaux à la demande.
- Diviser et réordonner les groupes Terminal, Chrome et File Explorer. Vérifier
  que la saisie du terminal garde le focus après l’ouverture d’une page par un
  agent. Tester popup, téléchargement, dialogue, capture et navigation arrière.
- Ouvrir, modifier et sauvegarder un fichier de chaque côté. Vérifier les
  encodages, une modification externe, la récupération après fermeture, la
  recherche, les aperçus et la corbeille.
- Sur une machine de test SSH, détacher puis rattacher deux panneaux. Découvrir
  la même session avec Mimpli sur un autre hôte et vérifier les identifiants et
  proportions avant de fermer les panneaux.
- Comparer l’apparence jour/nuit, les palettes, les raccourcis, la lisibilité à
  100 % et 150 % de mise à l’échelle et le profil Dev isolé.

## État de la validation

Les compilations .NET Windows x64 et ARM64 et les tests portables peuvent tourner
sur le Mac. Le script de build Windows complète le produit en compilant le DLL
Swift Windows sur la machine cible. Les parcours ConPTY, WSL 2, WebView2 et
l’exécution de l’interface nécessitent cette machine.

Les outils de navigation ont un transport local et un propriétaire par panneau.
Les opérations de compte Password for Agents dépendent d'un compagnon Windows
compatible avec le protocole d'admission du coffre. La version macOS du
compagnon authentifie ses clients avec Developer ID et le PID du socket Unix.
Voir [le contrat actuel](../docs/PasswordForAgents.md).
