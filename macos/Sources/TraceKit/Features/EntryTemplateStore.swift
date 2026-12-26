import CryptoKit
import Darwin
import Foundation

struct EntryTemplateStore {
    private let store: ScopedLocalStore<EntryTemplate>
    var file: URL { store.file }

    init(scope: SharedSearchScope, directory: URL = URL.applicationSupportDirectory
        .appending(path: "Trace/EntryTemplates", directoryHint: .isDirectory)) {
        let key = scope.workspace.uuidString + ":" + (scope.database ?? "")
        store = ScopedLocalStore(directory: directory, key: key) { entries in
            entries.allSatisfy(\.isValid) && Set(entries.map(\.id)).count == entries.count &&
                Set(entries.map(\.id)).isDisjoint(with: EntryTemplate.builtIn.map(\.id))
        }
    }

    func load() throws -> [EntryTemplate] { try store.load() }

    func save(_ entries: [EntryTemplate], replacing previous: [EntryTemplate]) throws {
        try store.save(entries, replacing: previous)
    }
}

struct ScopedLocalStore<Item: Codable & Equatable> {
    private let directory: URL
    private let isValid: ([Item]) -> Bool
    let file: URL

    init(directory: URL, key: String, isValid: @escaping ([Item]) -> Bool) {
        self.directory = directory
        self.isValid = isValid
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        file = directory.appending(path: digest + ".json")
    }

    func load() throws -> [Item] {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if descriptor < 0 && errno == ENOENT { return [] }
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(descriptor) }
        return try load(from: descriptor)
    }

    private func load(from descriptor: Int32) throws -> [Item] {
        try check(descriptor, mode: S_IFDIR | 0o700)
        let input = openat(descriptor, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if input < 0 && errno == ENOENT { return [] }
        guard input >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        try check(input, mode: S_IFREG | 0o600)
        let entries = try JSONDecoder().decode([Item].self, from: handle.readToEnd() ?? Data())
        try validate(entries)
        return entries
    }

    func save(_ entries: [Item], replacing previous: [Item]) throws {
        try validate(entries)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        // Два окна приложения могут редактировать одну библиотеку одновременно.
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteFileExists) }
        guard try load(from: descriptor) == previous else { throw CocoaError(.fileWriteFileExists) }

        // Публикуем файл только после записи всего содержимого и установки прав.
        let data = try JSONEncoder().encode(entries)
        let temporary = UUID().uuidString
        let output = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { unlinkat(descriptor, temporary, 0) }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameat(descriptor, temporary, descriptor, file.lastPathComponent) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func validate(_ entries: [Item]) throws {
        guard isValid(entries) else { throw CocoaError(.fileReadCorruptFile) }
    }

    private func check(_ descriptor: Int32, mode: mode_t) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        guard info.st_uid == getuid(), info.st_mode == mode else {
            throw CocoaError(.fileReadNoPermission)
        }
    }
}
