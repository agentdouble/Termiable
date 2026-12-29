using Termiable.Core.Execution;
using Termiable.Core.Workspace;
using Xunit;

namespace Termiable.Core.Tests;

public sealed class ProjectFolderImporterTests : IDisposable
{
    private readonly string tempRoot = Path.Combine(Path.GetTempPath(), "termiable-import-tests-" + Guid.NewGuid().ToString("N"));

    public ProjectFolderImporterTests()
    {
        Directory.CreateDirectory(tempRoot);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(tempRoot))
                Directory.Delete(tempRoot, recursive: true);
        }
        catch
        {
            // Ignore cleanup race on Windows.
        }
    }

    [Fact]
    public void ScanSubdirectories_FiltersHiddenAndBuildFolders_AndSortsAlphabetically()
    {
        var parent = CreateSubdir("workspace");
        CreateSubdir("workspace/zeta");
        CreateSubdir("workspace/Alpha");
        CreateSubdir("workspace/beta");
        CreateSubdir("workspace/Alpha/nested-child");
        File.WriteAllText(Path.Combine(parent, "README.md"), "hello");

        foreach (var ignored in new[] { ".git", ".vscode", ".hidden", "node_modules", "NODE_MODULES", "bin", "obj", "dist", "build", "Build", "__pycache__", "target" })
            CreateSubdir(Path.Combine("workspace", ignored));

        var found = ProjectFolderImporter.ScanSubdirectories(parent);
        var names = found.Select(static p => Path.GetFileName(p)!).ToArray();

        Assert.Equal(["Alpha", "beta", "zeta"], names);
    }

    [Fact]
    public void ImportLocalSubfolders_AddsMultipleProjectsUncheckedByDefault()
    {
        var parent = CreateSubdir("multi");
        CreateSubdir("multi/charlie");
        CreateSubdir("multi/alpha");
        CreateSubdir("multi/bravo");

        var workspace = new WorkspaceState();
        var result = ProjectFolderImporter.ImportLocalSubfolders(workspace, parent);

        Assert.Equal(3, result.AddedProjects.Count);
        Assert.Equal(0, result.SkippedExistingCount);
        Assert.Equal(0, result.AutoEnabledCount);
        Assert.Equal(["alpha", "bravo", "charlie"], workspace.Projects.Select(p => p.Name).ToArray());
        Assert.Empty(workspace.Cto.EnabledProjectIds);
        Assert.Contains("3 projets ajoutés", ProjectFolderImporter.FormatSummary(result));
    }

    [Fact]
    public void ImportLocalSubfolders_SingleSubfolder_AutoEnablesProject()
    {
        var parent = CreateSubdir("single");
        CreateSubdir("single/only-one");
        CreateSubdir("single/.git");
        CreateSubdir("single/node_modules");

        var workspace = new WorkspaceState();
        var result = ProjectFolderImporter.ImportLocalSubfolders(workspace, parent);

        var project = Assert.Single(result.AddedProjects);
        Assert.Equal("only-one", project.Name);
        Assert.Equal(1, result.AutoEnabledCount);
        Assert.Contains(project.Id, workspace.Cto.EnabledProjectIds);
        Assert.Contains("ajouté et activé", ProjectFolderImporter.FormatSummary(result));
    }

    [Fact]
    public void ImportLocalSubfolders_SkipsDuplicatesWithoutOverwritingEnabledState()
    {
        var parent = CreateSubdir("dupes");
        var checkedDir = CreateSubdir("dupes/already-checked");
        var uncheckedDir = CreateSubdir("dupes/already-unchecked");
        CreateSubdir("dupes/brand-new");

        var checkedProject = new ProjectState
        {
            Name = "already-checked",
            Location = new ExecutionLocation(HostKind.Local, checkedDir + Path.DirectorySeparatorChar)
        };
        var uncheckedProject = new ProjectState
        {
            Name = "already-unchecked",
            Location = new ExecutionLocation(HostKind.Local, uncheckedDir)
        };

        var workspace = new WorkspaceState();
        workspace.Projects.Add(checkedProject);
        workspace.Projects.Add(uncheckedProject);
        workspace.Cto.EnabledProjectIds.Add(checkedProject.Id);

        var result = ProjectFolderImporter.ImportLocalSubfolders(workspace, parent);

        Assert.Equal(3, workspace.Projects.Count);
        var added = Assert.Single(result.AddedProjects);
        Assert.Equal("brand-new", added.Name);
        Assert.Equal(2, result.SkippedExistingCount);
        Assert.Equal(0, result.AutoEnabledCount);

        // Existing checked/unchecked states are preserved, and the new one stays unchecked.
        Assert.Contains(checkedProject.Id, workspace.Cto.EnabledProjectIds);
        Assert.DoesNotContain(uncheckedProject.Id, workspace.Cto.EnabledProjectIds);
        Assert.DoesNotContain(added.Id, workspace.Cto.EnabledProjectIds);
    }

    [Fact]
    public void ImportLocalSubfolders_EmptyOrIgnoredOnlyFolder_ReturnsEmptyResult()
    {
        var parent = CreateSubdir("empty");
        CreateSubdir("empty/.git");
        CreateSubdir("empty/dist");
        File.WriteAllText(Path.Combine(parent, "notes.txt"), "not a folder");

        var workspace = new WorkspaceState();
        var result = ProjectFolderImporter.ImportLocalSubfolders(workspace, parent);

        Assert.Empty(result.AddedProjects);
        Assert.Equal(0, result.DiscoveredCount);
        Assert.Empty(workspace.Projects);
        Assert.Equal("Aucun sous-dossier de projet trouvé dans ce dossier.", ProjectFolderImporter.FormatSummary(result));
    }

    [Fact]
    public void ImportLocalSubfolders_PersistsCleanlyThroughWorkspaceStore()
    {
        var parent = CreateSubdir("persist-parent");
        CreateSubdir("persist-parent/app-one");
        CreateSubdir("persist-parent/app-two");

        var storeDir = CreateSubdir("store");
        var store = new WorkspaceStore(storeDir);

        var workspace = new WorkspaceState();
        var result = ProjectFolderImporter.ImportLocalSubfolders(workspace, parent);
        Assert.Equal(2, result.AddedProjects.Count);

        // User checks only the second project before saving.
        var second = result.AddedProjects[1];
        workspace.Cto.EnabledProjectIds.Add(second.Id);
        store.Save(workspace);

        var reloaded = store.Load();
        Assert.Equal(2, reloaded.Projects.Count);
        Assert.Equal(["app-one", "app-two"], reloaded.Projects.Select(p => p.Name).ToArray());
        Assert.Equal([second.Id], reloaded.Cto.EnabledProjectIds);

        // Re-importing the same parent folder after reload adds nothing and preserves enabled state.
        var secondImport = ProjectFolderImporter.ImportLocalSubfolders(reloaded, parent);
        Assert.Empty(secondImport.AddedProjects);
        Assert.Equal(2, secondImport.SkippedExistingCount);
        Assert.Equal([second.Id], reloaded.Cto.EnabledProjectIds);
        Assert.Equal("Les 2 projets de ce dossier sont déjà dans la liste.", ProjectFolderImporter.FormatSummary(secondImport));
    }

    private string CreateSubdir(string relativePath)
    {
        var full = Path.Combine(tempRoot, relativePath);
        Directory.CreateDirectory(full);
        return full;
    }
}
