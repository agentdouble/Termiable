import Darwin
import Foundation

/// Fetches Git status and unified diffs locally or over SSH without acquiring optional Git locks.
struct GitDiffService {
    let connection: SSHConnection?
    static let maxDiffBytes = 4 * 1024 * 1024

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func snapshot(directories: [String], remotePanes: [UUID] = [], preferredRoot: String? = nil, scope: GitDiffScope) throws -> GitDiffSnapshot {
        if connection != nil {
            return try remoteSnapshot(directories: directories, remotePanes: remotePanes, preferredRoot: preferredRoot, scope: scope)
        }
        return try localSnapshot(directories: directories, preferredRoot: preferredRoot, scope: scope)
    }

    func stage(path: String, in repoRoot: String) throws {
        if connection != nil {
            _ = try runRemote(action: "stage", repoRoot: repoRoot, extra: path)
            return
        }
        _ = try runGit(["add", "--", path], in: repoRoot, allowOptionalLocks: true)
    }

    func unstage(path: String, oldPath: String? = nil, hasHead: Bool, in repoRoot: String) throws {
        var paths = [path]
        if let oldPath, !oldPath.isEmpty, oldPath != path {
            paths.append(oldPath)
        }
        if connection != nil {
            let payload = try JSONSerialization.data(withJSONObject: [
                "paths": paths,
                "hasHead": hasHead,
            ])
            _ = try runRemote(action: "unstage", repoRoot: repoRoot, input: payload)
            return
        }
        if hasHead {
            _ = try runGit(["reset", "HEAD", "--"] + paths, in: repoRoot, allowOptionalLocks: true)
        } else {
            _ = try runGit(["rm", "--cached", "--"] + paths, in: repoRoot, allowOptionalLocks: true)
        }
    }

    private func localEntryExists(atPath path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    private func trashLocalItem(at url: URL) throws {
        guard localEntryExists(atPath: url.path) else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            // Broken symlinks can occasionally fail Finder trashItem; fall back to unlink.
            var st = stat()
            if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                try FileManager.default.removeItem(at: url)
            } else {
                throw error
            }
        }
    }

    func discard(file: GitDiffFile, scope: GitDiffScope, hasHead: Bool, in repoRoot: String) throws {
        if connection != nil {
            let payload = try JSONEncoder().encode([
                "path": file.path,
                "oldPath": file.oldPath ?? "",
                "status": file.status.rawValue,
                "scope": scope.rawValue,
                "hasHead": hasHead ? "1" : "0",
            ])
            _ = try runRemote(action: "discard", repoRoot: repoRoot, input: payload)
            return
        }
        let targetURL = URL(fileURLWithPath: repoRoot).appendingPathComponent(file.path)
        if file.status == .untracked {
            try trashLocalItem(at: targetURL)
            return
        }
        switch scope {
        case .staged:
            try unstage(path: file.path, oldPath: file.oldPath, hasHead: hasHead, in: repoRoot)
        case .unstaged:
            _ = try runGit(["checkout", "--", file.path], in: repoRoot, allowOptionalLocks: true)
        case .all:
            if let oldPath = file.oldPath, !oldPath.isEmpty, oldPath != file.path {
                try? unstage(path: file.path, oldPath: oldPath, hasHead: hasHead, in: repoRoot)
                let oldInHead = hasHead && (try? runGit(["cat-file", "-e", "HEAD:\(oldPath)"], in: repoRoot)) != nil
                if oldInHead {
                    _ = try runGit(["checkout", "HEAD", "--", oldPath], in: repoRoot, allowOptionalLocks: true)
                }
                let newInHead = hasHead && (try? runGit(["cat-file", "-e", "HEAD:\(file.path)"], in: repoRoot)) != nil
                if newInHead {
                    _ = try runGit(["checkout", "HEAD", "--", file.path], in: repoRoot, allowOptionalLocks: true)
                } else {
                    try trashLocalItem(at: targetURL)
                }
            } else {
                let existsInHead = hasHead && (try? runGit(["cat-file", "-e", "HEAD:\(file.path)"], in: repoRoot)) != nil
                if existsInHead {
                    _ = try runGit(["checkout", "HEAD", "--", file.path], in: repoRoot, allowOptionalLocks: true)
                } else {
                    try? unstage(path: file.path, hasHead: hasHead, in: repoRoot)
                    try trashLocalItem(at: targetURL)
                }
            }
        }
    }

    // MARK: - Local Git

    private func localSnapshot(directories: [String], preferredRoot: String?, scope: GitDiffScope) throws -> GitDiffSnapshot {
        let uniqueDirs = deduplicated(directories)
        var repos: [GitRepositoryOption] = []
        var seenRoots: Set<String> = []
        for directory in uniqueDirs {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let discovered = discoverLocalRepository(in: directory), seenRoots.insert(discovered.root).inserted else { continue }
            repos.append(discovered)
        }
        guard let active = repos.first(where: { $0.root == preferredRoot }) ?? repos.first else {
            return .notARepository(directories: uniqueDirs, scope: scope)
        }

        let headResult = try? runGit(["rev-parse", "--verify", "--quiet", "--short", "HEAD^{commit}"], in: active.root)
        let headShort = headResult?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasHead = headShort?.isEmpty == false

        let branch: String
        if let sym = try? runGit(["symbolic-ref", "--quiet", "--short", "HEAD"], in: active.root),
           !sym.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            branch = sym.text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let headShort, !headShort.isEmpty {
            branch = "HEAD @ \(headShort)"
        } else {
            branch = "HEAD"
        }

        var ahead = 0
        var behind = 0
        if hasHead, let counts = try? runGit(["rev-list", "--left-right", "--count", "@{upstream}...HEAD"], in: active.root) {
            let parts = counts.text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace)
            if parts.count == 2, let b = Int(parts[0]), let a = Int(parts[1]) {
                behind = b
                ahead = a
            }
        }

        let statusOutput = try runGit(["status", "--porcelain=v1", "-z", "-uall"], in: active.root)
        let entries = GitDiffParser.parseStatusPorcelainZ(statusOutput.data)
        let scopeCounts = GitDiffScopeCounts(
            all: entries.filter { $0.hasStagedChanges || $0.hasUnstagedChanges }.count,
            unstaged: entries.filter(\.hasUnstagedChanges).count,
            staged: entries.filter(\.hasStagedChanges).count
        )

        var diffArgs = ["-c", "core.quotepath=false", "diff", "--no-ext-diff", "--no-color", "-M"]
        var runDiff = true
        switch scope {
        case .staged:
            diffArgs.append("--cached")
        case .unstaged:
            break
        case .all:
            if hasHead {
                diffArgs.append("HEAD")
            } else if let emptyTree = try? runGit(["hash-object", "-t", "tree", "/dev/null"], in: active.root)
                .text.trimmingCharacters(in: .whitespacesAndNewlines), !emptyTree.isEmpty {
                diffArgs.append(emptyTree)
            } else {
                runDiff = false
            }
        }

        var files: [GitDiffFile] = []
        var truncated = false
        if runDiff {
            let diffOutput = try runGit(diffArgs, in: active.root, maxBytes: Self.maxDiffBytes)
            truncated = diffOutput.truncated
            files = GitDiffParser.parseUnifiedDiff(diffOutput.text, entries: entries, scope: scope)
        }

        var seenPaths = Set(files.map(\.path))
        if scope == .all || scope == .unstaged {
            for entry in entries where entry.isUntracked && !seenPaths.contains(entry.path) {
                seenPaths.insert(entry.path)
                files.append(readLocalUntracked(path: entry.path, in: active.root))
            }
        }

        // Include any status entries that match the scope even if git diff emitted no patch (e.g. unmerged/empty).
        for entry in entries where !seenPaths.contains(entry.path) {
            let matches: Bool
            switch scope {
            case .all: matches = entry.hasStagedChanges || entry.hasUnstagedChanges
            case .unstaged: matches = entry.hasUnstagedChanges
            case .staged: matches = entry.hasStagedChanges
            }
            guard matches else { continue }
            seenPaths.insert(entry.path)
            let status = entry.status(for: scope)
            let notice = status == .unmerged ? "File has unresolved merge conflicts." : "No textual diff available."
            files.append(GitDiffFile(
                path: entry.path,
                oldPath: entry.oldPath,
                status: status,
                hasStaged: entry.hasStagedChanges,
                hasUnstaged: entry.hasUnstagedChanges,
                isBinary: false,
                additions: 0,
                deletions: 0,
                hunks: [],
                rawDiff: "",
                notice: notice
            ))
        }

        files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        return GitDiffSnapshot(
            repositories: repos,
            repositoryRoot: active.root,
            gitDir: active.gitDir,
            branch: branch,
            headShort: hasHead ? headShort : nil,
            hasHead: hasHead,
            ahead: ahead,
            behind: behind,
            scope: scope,
            counts: scopeCounts,
            files: files,
            truncated: truncated,
            searchedDirectories: uniqueDirs
        )
    }

    private func discoverLocalRepository(in directory: String) -> GitRepositoryOption? {
        guard let result = try? runGit(["rev-parse", "--show-toplevel", "--git-dir"], in: directory) else { return nil }
        let lines = result.text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count >= 2 else { return nil }
        let root = lines[0]
        let rawGitDir = lines[1]
        let gitDir = rawGitDir.hasPrefix("/")
            ? URL(fileURLWithPath: rawGitDir).standardizedFileURL.path
            : URL(fileURLWithPath: directory).appendingPathComponent(rawGitDir).standardizedFileURL.path
        let name = URL(fileURLWithPath: root).lastPathComponent
        return GitRepositoryOption(root: root, gitDir: gitDir, name: name)
    }

    private func readLocalUntracked(path: String, in repoRoot: String) -> GitDiffFile {
        let url = URL(fileURLWithPath: repoRoot).appendingPathComponent(path)
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let type = attributes[.type] as? FileAttributeType, type == .typeSymbolicLink {
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? ""
                return GitDiffParser.makeUntrackedFileDiff(path: path, data: Data(target.utf8))
            }
            if let size = attributes[.size] as? NSNumber, size.int64Value > Int64(GitDiffParser.maxUntrackedFileBytes) {
                return GitDiffParser.makeUntrackedFileDiff(path: path, data: nil, fileSize: size.int64Value)
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: GitDiffParser.maxUntrackedFileBytes + 1) ?? Data()
            if data.count > GitDiffParser.maxUntrackedFileBytes {
                return GitDiffParser.makeUntrackedFileDiff(path: path, data: nil, fileSize: Int64(data.count))
            }
            return GitDiffParser.makeUntrackedFileDiff(path: path, data: data)
        } catch {
            return GitDiffParser.makeUntrackedFileDiff(path: path, data: nil)
        }
    }

    static let defaultGitTimeout: TimeInterval = 30

    struct GitOutput {
        let data: Data
        let truncated: Bool
        var text: String { String(decoding: data, as: UTF8.self) }
    }

    func runGit(
        _ arguments: [String],
        in directory: String,
        maxBytes: Int = 8 * 1024 * 1024,
        allowOptionalLocks: Bool = false,
        executableURL: URL = SubprocessRunner.gitExecutable(),
        timeout: TimeInterval = Self.defaultGitTimeout,
        killGracePeriod: TimeInterval = SubprocessRunner.defaultKillGracePeriod,
        maxErrorBytes: Int = SubprocessRunner.defaultMaxStderrBytes
    ) throws -> GitOutput {
        let environment = SubprocessRunner.sanitizedGitEnvironment(allowOptionalLocks: allowOptionalLocks)
        let result: SubprocessRunner.Result
        do {
            result = try SubprocessRunner.run(
                executableURL: executableURL,
                arguments: ["-C", directory] + arguments,
                environment: environment,
                timeout: timeout,
                killGracePeriod: killGracePeriod,
                maxStdoutBytes: maxBytes,
                maxStderrBytes: maxErrorBytes,
                stdoutOverflow: .truncate,
                stderrOverflow: .truncate
            )
        } catch let error as SubprocessRunner.Failure {
            switch error {
            case .timedOut:
                throw Failure(message: "Git command timed out.")
            case .outputExceededLimit:
                throw Failure(message: "Git command output exceeded the size limit.")
            case let .launchFailed(message):
                throw Failure(message: message.isEmpty ? "Git command failed to launch." : message)
            }
        }

        if !result.stdoutTruncated && result.terminationStatus != 0 {
            let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message: message.isEmpty ? "Git command failed (\(result.terminationStatus))." : message)
        }
        return GitOutput(data: result.stdout, truncated: result.stdoutTruncated)
    }

    private func deduplicated(_ paths: [String]) -> [String] {
        var unique: [String] = []
        for path in paths where !path.isEmpty && !unique.contains(path) {
            unique.append(path)
        }
        return unique
    }

    // MARK: - Remote SSH Git

    private struct RemotePayload: Decodable {
        struct Repo: Decodable { let root: String; let gitDir: String; let name: String }
        struct Untracked: Decodable {
            let path: String
            let base64: String?
            let size: Int64?
        }
        let searched: [String]
        let repositories: [Repo]
        let activeRoot: String?
        let activeGitDir: String?
        let branch: String
        let headShort: String?
        let hasHead: Bool
        let ahead: Int
        let behind: Int
        let statusBase64: String
        let diff: String
        let truncated: Bool
        let untracked: [Untracked]
    }

    private func remoteSnapshot(directories: [String], remotePanes: [UUID], preferredRoot: String?, scope: GitDiffScope) throws -> GitDiffSnapshot {
        let request: [String: Any] = [
            "directories": deduplicated(directories),
            "panes": remotePanes.map { $0.uuidString.lowercased() },
            "preferredRoot": preferredRoot ?? "",
            "scope": scope.rawValue,
            "maxDiffBytes": Self.maxDiffBytes,
            "maxUntrackedBytes": GitDiffParser.maxUntrackedFileBytes,
        ]
        let input = try JSONSerialization.data(withJSONObject: request)
        let data = try runRemote(action: "snapshot", repoRoot: "", input: input)
        let payload = try JSONDecoder().decode(RemotePayload.self, from: data)
        guard let root = payload.activeRoot else {
            return .notARepository(directories: payload.searched, scope: scope)
        }
        let statusData = Data(base64Encoded: payload.statusBase64) ?? Data()
        let entries = GitDiffParser.parseStatusPorcelainZ(statusData)
        let scopeCounts = GitDiffScopeCounts(
            all: entries.filter { $0.hasStagedChanges || $0.hasUnstagedChanges }.count,
            unstaged: entries.filter(\.hasUnstagedChanges).count,
            staged: entries.filter(\.hasStagedChanges).count
        )
        var files = GitDiffParser.parseUnifiedDiff(payload.diff, entries: entries, scope: scope)
        var seenPaths = Set(files.map(\.path))
        if scope == .all || scope == .unstaged {
            for item in payload.untracked where !seenPaths.contains(item.path) {
                seenPaths.insert(item.path)
                let decoded = item.base64.flatMap { Data(base64Encoded: $0) }
                files.append(GitDiffParser.makeUntrackedFileDiff(path: item.path, data: decoded, fileSize: item.size))
            }
        }
        for entry in entries where !seenPaths.contains(entry.path) {
            let matches: Bool
            switch scope {
            case .all: matches = entry.hasStagedChanges || entry.hasUnstagedChanges
            case .unstaged: matches = entry.hasUnstagedChanges
            case .staged: matches = entry.hasStagedChanges
            }
            guard matches else { continue }
            seenPaths.insert(entry.path)
            files.append(GitDiffFile(
                path: entry.path,
                oldPath: entry.oldPath,
                status: entry.status(for: scope),
                hasStaged: entry.hasStagedChanges,
                hasUnstaged: entry.hasUnstagedChanges,
                isBinary: false,
                additions: 0,
                deletions: 0,
                hunks: [],
                rawDiff: "",
                notice: entry.isUnmerged ? "File has unresolved merge conflicts." : "No textual diff available."
            ))
        }
        files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return GitDiffSnapshot(
            repositories: payload.repositories.map { GitRepositoryOption(root: $0.root, gitDir: $0.gitDir, name: $0.name) },
            repositoryRoot: root,
            gitDir: payload.activeGitDir,
            branch: payload.branch,
            headShort: payload.headShort,
            hasHead: payload.hasHead,
            ahead: payload.ahead,
            behind: payload.behind,
            scope: scope,
            counts: scopeCounts,
            files: files,
            truncated: payload.truncated,
            searchedDirectories: payload.searched
        )
    }

    private func runRemote(action: String, repoRoot: String, extra: String = "", input: Data? = nil) throws -> Data {
        guard let connection else { throw Failure(message: "No SSH connection.") }
        return try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", Self.remoteScript, action, repoRoot, extra]), input: input)
    }

    private static let remoteScript = #"""
    import base64, json, os, shutil, subprocess, sys, threading, uuid

    action, repo_root, extra = sys.argv[1:]
    base_env = {k: v for k, v in os.environ.items() if k not in (
        'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR',
        'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_PREFIX'
    )}
    base_env['GIT_TERMINAL_PROMPT'] = '0'

    def run_git(cwd, args, optional_locks=False, max_bytes=None):
        env = dict(base_env)
        if not optional_locks:
            env['GIT_OPTIONAL_LOCKS'] = '0'
        proc = subprocess.Popen(['git', '-C', cwd] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        err_chunks = []
        def drain_stderr():
            try:
                while True:
                    c = proc.stderr.read(65536)
                    if not c:
                        break
                    if sum(len(x) for x in err_chunks) < 2 * 1024 * 1024:
                        err_chunks.append(c)
            except Exception:
                pass
        stderr_thread = threading.Thread(target=drain_stderr, daemon=True)
        stderr_thread.start()
        chunks = []
        total = 0
        truncated = False
        try:
            while True:
                chunk = proc.stdout.read(65536)
                if not chunk:
                    break
                if max_bytes is not None and total + len(chunk) > max_bytes:
                    rem = max_bytes - total
                    if rem > 0:
                        chunks.append(chunk[:rem])
                    truncated = True
                    proc.terminate()
                    break
                chunks.append(chunk)
                total += len(chunk)
        finally:
            try:
                proc.stdout.close()
            except Exception:
                pass
        proc.wait()
        stderr_thread.join(timeout=2.0)
        return proc.returncode, b''.join(chunks), b''.join(err_chunks), truncated

    try:
        if action == 'stage':
            code, _, err, _ = run_git(repo_root, ['add', '--', extra], optional_locks=True)
            if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git add failed')
        elif action == 'unstage':
            raw_in = sys.stdin.buffer.read()
            if raw_in:
                req = json.loads(raw_in.decode('utf-8'))
                has_head = bool(req.get('hasHead'))
                paths = [p for p in req.get('paths', []) if p]
            else:
                hh, path = extra.split('\n', 1)
                has_head = hh == '1'
                paths = [path]
            args = (['reset', 'HEAD', '--'] if has_head else ['rm', '--cached', '--']) + paths
            code, _, err, _ = run_git(repo_root, args, optional_locks=True)
            if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git unstage failed')
        elif action == 'discard':
            req = json.loads(sys.stdin.buffer.read().decode('utf-8'))
            path = req['path']; old_path = req.get('oldPath') or ''; status = req['status']; scope = req['scope']; has_head = req['hasHead'] == '1'
            full = os.path.join(repo_root, path)
            def move_trash():
                if os.path.lexists(full):
                    trash = os.path.expanduser('~/.local/share/Trash/files')
                    os.makedirs(trash, mode=0o700, exist_ok=True)
                    shutil.move(full, os.path.join(trash, os.path.basename(full) + '-' + uuid.uuid4().hex))
            if status == 'untracked':
                move_trash()
            elif scope == 'staged':
                paths = [path] + ([old_path] if old_path and old_path != path else [])
                args = (['reset', 'HEAD', '--'] if has_head else ['rm', '--cached', '--']) + paths
                code, _, err, _ = run_git(repo_root, args, optional_locks=True)
                if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git unstage failed')
            elif scope == 'unstaged':
                code, _, err, _ = run_git(repo_root, ['checkout', '--', path], optional_locks=True)
                if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
            else:
                if old_path and old_path != path:
                    paths = [path, old_path]
                    args = (['reset', 'HEAD', '--'] if has_head else ['rm', '--cached', '--']) + paths
                    run_git(repo_root, args, optional_locks=True)
                    old_in_head = has_head and run_git(repo_root, ['cat-file', '-e', 'HEAD:' + old_path])[0] == 0
                    if old_in_head:
                        code, _, err, _ = run_git(repo_root, ['checkout', 'HEAD', '--', old_path], optional_locks=True)
                        if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                    new_in_head = has_head and run_git(repo_root, ['cat-file', '-e', 'HEAD:' + path])[0] == 0
                    if new_in_head:
                        code, _, err, _ = run_git(repo_root, ['checkout', 'HEAD', '--', path], optional_locks=True)
                        if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                    else:
                        move_trash()
                else:
                    in_head = has_head and run_git(repo_root, ['cat-file', '-e', 'HEAD:' + path])[0] == 0
                    if in_head:
                        code, _, err, _ = run_git(repo_root, ['checkout', 'HEAD', '--', path], optional_locks=True)
                        if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                    else:
                        args = ['reset', 'HEAD', '--', path] if has_head else ['rm', '--cached', '--', path]
                        run_git(repo_root, args, optional_locks=True)
                        move_trash()
        elif action == 'snapshot':
            req = json.loads(sys.stdin.buffer.read().decode('utf-8'))
            dirs = []
            for pane in req.get('panes', []):
                res = subprocess.run(['tmux', '-L', 'termish', 'display-message', '-p', '-t', 'termish-' + pane, '#{pane_current_path}'], capture_output=True, text=True)
                value = res.stdout.strip() if res.returncode == 0 else ''
                if value and value not in dirs: dirs.append(value)
            for d in req.get('directories', []):
                expanded = os.path.abspath(os.path.expanduser(d))
                if expanded not in dirs: dirs.append(expanded)
            repos = []
            seen = set()
            for d in dirs:
                if not os.path.isdir(d): continue
                code, out, _, _ = run_git(d, ['rev-parse', '--show-toplevel', '--git-dir'])
                if code != 0: continue
                lines = [l for l in out.decode('utf-8', 'replace').splitlines() if l]
                if len(lines) < 2: continue
                root = lines[0]
                gdir = lines[1] if os.path.isabs(lines[1]) else os.path.normpath(os.path.join(d, lines[1]))
                if root in seen: continue
                seen.add(root)
                repos.append({'root': root, 'gitDir': gdir, 'name': os.path.basename(root) or root})
            pref = req.get('preferredRoot', '')
            active = next((r for r in repos if r['root'] == pref), repos[0] if repos else None)
            if not active:
                print(json.dumps({
                    'searched': dirs, 'repositories': [], 'activeRoot': None, 'activeGitDir': None,
                    'branch': '', 'headShort': None, 'hasHead': False, 'ahead': 0, 'behind': 0,
                    'statusBase64': '', 'diff': '', 'truncated': False, 'untracked': []
                }))
                sys.exit(0)
            root = active['root']
            scope = req.get('scope', 'all')
            max_diff = int(req.get('maxDiffBytes', 4 * 1024 * 1024))
            max_untracked = int(req.get('maxUntrackedBytes', 512 * 1024))
            hc, hout, _, _ = run_git(root, ['rev-parse', '--verify', '--quiet', '--short', 'HEAD^{commit}'])
            head_short = hout.decode('utf-8', 'replace').strip() if hc == 0 else ''
            has_head = bool(head_short)
            bc, bout, _, _ = run_git(root, ['symbolic-ref', '--quiet', '--short', 'HEAD'])
            branch = bout.decode('utf-8', 'replace').strip() if bc == 0 else ''
            if not branch:
                branch = ('HEAD @ ' + head_short) if has_head else 'HEAD'
            ahead = 0; behind = 0
            if has_head:
                ac, aout, _, _ = run_git(root, ['rev-list', '--left-right', '--count', '@{upstream}...HEAD'])
                if ac == 0:
                    parts = aout.decode('utf-8', 'replace').strip().split()
                    if len(parts) == 2:
                        behind, ahead = int(parts[0]), int(parts[1])
            sc, sout, serr, _ = run_git(root, ['status', '--porcelain=v1', '-z', '-uall'])
            if sc != 0: raise RuntimeError(serr.decode('utf-8', 'replace').strip() or 'git status failed')
            diff_args = ['-c', 'core.quotepath=false', 'diff', '--no-ext-diff', '--no-color', '-M']
            run_diff = True
            if scope == 'staged':
                diff_args.append('--cached')
            elif scope == 'all':
                if has_head:
                    diff_args.append('HEAD')
                else:
                    ec, eout, _, _ = run_git(root, ['hash-object', '-t', 'tree', '/dev/null'])
                    et = eout.decode('utf-8', 'replace').strip() if ec == 0 else ''
                    if et: diff_args.append(et)
                    else: run_diff = False
            diff_text = ''
            truncated = False
            if run_diff:
                dc, dout, derr, truncated = run_git(root, diff_args, max_bytes=max_diff)
                if dc != 0 and not truncated:
                    raise RuntimeError(derr.decode('utf-8', 'replace').strip() or 'git diff failed')
                diff_text = dout.decode('utf-8', 'replace')
            untracked = []
            if scope in ('all', 'unstaged'):
                raw_parts = sout.split(b'\x00')
                idx = 0
                while idx < len(raw_parts):
                    item = raw_parts[idx]; idx += 1
                    if len(item) < 4: continue
                    code_pair = item[:2].decode('ascii', 'replace')
                    if code_pair[0] in ('R', 'C') or code_pair[1] in ('R', 'C'):
                        idx += 1
                    if code_pair == '??':
                        rel = item[3:].decode('utf-8', 'replace')
                        full = os.path.join(root, rel)
                        try:
                            st = os.lstat(full)
                            if os.path.islink(full):
                                target = os.readlink(full).encode('utf-8')
                                untracked.append({'path': rel, 'base64': base64.b64encode(target).decode('ascii'), 'size': len(target)})
                            elif st.st_size > max_untracked:
                                untracked.append({'path': rel, 'base64': None, 'size': st.st_size})
                            else:
                                with open(full, 'rb') as f:
                                    blob = f.read(max_untracked + 1)
                                if len(blob) > max_untracked:
                                    untracked.append({'path': rel, 'base64': None, 'size': len(blob)})
                                else:
                                    untracked.append({'path': rel, 'base64': base64.b64encode(blob).decode('ascii'), 'size': len(blob)})
                        except OSError:
                            untracked.append({'path': rel, 'base64': None, 'size': None})
            print(json.dumps({
                'searched': dirs, 'repositories': repos, 'activeRoot': root, 'activeGitDir': active['gitDir'],
                'branch': branch, 'headShort': head_short or None, 'hasHead': has_head, 'ahead': ahead, 'behind': behind,
                'statusBase64': base64.b64encode(sout).decode('ascii'), 'diff': diff_text, 'truncated': truncated,
                'untracked': untracked
            }))
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
    """#
}
