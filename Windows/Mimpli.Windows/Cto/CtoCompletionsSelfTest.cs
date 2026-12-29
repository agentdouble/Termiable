using Termiable.Core.Chatable;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Cto;

/// <summary>
/// The part of <c>--verify-cto-conversation</c> where workers finish: CTO is woken with their conclusion
/// and reports it, one answer at a time.
/// </summary>
internal static class CtoCompletionsSelfTest
{
    private const string Step = "Je commence par lire le projet.";
    private const string Conclusion = "Le menu s’ouvre maintenant au clavier.";

    internal static void Verify(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent)
    {
        VerifyReport(window, store, agent);
        VerifyWorkersWaitForTheAnswer(window, store, agent);
        VerifyFailedReport(window, store, agent);
    }

    /// <summary>Waits until CTO has reported one more worker than <paramref name="before"/>.</summary>
    internal static void UntilReported(WorkspaceStore store, int before) => CtoSelfTest.Until(
        () => Reports(store) > before && CtoSelfTest.Messages(store)[^1] is { Role: ChatableMessageRole.Assistant, Text.Length: > 0 },
        "CTO did not report the worker.");

    internal static int Reports(WorkspaceStore store) => CtoSelfTest.Said(store, ChatableMessageRole.System).Length;

    private static void VerifyReport(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent)
    {
        // Another page is shown: CTO hears about it all the same.
        window.SwitchView(WorkspaceViewKind.Settings);
        agent.WillAnswer(Step, Conclusion);
        _ = window.PreviewSpawnWorker("Répare le menu");
        agent.Prompt("Répare le menu");
        agent.WillAnswer("Le menu répond au clavier.");
        var prompt = agent.Prompt("[Événement CTO");
        if (!prompt.Contains(Conclusion, StringComparison.Ordinal) || prompt.Contains(Step, StringComparison.Ordinal))
            throw new InvalidOperationException($"CTO did not get the conclusion of the worker alone:\n{prompt}");
        if (prompt.Contains("[Mode Goal actif]", StringComparison.Ordinal))
            throw new InvalidOperationException("CTO was told about a goal nobody set.");

        window.SwitchView(WorkspaceViewKind.Cto);
        CtoSelfTest.Until(() => CtoSelfTest.Shows(window, "Synthèse du résultat…"), "The report does not say what CTO does.");
        CtoSelfTest.ExpectAnswer(window, "Le menu répond au clavier.");
        if (!CtoSelfTest.Shows(window, "↳ Essai (Codex) terminé"))
            throw new InvalidOperationException("The conversation does not say which worker finished.");
        if (CtoSelfTest.Answers(window).Any(static answer => answer.Contains(Conclusion, StringComparison.Ordinal)))
            throw new InvalidOperationException("The raw text of the worker is in the conversation.");
        if (CtoSelfTest.Messages(store)[^1].Text != "Le menu répond au clavier.")
            throw new InvalidOperationException("The report was not saved.");
    }

    private static void VerifyWorkersWaitForTheAnswer(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent)
    {
        var before = CtoSelfTest.Messages(store).Length;
        agent.WillAnswer("Rapport.");
        foreach (var task in new[] { "Première tâche", "Deuxième tâche" })
        {
            _ = window.PreviewSpawnWorker(task);
            agent.Prompt(task);
        }
        // Both finish while this one is being answered.
        agent.WillAnswer("Voici où nous en sommes.");
        CtoSelfTest.Submit(window, "Où en es-tu ?");
        agent.Prompt("Où en es-tu ?");
        agent.WillAnswer("Les deux tâches sont faites.");
        CtoSelfTest.ExpectAnswer(window, "Les deux tâches sont faites.");

        var said = CtoSelfTest.Messages(store)[before..].Select(static message => message.Text).ToArray();
        string[] expected = ["Où en es-tu ?", "Voici où nous en sommes.", "↳ 2 agents terminés : Essai, Essai", "Les deux tâches sont faites."];
        if (!said.SequenceEqual(expected))
            throw new InvalidOperationException($"The conversation went on with: {string.Join(" | ", said)}.");
    }

    private static void VerifyFailedReport(MainWindow window, WorkspaceStore store, CtoSelfTest.StandInAgent agent)
    {
        agent.WillAnswer(Step, Conclusion);
        _ = window.PreviewSpawnWorker("Encore le menu");
        agent.Prompt("Encore le menu");
        agent.WillFail("Limite atteinte.");
        CtoSelfTest.ExpectAnswer(window, $"**Essai**\n\n{Conclusion}");
        if (!CtoSelfTest.Shows(window, "Limite atteinte."))
            throw new InvalidOperationException("The conversation does not say why CTO did not answer.");
    }
}
