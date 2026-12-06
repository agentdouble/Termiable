# Termiable

- Développer sur `dev`. Après chaque modification, exécuter les vérifications adaptées, puis lancer `./scripts/run-dev.sh` sur le Mac principal. Cette commande compile, quitte l’ancienne instance Dev et vérifie que le nouveau build Dev tourne.
- Réserver `prod` à la version stable. Seul Jeremy décide quand promouvoir un commit vers `prod` et mettre à jour `/Applications/Termiable.app`. La commande d’installation est `./scripts/build-app.sh --prod --universal --install` depuis un checkout propre de `prod`.
- Laisser une seule instance **Termiable Dev** à jour ouverte. Les relances Dev visent uniquement son identifiant macOS et ses données.
