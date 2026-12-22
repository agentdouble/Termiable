import AppUI
import Foundation

public enum ProjectDirectories {
    public enum Failure: LocalizedError {
        case invalidPath, invalidName, missingFolder, alreadyExists, terminalDirectoryUnavailable

        public var errorDescription: String? {
            switch self {
            case .invalidPath: return "Saisissez un chemin absolu ou un chemin commençant par ~/."
            case .invalidName: return "Saisissez un nom de projet sans barre oblique ni caractère de contrôle."
            case .missingFolder: return "Le dossier n’existe pas."
            case .alreadyExists: return "Ce dossier existe déjà. Utilisez « Dossier existant » pour l’ajouter."
            case .terminalDirectoryUnavailable: return "Le dossier courant du terminal est indisponible."
            }
        }
    }

    public static func root(_ path: String) throws -> URL {
        let url = try absolutePath(path)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            throw Failure.invalidPath
        }
        return url
    }

    public static func existing(_ path: String) throws -> URL {
        let url = try absolutePath(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw Failure.missingFolder }
        return url
    }

    public static func create(named input: String, under rootPath: String) throws -> URL {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw Failure.invalidName }

        let root = try root(rootPath)
        let folder = root.appendingPathComponent(name, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            throw Failure.alreadyExists
        }
        return folder
    }

    private static func absolutePath(_ path: String) throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/"), !expanded.utf8.contains(0) else { throw Failure.invalidPath }
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
    }
}
