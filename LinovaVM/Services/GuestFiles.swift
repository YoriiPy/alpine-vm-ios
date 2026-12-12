import Foundation

/// 📂 Файлы виртуального Linux: настоящий файловый менеджер
/// гостя поверх serial-консоли, без SSH и сети.
///
/// Просмотр папок, загрузка с iPhone в текущую папку гостя
/// (base64 heredoc, как инбокс), скачивание обратно кусками
/// (консоль хранит только хвост, поэтому файл режется dd),
/// новая папка и удаление. Лимиты честные: вверх до 2 МБ,
/// вниз до 256 КБ; больше — SCP после SSH-пресета.
@MainActor
enum GuestFiles {

    struct Entry: Identifiable, Equatable {
        let name: String
        let isDirectory: Bool
        /// FIFO/socket/device: listed, never read (wc/dd on
        /// a FIFO would block the guest shell forever).
        var isOther: Bool = false
        let size: Int64
        var id: String {
            (isDirectory ? "d:" : isOther ? "o:" : "f:") + name
        }
        var sizeText: String {
            ByteCountFormatter.string(fromByteCount: size,
                                      countStyle: .file)
        }
    }

    static let uploadLimit: Int64 = 2 * 1024 * 1024
    static let downloadLimit: Int64 = 256 * 1024
    /// Raw bytes per dd chunk: base64 of 6 KB is 8 KB of
    /// console text, safely inside the 16k console tail.
    static let chunkBytes = 6144
    static let maxEntries = 200

    static func join(_ dir: String, _ name: String) -> String {
        dir == "/" ? "/" + name : dir + "/" + name
    }

    static func parent(of path: String) -> String {
        if path == "/" { return "/" }
        let trimmed = path.hasSuffix("/")
            ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/"),
              slash != trimmed.startIndex else { return "/" }
        return String(trimmed[..<slash])
    }

    /// Single-quote a guest path for POSIX sh. Names with
    /// quotes/spaces/Cyrillic survive; newline names are
    /// rejected by callers (console is line-based).
    static func quote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Listing

    static func list(_ path: String,
                     vm: VMController) async -> (entries: [Entry],
                                                 error: String?) {
        // Machine-readable listing: D/F <tab> size <tab> name.
        // Name is last, so tabs/spaces inside it survive the
        // split; dotfiles included, "." and ".." are not.
        let command = "d=\(quote(path)); "
            + "for f in \"$d\"/* \"$d\"/.[!.]* \"$d\"/..?*; do "
            + "[ -e \"$f\" ] || [ -L \"$f\" ] || continue; "
            + "n=${f##*/}; "
            + "if [ -d \"$f\" ]; then printf 'D\\t0\\t%s\\n' \"$n\"; "
            + "elif [ -f \"$f\" ]; then "
            + "s=$(wc -c < \"$f\" 2>/dev/null || echo 0); "
            + "printf 'F\\t%s\\t%s\\n' \"$s\" \"$n\"; "
            + "else printf 'O\\t0\\t%s\\n' \"$n\"; fi; "
            + "done | head -n \(maxEntries)"
        let output = await GuestControl.run(
            command, vm: vm, timeout: 30,
            maxLines: maxEntries + 20, pollMs: 150)
        if output.hasPrefix("Linux не работает")
            || output.hasPrefix("Гость не ответил") {
            return ([], output)
        }
        let entries = parse(output)
        if entries.isEmpty && output != "Гость ответил пусто." {
            // Permission denied, no such folder, shell not at
            // a prompt yet: show what the guest actually said.
            let first = output.split(separator: "\n").first
                .map(String.init) ?? output
            if first.contains("denied") || first.contains("No such")
                || first.contains("not found") {
                return ([], first)
            }
        }
        return (entries, nil)
    }

    static func parse(_ output: String) -> [Entry] {
        var entries: [Entry] = []
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.hasSuffix("\r")
                ? String(rawLine.dropLast()) : String(rawLine)
            let parts = line.split(separator: "\t", maxSplits: 2,
                                   omittingEmptySubsequences: false)
            guard parts.count == 3,
                  parts[0] == "D" || parts[0] == "F" || parts[0] == "O",
                  !parts[2].isEmpty else { continue }
            let size = Int64(parts[1]
                .trimmingCharacters(in: .whitespaces)) ?? 0
            entries.append(Entry(name: String(parts[2]),
                                 isDirectory: parts[0] == "D",
                                 isOther: parts[0] == "O",
                                 size: size))
        }
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory {
                return $0.isDirectory
            }
            return $0.name.localizedStandardCompare($1.name)
                == .orderedAscending
        }
    }

    // MARK: - Upload iPhone -> guest folder

    /// Shell lines recreating the picked iPhone file inside
    /// the guest folder the user is looking at. Same capped
    /// read as the inbox: metadata size can lie.
    static func uploadLines(from src: URL,
                            toDir dir: String) -> [String]? {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        let name = src.lastPathComponent
        guard !name.isEmpty, !name.contains("\n"),
              !name.contains("\r"), !name.contains("/") else {
            return nil
        }
        let values = try? src.resourceValues(
            forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile == true,
              let srcSize = values?.fileSize,
              Int64(srcSize) <= uploadLimit,
              let handle = try? FileHandle(forReadingFrom: src),
              let data = try? handle.read(
                  upToCount: Int(uploadLimit) + 1),
              Int64(data.count) <= uploadLimit else { return nil }
        let safeName = name.replacingOccurrences(of: "'", with: "_")
        let dest = join(dir, safeName)
        let b64 = data.base64EncodedString()
        var lines = ["mkdir -p \(quote(dir)) && cat > "
                     + "\(quote(dest + ".b64")) <<'ALPINE_EOF'"]
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let end = b64.index(idx, offsetBy: 512,
                                limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<end]))
            idx = end
        }
        lines.append("ALPINE_EOF")
        lines.append("base64 -d \(quote(dest + ".b64")) > \(quote(dest)) "
                     + "&& rm \(quote(dest + ".b64")) && ls -l \(quote(dest))")
        return lines
    }

    // MARK: - Download guest file -> iPhone (chunked)

    /// Pulls a guest file into Documents/Inbox chunk by
    /// chunk. Returns the saved URL or an honest error.
    /// progress(doneChunks, totalChunks) drives the UI text.
    static func download(_ entry: Entry, fromDir dir: String,
                         vm: VMController,
                         progress: (Int, Int) -> Void) async
        -> (url: URL?, error: String?) {
        guard entry.size <= downloadLimit else {
            return (nil, "Файл больше 256 КБ — забери через SCP: "
                    + "scp -P \(vm.config.sshPort) "
                    + "root@localhost:\(join(dir, entry.name)) .")
        }
        let path = join(dir, entry.name)
        let chunks = max(1, Int((entry.size + Int64(chunkBytes) - 1)
                                / Int64(chunkBytes)))
        var data = Data()
        data.reserveCapacity(Int(entry.size))
        // Empty file: dd+base64 prints nothing, which the
        // decoder would read as a failed chunk.
        for chunk in 0..<(entry.size == 0 ? 0 : chunks) {
            progress(chunk, chunks)
            let command = "dd if=\(quote(path)) bs=\(chunkBytes) "
                + "skip=\(chunk) count=1 2>/dev/null | base64"
            let output = await GuestControl.run(
                command, vm: vm, timeout: 30,
                maxLines: 200, pollMs: 100)
            guard let piece = decodeBase64Lines(output) else {
                return (nil, "Гость не отдал кусок \(chunk + 1)/\(chunks). "
                        + "Попробуй ещё раз, когда Linux свободен.")
            }
            data.append(piece)
        }
        progress(chunks, chunks)
        // A short read means the file changed under us; a
        // truncated copy presented as whole would be a lie.
        guard Int64(data.count) == entry.size else {
            return (nil, "Файл изменился во время скачивания "
                    + "(\(data.count) из \(entry.size) байт). Ещё раз?")
        }
        let inbox = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: inbox, withIntermediateDirectories: true)
        // Guest-supplied name: never let it walk out of Inbox.
        let safeName = (entry.name as NSString).lastPathComponent
        var dest = inbox.appendingPathComponent(safeName)
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            let base = (safeName as NSString).deletingPathExtension
            let ext = (safeName as NSString).pathExtension
            dest = inbox.appendingPathComponent(
                ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        do {
            try data.write(to: dest, options: .atomic)
            return (dest, nil)
        } catch {
            return (nil, "Не записалось на iPhone: "
                    + error.localizedDescription)
        }
    }

    /// Keep only pure base64 lines (prompt/echo noise has
    /// spaces and punctuation outside the alphabet).
    static func decodeBase64Lines(_ output: String) -> Data? {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                + "abcdefghijklmnopqrstuvwxyz0123456789+/=")
        var joined = ""
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(
                in: CharacterSet.whitespacesAndNewlines)
            guard !line.isEmpty, line.count % 4 == 0,
                  line.unicodeScalars.allSatisfy(
                      { allowed.contains($0) }) else { continue }
            joined += line
        }
        if joined.isEmpty { return nil }
        return Data(base64Encoded: joined)
    }

    // MARK: - Folder / delete / open

    static func makeFolder(named name: String, in dir: String,
                           vm: VMController) async -> String? {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !clean.contains("/"),
              !clean.contains("\n"), clean != ".", clean != ".."
        else { return "Имя папки не подходит." }
        let output = await GuestControl.run(
            "mkdir \(quote(join(dir, clean))) && echo OK",
            vm: vm, timeout: 20, maxLines: 10, pollMs: 150)
        return output.contains("OK") ? nil : output
    }

    static func delete(_ entry: Entry, in dir: String,
                       vm: VMController) async -> String? {
        // System folders directly under / are one fat-finger
        // away from a dead guest; files there are allowed.
        if dir == "/" && entry.isDirectory {
            return "Системную папку /\(entry.name) не удаляю."
        }
        let output = await GuestControl.run(
            "rm -rf \(quote(join(dir, entry.name))) && echo OK",
            vm: vm, timeout: 30, maxLines: 10, pollMs: 150)
        return output.contains("OK") ? nil : output
    }

    static func openInGuest(_ entry: Entry, in dir: String,
                            vm: VMController) {
        vm.send("runuser -u gasan -- env DISPLAY=:0 XDG_RUNTIME_DIR=/run/user/1000 xdg-open \(quote(join(dir, entry.name))) "
                + ">/dev/null 2>&1 &")
    }
}
