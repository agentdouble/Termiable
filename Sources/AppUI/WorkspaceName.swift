import Foundation

public enum WorkspaceName {
    public static func validated(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw InvalidName()
        }
        return name
    }

    private struct InvalidName: LocalizedError {
        var errorDescription: String? { "Saisissez un nom sans caractère de contrôle." }
    }
}
