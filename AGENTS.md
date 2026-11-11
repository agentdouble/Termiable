# Termia

- Sur le Mac principal, après chaque modification de Termia, exécuter les vérifications adaptées et construire le nouveau bundle avec `./scripts/build-app.sh --universal`.
- Une fois le build réussi, quitter l’instance précédente de Termia, puis ouvrir `dist/Termia.app` depuis le checkout utilisé pour le développement.
- Vérifier avant de terminer que le nouveau bundle tourne et que l’instance précédente est arrêtée. Laisser une seule instance à jour ouverte.
