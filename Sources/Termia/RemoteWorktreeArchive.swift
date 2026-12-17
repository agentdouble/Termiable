import Foundation

enum RemoteWorktreeArchive {
    static func inspect(_ entry: ArchivedWorktree, destination: String, references: [ArchiveReference],
                        connection: SSHConnection, move: Bool) throws -> WorktreeArchiveInfo {
        let data = try run(entry, destination: destination, references: references, connection: connection, action: move ? "archive" : "inspect")
        struct Snapshot: Decodable { let path: String; let bytes: Int64; let dirty: Bool; let removable: Bool }
        let result = try JSONDecoder().decode(Snapshot.self, from: data)
        return WorktreeArchiveInfo(entry: entry, path: result.path, bytes: result.bytes,
                                  hasChanges: result.dirty, canRemove: result.removable)
    }

    static func remove(_ entry: ArchivedWorktree, destination: String, references: [ArchiveReference], connection: SSHConnection) throws {
        _ = try run(entry, destination: destination, references: references, connection: connection, action: "remove")
    }

    private static func run(_ entry: ArchivedWorktree, destination: String, references: [ArchiveReference],
                            connection: SSHConnection, action: String) throws -> Data {
        let paths = references.filter { $0.connectionID == entry.connectionID }.map(\.path)
        let payload: [String: Any] = ["source": entry.workspace.rootPath, "destination": destination,
                                   "branch": entry.workspace.branch, "id": entry.id.uuidString,
                                   "references": paths, "action": action]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        return try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", script, json]), timeout: 120)
    }

    // Arguments are data, never shell source. Kept separate for local fixture verification.
    static let script = """
    import json, os, subprocess, sys, unicodedata
    p = json.loads(sys.argv[1])
    source, dest = p['source'], p['destination']
    def canonical(path): return unicodedata.normalize('NFC', os.path.realpath(os.path.expanduser(path)))
    root = canonical(os.path.expanduser('~/.local/share/termish/archives'))
    expected = os.path.join(root, p['id'], os.path.basename(source))
    def fail(message): raise SystemExit(message)
    def git(folder, *args):
        env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
        env['GIT_TERMINAL_PROMPT'] = '0'
        result = subprocess.run(['git', '-C', folder, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, text=True)
        if result.returncode: fail(result.stderr.strip() or 'Git could not process the worktree archive.')
        return result.stdout.rstrip('\\n')
    if canonical(dest) != canonical(expected):
        fail('The remote archive is outside Mimpli archives.')
    if canonical(source).startswith(root + os.sep): fail('Invalid source worktree.')
    if os.path.lexists(source) and os.path.lexists(dest): fail('Both the original and archive folders exist. They were kept for review.')
    for folder in (source, dest):
        if not os.path.lexists(folder): continue
        if os.path.islink(folder) or os.path.islink(os.path.join(folder, '.git')):
            fail('An archive cannot be a symbolic link.')
        if not os.path.isfile(os.path.join(folder, '.git')):
            fail('The archived folder is not a linked Git worktree.')
        if not os.path.samefile(git(folder, 'rev-parse', '--show-toplevel'), folder) or git(folder, 'branch', '--show-current') != p['branch']:
            fail('The folder no longer matches this Git worktree. It was kept.')
    for reference in p['references']:
        path = canonical(reference)
        if any(path == canonical(r) or path.startswith(canonical(r) + os.sep) for r in (source, dest)):
            fail('This worktree is still used by an open project or terminal.')
    if p['action'] == 'remove':
        if os.path.lexists(source): fail('The original worktree has not been moved to Archives. It was kept.')
        if os.path.lexists(dest): git(dest, 'worktree', 'remove', '--force', '--', dest)
        try: os.rmdir(os.path.dirname(dest))
        except OSError: pass
        print('{}')
        raise SystemExit(0)
    if not os.path.lexists(dest) and os.path.lexists(source):
        if p['action'] != 'archive': fail('Waiting to archive: ' + source)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        git(source, 'worktree', 'move', '--', source, dest)
    dirty, size = False, 0
    if os.path.isdir(dest):
        dirty = bool(git(dest, 'status', '--porcelain', '--untracked-files=normal'))
        for folder, dirs, files in os.walk(dest, followlinks=False):
            for name in files:
                item = os.lstat(os.path.join(folder, name))
                size += getattr(item, 'st_blocks', 0) * 512
    print(json.dumps({'path': dest, 'bytes': size, 'dirty': dirty, 'removable': True}))
    """
}
