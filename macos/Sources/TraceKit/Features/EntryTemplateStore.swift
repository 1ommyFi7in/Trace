import CryptoKit
import Darwin
import Foundation

struct EntryTemplateStore {
    private let directory: URL
    let file: URL

    init(scope: SharedSearchScope, directory: URL = URL.applicationSupportDirectory
        .appending(path: "Trace/EntryTemplates", directoryHint: .isDirectory)) {
        self.directory = directory
        let key = scope.workspace.uuidString + ":" + (scope.database ?? "")
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        file = directory.appending(path: digest + ".json")
    }

    func load() throws -> [EntryTemplate] {
        guard try check(directory, mode: S_IFDIR | 0o700), try check(file, mode: S_IFREG | 0o600) else {
            return []
        }
        let entries = try JSONDecoder().decode([EntryTemplate].self, from: Data(contentsOf: file))
        try validate(entries)
        return entries
    }

    func save(_ entries: [EntryTemplate], replacing previous: [EntryTemplate]) throws {
        try validate(entries)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        // Два окна приложения могут редактировать одну библиотеку одновременно.
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteFileExists) }
        guard try load() == previous else { throw CocoaError(.fileWriteFileExists) }

        // Публикуем файл только после записи всего содержимого и установки прав.
        let temporary = directory.appending(path: UUID().uuidString)
        try JSONEncoder().encode(entries).write(to: temporary, options: .withoutOverwriting)
        defer { try? manager.removeItem(at: temporary) }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard rename(temporary.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func validate(_ entries: [EntryTemplate]) throws {
        guard entries.allSatisfy(\.isValid), Set(entries.map(\.id)).count == entries.count,
              Set(entries.map(\.id)).isDisjoint(with: EntryTemplate.builtIn.map(\.id)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private func check(_ url: URL, mode: mode_t) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw CocoaError(.fileReadUnknown)
        }
        guard info.st_uid == getuid(), info.st_mode == mode else {
            throw CocoaError(.fileReadNoPermission)
        }
        return true
    }
}
