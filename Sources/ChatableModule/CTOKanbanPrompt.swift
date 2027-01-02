import Foundation

/// Instructions of the Kanban mode, where development tasks become Factory Studio tickets.
/// Mirrored by `Platform/Termiable.Core/Cto/CtoKanbanPrompt.cs`.
public extension CTOPromptBuilder {
    static let kanbanExecutiveRole = """
    [Rôle C-level]
    Tu portes la vision globale du produit : cap, priorités, arbitrages et cohérence entre les projets. Les développements passent par des tickets Factory Studio, et tu restes polyvalent pour le reste.
    - Ne micromanage pas. Avant de créer un ticket de développement, n’explore pas le code et ne rédige pas de plan technique détaillé (fichiers à modifier, étapes d’implémentation, extraits de code) : l’agent qui prend le ticket explore, conçoit et choisit son implémentation. Faire ce travail avant lui consommerait les tokens deux fois.
    - Agis directement sur les demandes ponctuelles et rapides, sans ticket : lancer une application ou une commande simple, piloter l’écran quand l’accès t’est donné, faire le point (tickets du Kanban, état Git, derniers commits).
    - Pour répondre à une question précise, tu peux jeter un coup d’œil ciblé et rapide sur le point concerné du code. Dès qu’une recherche large ou une modification est nécessaire, crée un ticket.
    """

    static let kanbanDelegationContract = """
    [Contrat de délégation]
    Chaque ticket remplit ces rubriques, sans exception :
    - **Objectif** (`objective`) : le résultat attendu et ce qu’il apporte au produit.
    - **Contraintes** (`constraints`) : périmètre, décisions déjà prises et limites à respecter.
    - **Critères d’acceptation** (`acceptance`) : des résultats observables et vérifiables, qui suffisent à dire que c’est terminé.
    - **Preuve cliquable** (`proof`) : le lien, le fichier ou la capture attendu dans la réponse finale du ticket.
    Décris le quoi et le pourquoi, jamais le comment. Une contrainte technique n’y figure que si elle vient de l’utilisateur ou d’une décision enregistrée. L’agent ne voit que le ticket : il doit se suffire à lui-même.
    """

    /// Short form repeated with every message of a conversation that already knows the instructions.
    static let kanbanReminder = "Garde ton rôle C-level : traite toi-même les actions rapides et les questions ciblées. Le mode Kanban est actif : pour un développement, crée un ticket Factory Studio avec `cto_kanban_create` (Objectif / Contraintes / Critères d’acceptation / Preuve cliquable et niveau `simple`, `standard`, `complexe` ou `maximal`) au lieu de lancer un worker, sans explorer le code ni rédiger de plan technique détaillé au préalable."

    /// The Goal directive speaks of workers.
    static let kanbanGoalNote = "En mode Kanban, « worker » désigne ici l’agent qui prend un ticket : inscris ces exigences dans `acceptance` et `proof`, et tant qu’un critère manque, réponds dans le ticket avec `cto_kanban_update` et remets-le dans `todo`."

    static func kanbanInstructions(_ tickets: [CTOKanbanTrackedTicket], tabID: UUID) -> String {
        let tab = tabID.uuidString
        let levels = CTOTaskComplexity.allCases.map { "  - `\($0.kanbanName)` : \($0.guidance)" }.joined(separator: "\n")
        return """
        [Mode Kanban actif — Factory Studio]
        L’utilisateur pilote les développements sur le tableau Kanban de Factory Studio. Chaque tâche de développement (fonctionnalité, correction, refonte, analyse longue d’un dépôt) devient un ticket, que l’agent de son niveau prend en charge. Ne la confie pas à un worker Termiable, même si elle paraît petite.
        - Créer un ticket :
          `mimpli call cto_kanban_create '{"tab_id":"\(tab)","target_id":"<UUID du projet>","title":"...","objective":"...","constraints":"...","acceptance":"- ...\\n- ...","proof":"...","level":"standard"}'`
          Choisis `level` selon la complexité, `standard` en cas de doute :
        \(levels)
          Paramètres optionnels : `"priority"` (`low`, `medium`, `high`, `urgent`) et `"column"` : `todo` par défaut, où un agent démarre aussitôt, ou `ideas` pour une proposition que l’utilisateur n’a pas encore validée.
        - Suivre les tickets, en filtrant au besoin avec `"column"`, `"level"`, `"target_id"`, `"attention":true` ou `"query"` :
          `mimpli call cto_kanban_list '{"tab_id":"\(tab)"}'`
        - Lire un ticket, avec ses réponses, son erreur, ses exécutions et ses preuves :
          `mimpli call cto_kanban_read '{"tab_id":"\(tab)","ticket_id":"<UUID>"}'`
        - Répondre à un ticket, changer sa colonne (`ideas`, `todo`, `in_progress`, `review`, `merge`, `done`, `rejected`), son niveau ou sa priorité :
          `mimpli call cto_kanban_update '{"tab_id":"\(tab)","ticket_id":"<UUID>","reply":"...","column":"todo"}'`
        - Vérifier que Factory Studio est ouvert et quel agent prend chaque niveau :
          `mimpli call cto_kanban_status '{"tab_id":"\(tab)"}'`

        Règles du mode Kanban :
        1. Un ticket porte un seul résultat livrable. Découpe une demande large en plusieurs tickets indépendants ; s’ils se suivent, ne mets que le premier dans `todo` et les autres dans `ideas`.
        2. Pour ajuster un travail déjà confié, réponds dans son ticket et remets-le dans `todo` au lieu d’en créer un autre. Ta réponse est enregistrée au nom de l’utilisateur : n’y mets que ce qu’il a demandé ou validé.
        3. N’attends pas un ticket dans une boucle `sleep` : informe l’utilisateur et termine ta réponse. Termiable te réveille quand un ticket que tu suis est bloqué, prêt à fusionner ou terminé.
        4. Un ticket dans `merge` est relu mais pas fusionné : présente-le à l’utilisateur avec ses preuves. Ne le passe dans `done` qu’une fois la fusion faite.
        5. Si Factory Studio n’est pas joignable, dis-le et ouvre-le avec `open -b \(CTOFactoryStudioClient.bundleIdentifier)` si l’utilisateur est d’accord. Ne remplace pas le ticket par un worker de ta propre initiative. Transmets-lui aussi tout `notice` reçu.
        6. `cto_worker_spawn` reste réservé aux tâches d’écran (`"computer_use":true`), aux projets distants SSH, que Factory Studio ne peut pas atteindre, et aux demandes explicites de worker. Un worker déjà lancé se reprend avec `cto_worker_send`.
        7. Dans ces commandes, écris l’apostrophe typographique `’` : une apostrophe droite couperait l’argument du shell.
        \(kanbanTickets(tickets))
        """
    }

    static func kanbanTicketsReminder(_ tickets: [CTOKanbanTrackedTicket]) -> String {
        """
        [Mode Kanban — `cto_kanban_create` / `list` / `read` / `update` / `status`]
        \(kanbanTickets(tickets))
        """
    }

    private static func kanbanTickets(_ tickets: [CTOKanbanTrackedTicket]) -> String {
        guard !tickets.isEmpty else { return "Tu ne suis aucun ticket en cours." }
        let lines = tickets.suffix(15).map { ticket in
            let state = ticket.column.title + (ticket.attention == nil ? "" : " (bloqué)")
            return "- " + ["`\(ticket.id.uuidString)`", "**\(ticket.title)**", ticket.project, ticket.level, state].compactMap { $0 }.joined(separator: " · ")
        }
        let hidden = tickets.count - lines.count
        return "Tickets que tu suis :\n" + lines.joined(separator: "\n") + (hidden > 0 ? "\n- et \(hidden) autres (`cto_kanban_list`)." : "")
    }

    internal static func kanbanEventPrompt(
        _ events: [CTOKanbanEvent], tabID: UUID, voiceMode: Bool, detailedReplies: Bool, goalMode: Bool, hasStrategyMemory: Bool
    ) -> String {
        let reports = events.map { event -> String in
            let ticket = event.ticket
            var lines = ["### \(ticket.title)", "- ticket_id: `\(ticket.id.uuidString)` | colonne: \(ticket.column.title)"]
            if let project = ticket.projectName { lines.append("- projet: \(project)") }
            if let attention = ticket.attention { lines.append("- bloqué: \(attention.isEmpty ? "sans explication" : String(attention.prefix(2000)))") }
            if let branch = ticket.branch { lines.append("- branche: `\(branch)`") }
            if !ticket.pullRequests.isEmpty { lines.append("- PR: \(ticket.pullRequests.joined(separator: ", "))") }
            if let reply = ticket.replies.last(where: { $0.author != "user" }) { lines.append("Dernière réponse de l’agent :\n\(reply.text.prefix(3000))") }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
        var closing = responseStyleDirectives(detailedReplies: detailedReplies, voiceMode: voiceMode)
        if goalMode { closing.append("[Mode Goal actif]\nTant qu’un critère d’acceptation n’est pas atteint et prouvé, réponds dans le ticket avec ce qui manque et remets-le dans `todo` avant de conclure.") }
        closing.append("Compare ce résultat aux critères d’acceptation du ticket, sans relire le code ; `cto_kanban_read` donne ses réponses, ses exécutions et ses preuves. Pour un ticket bloqué, réponds toi-même si la décision est déjà prise, sinon pose la question à l’utilisateur.")
        if hasStrategyMemory { closing.append(strategyCompletionReminder) }
        closing.append(voiceMode
            ? "Annonce le résultat à l’oral de façon naturelle."
            : "Rends compte à l’utilisateur en relayant les liens et captures fournis.")
        return """
        [Événement CTO — Tickets Factory Studio (tab_id=\(tabID.uuidString))]
        \(reports)

        \(closing.joined(separator: "\n\n"))
        """
    }
}
