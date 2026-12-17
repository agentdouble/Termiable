import Foundation
import CryptoKit

struct ExplorerEntry: Codable, Hashable {
    let path: String
    let name: String
    let directory: Bool
    var symbolicLink = false

    static func sorted(_ entries: [Self]) -> [Self] {
        entries.sorted {
            if $0.directory != $1.directory { return $0.directory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

struct ExplorerFile: Equatable {
    let data: Data
    var fingerprint: String { Self.fingerprint(data) }
    static func fingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

/// All paths belong to this filesystem's machine. Never resolve SSH paths on the Mac.
struct FileExplorerFileSystem {
    let connection: SSHConnection?
    static let maximumFileSize = 10 * 1024 * 1024

    func list(_ path: String) throws -> [ExplorerEntry] {
        if connection != nil { return ExplorerEntry.sorted(try JSONDecoder().decode([ExplorerEntry].self, from: remote("list", path))) }
        let urls = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return ExplorerEntry.sorted(try urls.filter { $0.lastPathComponent != ".DS_Store" && $0.lastPathComponent != ".git" }.map {
            let values = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isSymlink = values.isSymbolicLink == true
            var isDirectory = values.isDirectory == true
            if isSymlink && !isDirectory {
                var targetIsDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: $0.path, isDirectory: &targetIsDir) {
                    isDirectory = targetIsDir.boolValue
                }
            }
            return ExplorerEntry(path: $0.path, name: $0.lastPathComponent,
                                 directory: isDirectory, symbolicLink: isSymlink)
        })
    }

    func listDirectories(_ paths: [String]) throws -> [Result<[ExplorerEntry], Error>] {
        struct Listing: Decodable {
            let entries: [ExplorerEntry]?
            let error: String?
        }
        guard connection != nil, paths.count > 1 else {
            return paths.map { path in Result { try list(path) } }
        }
        let response = try remote("list-directories", ".", input: JSONEncoder().encode(paths))
        let listings = try JSONDecoder().decode([Listing].self, from: response)
        guard listings.count == paths.count else { throw RemoteFailure("The directory listing is incomplete.") }
        return listings.map { listing in
            if let entries = listing.entries { return .success(ExplorerEntry.sorted(entries)) }
            return .failure(RemoteFailure(listing.error ?? "The directory listing is incomplete."))
        }
    }

    func read(_ path: String) throws -> ExplorerFile {
        if connection != nil { return ExplorerFile(data: try remote("read", path)) }
        let attributes = try FileManager.default.attributesOfItem(atPath: URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw RemoteFailure("This item is not a regular file.")
        }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumFileSize + 1) ?? Data()
        guard data.count <= Self.maximumFileSize else { throw RemoteFailure("This file is larger than 10 MB. Open it in its default application.") }
        return ExplorerFile(data: data)
    }

    func write(_ path: String, data: Data, expected: String) throws {
        if connection != nil { _ = try remote("write", path, extra: expected, input: data); return }
        guard try read(path).fingerprint == expected else { throw RemoteFailure("The file changed on disk. Your edits are kept; reopen the disk version before saving.") }
        // Resolve links so saving through one never replaces the link itself.
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        try data.write(to: url, options: .atomic)
        if let mode = attributes[.posixPermissions] { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
    }

    static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw RemoteFailure("Enter a file or folder name without a slash.")
        }
    }

    func create(in parent: String, name: String, directory: Bool) throws -> String {
        try Self.validateName(name)
        let path = URL(fileURLWithPath: parent).appendingPathComponent(name).path
        if connection != nil { _ = try remote(directory ? "mkdir" : "create", path); return path }
        if directory { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false) }
        else {
            // withoutOverwriting also protects against a simultaneous create.
            try Data().write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
        return path
    }

    func move(_ path: String, to destination: String) throws {
        guard destination != path, !destination.hasPrefix(path + "/") else { throw RemoteFailure("Choose a different destination.") }
        if connection != nil { _ = try remote("move", path, extra: destination); return }
        try FileManager.default.moveItem(atPath: path, toPath: destination)
    }

    func trash(_ path: String) throws {
        if connection != nil { _ = try remote("trash", path); return }
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
    }

    func remoteDirectories(panes: [UUID], fallback: String) throws -> [String] {
        guard connection != nil else { return [fallback] }
        return try JSONDecoder().decode([String].self, from: remote("roots", fallback, extra: panes.map { $0.uuidString.lowercased() }.joined(separator: ",")))
    }

    private func remote(_ action: String, _ path: String, extra: String = "", input: Data? = nil) throws -> Data {
        guard let connection else { throw RemoteFailure("No SSH connection.") }
        return try RemoteExecution.run(connection, command: ShellQuote.command(["python3", "-c", Self.script, action, path, extra]), input: input)
    }

    private static let script = #"""
    import os, sys, json, hashlib, shutil, tempfile, subprocess, uuid
    action, path, extra = sys.argv[1:]
    path = os.path.abspath(os.path.expanduser(path))
    limit = 10 * 1024 * 1024
    def safe_is_dir(entry):
        try:
            return entry.is_dir()
        except OSError:
            return False
    def list_entries(directory):
        with os.scandir(directory) as entries:
            return [{'path': e.path, 'name': e.name, 'directory': safe_is_dir(e), 'symbolicLink': e.is_symlink()}
                    for e in entries if e.name not in ('.git', '.DS_Store')]
    def read():
        if not os.path.isfile(path): raise RuntimeError('This item is not a regular file.')
        with open(path, 'rb') as f: data = f.read(limit + 1)
        if len(data) > limit: raise RuntimeError('This file is larger than 10 MB.')
        return data
    try:
        if action == 'list':
            print(json.dumps(list_entries(path)))
        elif action == 'list-directories':
            listings = []
            for directory in json.load(sys.stdin):
                try:
                    listings.append({'entries': list_entries(os.path.abspath(os.path.expanduser(directory)))})
                except OSError as error:
                    listings.append({'error': str(error)})
            print(json.dumps(listings))
        elif action == 'read': sys.stdout.buffer.write(read())
        elif action == 'write':
            if hashlib.sha256(read()).hexdigest() != extra: raise RuntimeError('The file changed on disk. Your edits are kept; reopen the disk version before saving.')
            target = os.path.realpath(path)
            mode = os.stat(target).st_mode & 0o777
            fd, temporary = tempfile.mkstemp(dir=os.path.dirname(target))
            try:
                with os.fdopen(fd, 'wb') as f: f.write(sys.stdin.buffer.read())
                os.chmod(temporary, mode)
                os.replace(temporary, target)
            finally:
                if os.path.exists(temporary): os.unlink(temporary)
        elif action == 'mkdir': os.mkdir(path)
        elif action == 'create':
            with open(path, 'xb'): pass
        elif action == 'move':
            if os.path.lexists(extra):
                same_entry = False
                try:
                    same_entry = os.path.samefile(path, extra)
                except OSError:
                    same_entry = False
                if not same_entry:
                    raise RuntimeError('The destination already exists.')
            os.rename(path, extra)
        elif action == 'trash':
            trash = os.path.expanduser('~/.local/share/Trash/files')
            os.makedirs(trash, mode=0o700, exist_ok=True)
            shutil.move(path, os.path.join(trash, os.path.basename(path) + '-' + uuid.uuid4().hex))
        elif action == 'roots':
            roots = []
            for pane in extra.split(','):
                result = subprocess.run(['tmux', '-L', 'termish', 'display-message', '-p', '-t', 'termish-' + pane, '#{pane_current_path}'], capture_output=True, text=True)
                value = result.stdout.strip() if result.returncode == 0 else path
                if value and value not in roots: roots.append(value)
            print(json.dumps(roots or [path]))
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
    """#
}
