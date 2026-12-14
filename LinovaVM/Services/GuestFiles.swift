import Foundation
import CryptoKit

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
        /// wc in the guest failed (vanished mid-listing,
        /// read error): size is a placeholder 0, NOT an
        /// empty file. Rendering it as «0 байт» lied, and
        /// download then compared the fresh probe against
        /// the fake 0 and looped «обнови список» forever.
        var sizeKnown: Bool = true
        var id: String {
            (isDirectory ? "d:" : isOther ? "o:" : "f:") + name
        }
        var sizeText: String {
            sizeKnown
                ? ByteCountFormatter.string(
                    fromByteCount: size, countStyle: .file)
                : "размер неизвестен"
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
        // Guest verdict markers (concatenation, echo-proof):
        // a glob over a missing/unreadable folder expands to
        // nothing, exactly like an empty folder, and a busy
        // shell answers with unrelated text — both used to
        // render as «папка пустая». Only LINOVA_LIST_OK
        // proves the listing ran; NODIR/DENIED name the
        // failure, no marker at all is «не подтверждено».
        let command = "d=\(quote(path)); "
            + "if [ ! -d \"$d\" ]; then echo LINOVA_LIST_\"\"NODIR; "
            + "elif [ ! -r \"$d\" ] || [ ! -x \"$d\" ]; then "
            + "echo LINOVA_LIST_\"\"DENIED; else "
            + "for f in \"$d\"/* \"$d\"/.[!.]* \"$d\"/..?*; do "
            + "[ -e \"$f\" ] || [ -L \"$f\" ] || continue; "
            + "n=${f##*/}; "
            + "if [ -d \"$f\" ]; then printf 'D\\t0\\t%s\\n' \"$n\"; "
            + "elif [ -f \"$f\" ]; then "
            + "s=$(wc -c < \"$f\" 2>/dev/null) || s='?'; "
            + "printf 'F\\t%s\\t%s\\n' \"$s\" \"$n\"; "
            + "else printf 'O\\t0\\t%s\\n' \"$n\"; fi; "
            + "done | head -n \(maxEntries); "
            + "echo LINOVA_LIST_\"\"OK; fi"
        let output = await GuestControl.run(
            command, vm: vm, timeout: 30,
            maxLines: maxEntries + 20, pollMs: 150)
        if output.hasPrefix("Linux не работает")
            || output.hasPrefix("Linux на паузе")
            || output.hasPrefix("Linux выключается")
            || output.hasPrefix("Гость не ответил")
            || output.hasPrefix("Команда отменена") {
            return ([], output)
        }
        let lines = output.split(separator: "\n")
            .map { $0.trimmingCharacters(
                in: .whitespacesAndNewlines) }
        if lines.contains("LINOVA_LIST_NODIR") {
            return ([], "Папки «\(path)» в госте нет — "
                    + "обнови список.")
        }
        if lines.contains("LINOVA_LIST_DENIED") {
            return ([], "Нет доступа к папке «\(path)» в госте.")
        }
        guard lines.contains("LINOVA_LIST_OK") else {
            return ([], "Список не подтверждён гостем: "
                    + output)
        }
        return (parse(output), nil)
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
            // "?" (guest wc failed) and any garbage or
            // negative value parse to unknown, never to a
            // fake empty file.
            let parsed = Int64(parts[1]
                .trimmingCharacters(in: .whitespaces))
            let size = parsed.flatMap { $0 >= 0 ? $0 : nil }
            entries.append(Entry(name: String(parts[2]),
                                 isDirectory: parts[0] == "D",
                                 isOther: parts[0] == "O",
                                 size: size ?? 0,
                                 sizeKnown: size != nil))
        }
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory {
                return $0.isDirectory
            }
            return $0.name.localizedStandardCompare($1.name)
                == .orderedAscending
        }
    }

    // MARK: - Upload iPhone -> guest folder (confirmed)

    /// Honest transfer outcome. ✅ is only ever
    /// confirmedSHA/confirmedSize: the guest itself decoded
    /// the file, compared size (and sha256 when busybox
    /// sha256sum exists) and only then moved it into place.
    /// failed = guest answered and rejected the file (old
    /// same-name file untouched). unconfirmed = bytes were
    /// sent but no guest verdict arrived (pause/shutdown/
    /// timeout): the file may still land, so neither ✅ nor
    /// «не дошёл» would be true. refused = nothing was sent
    /// (command door shut), with the door's own reason.
    enum TransferOutcome: Equatable {
        case confirmedSHA
        case confirmedSize
        case failed
        case unconfirmed(String)
        case refused(String)

        var isConfirmed: Bool {
            self == .confirmedSHA || self == .confirmedSize
        }
    }

    struct TransferPlan {
        let lines: [String]
        let verifyCommand: String
        let delimiter: String
        let destName: String
        let size: Int
        let sha256: String
    }

    /// Capped read of a picked iPhone file: metadata size
    /// can lie, so never allocate before checking length.
    static func readUpload(from src: URL)
        -> (name: String, data: Data)? {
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
        return (name, data)
    }

    /// Heredoc + guest-side verify for one file. Temp names
    /// and the heredoc delimiter carry a per-transfer token:
    /// two same-name transfers never share a .b64, and a
    /// partial send can be closed by re-sending exactly this
    /// delimiter instead of poisoning the shell forever.
    /// Decode goes to a .part file; the destination is only
    /// replaced (mv) after size+sha256 match in the guest,
    /// so a truncated/corrupt transfer cannot destroy the
    /// previous same-name file the way `base64 -d > dest`
    /// did; a same-name directory is rejected, not filled.
    /// Markers are built by concatenation (LINOVA_XFER_""
    /// OK_SHA) so the echoed command line cannot fake them.
    static func transferPlan(data: Data, name: String,
                             toDir dir: String) -> TransferPlan? {
        guard !name.isEmpty, !name.contains("\n"),
              !name.contains("\r"), !name.contains("/"),
              Int64(data.count) <= uploadLimit else { return nil }
        let safeName = name.replacingOccurrences(of: "'", with: "_")
        guard safeName != ".", safeName != ".." else { return nil }
        let token = String(UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .prefix(12)).lowercased()
        let dest = join(dir, safeName)
        let b64Path = dest + ".b64-" + token
        let partPath = dest + ".part-" + token
        let delimiter = "ALPINE_EOF_" + token.uppercased()
        let sha = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
        let b64 = data.base64EncodedString()
        var lines = ["mkdir -p \(quote(dir)) && cat > "
                     + "\(quote(b64Path)) <<'\(delimiter)'"]
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let end = b64.index(idx, offsetBy: 512,
                                limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<end]))
            idx = end
        }
        lines.append(delimiter)
        let verify = "base64 -d \(quote(b64Path)) > \(quote(partPath))"
            + " 2>/dev/null; s=$(wc -c < \(quote(partPath))"
            + " 2>/dev/null | tr -d ' ');"
            + " h=$(sha256sum \(quote(partPath)) 2>/dev/null"
            + " | cut -d' ' -f1);"
            + " if [ \"$s\" = \"\(data.count)\" ]"
            + " && { [ -z \"$h\" ] || [ \"$h\" = \"\(sha)\" ]; }; then"
            + " if [ -d \(quote(dest)) ]; then"
            + " rm -f \(quote(partPath)) \(quote(b64Path));"
            + " echo LINOVA_XFER_\"\"FAIL_MV;"
            + " elif mv \(quote(partPath)) \(quote(dest)); then"
            + " rm -f \(quote(b64Path));"
            + " if [ -n \"$h\" ]; then echo LINOVA_XFER_\"\"OK_SHA;"
            + " else echo LINOVA_XFER_\"\"OK_SIZE; fi;"
            + " else echo LINOVA_XFER_\"\"FAIL_MV; fi;"
            + " else rm -f \(quote(partPath)) \(quote(b64Path));"
            + " echo LINOVA_XFER_\"\"FAIL; fi"
        return TransferPlan(lines: lines, verifyCommand: verify,
                            delimiter: delimiter,
                            destName: safeName,
                            size: data.count, sha256: sha)
    }

    /// Guest verdict from the verify command's output, or
    /// nil when the guest gave no verdict (timeout, refusal,
    /// shell busy elsewhere) — caller must not claim ✅.
    static func transferVerdict(fromGuestOutput output: String)
        -> TransferOutcome? {
        if output.contains("LINOVA_XFER_OK_SHA") {
            return .confirmedSHA
        }
        if output.contains("LINOVA_XFER_OK_SIZE") {
            return .confirmedSize
        }
        if output.contains("LINOVA_XFER_FAIL") {
            return .failed
        }
        return nil
    }

    /// One transfer at a time across both doors (inbox and
    /// guest files): the serial shell is a single channel
    /// and interleaved heredocs would corrupt each other.
    private static var transferBusy = false

    /// Send one file into a guest folder and wait for the
    /// guest's own verdict. Pause during the wait is not a
    /// failure: the heredoc bytes sit in the chardev and
    /// execute on resume, so verification waits for the
    /// command door (bounded), it does not burn a timeout
    /// against a frozen guest or claim success early.
    static func transfer(data: Data, name: String,
                         toDir dir: String, vm: VMController,
                         onPhase: (String) -> Void = { _ in })
        async -> TransferOutcome {
        guard let plan = transferPlan(data: data, name: name,
                                      toDir: dir) else {
            return .failed
        }
        let waitDeadline = Date().addingTimeInterval(600)
        while transferBusy {
            if Task.isCancelled {
                return .refused("Передача отменена.")
            }
            if Date() > waitDeadline {
                return .refused("Другая передача ещё идёт.")
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard vm.state == .running else {
                return .refused("Linux не работает.")
            }
            guard vm.guestAcceptsCommands else {
                return .refused(vm.commandDoorRefusal)
            }
        }
        transferBusy = true
        defer { transferBusy = false }
        guard vm.state == .running else {
            return .refused("Linux не работает.")
        }
        onPhase("Отправляю «\(name)» в Linux…")
        guard vm.sendLines(plan.lines) else {
            // Door shut: nothing was sent, refusal is exact.
            guard vm.guestAcceptsCommands else {
                return .refused(vm.state == .running
                                ? vm.commandDoorRefusal
                                : "Linux не работает.")
            }
            // Engine died mid-heredoc: the guest shell is
            // waiting for the delimiter and would swallow
            // every later command as file content. Close the
            // heredoc best-effort; decode never runs, the
            // destination stays untouched, verdict unknown.
            _ = vm.send(plan.delimiter)
            return .unconfirmed(
                "Консоль гостя недоступна, передача прервана — "
                + "файл не подтверждён.")
        }
        onPhase("Проверяю «\(name)» в Linux…")
        // Verify timeout scales with size: the verify
        // command queues behind heredoc consumption on the
        // serial line, a fixed short timeout called slow
        // TCI transfers failed while they were still landing.
        let timeout = min(300.0, 60.0 + Double(plan.size) / 16384.0)
        var refusals = 0
        while true {
            let doorDeadline = Date().addingTimeInterval(120)
            while !vm.guestAcceptsCommands {
                if vm.state != .running {
                    return .unconfirmed(
                        "Linux выключился — передача не подтверждена.")
                }
                if Task.isCancelled || Date() > doorDeadline {
                    return .unconfirmed(
                        "Linux на паузе — передача не подтверждена.")
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let output = await GuestControl.run(
                plan.verifyCommand, vm: vm, timeout: timeout,
                maxLines: 5, pollMs: 200)
            if let verdict = transferVerdict(
                fromGuestOutput: output) {
                return verdict
            }
            // A door refusal means the verify command was
            // never sent (pause landed between the wait and
            // the send): safe to retry once the door opens.
            // A timeout is NOT retried: the command may still
            // execute and mv the file, and a second verify
            // would then find no .part and report a false
            // failure after a real success.
            let refused = output.hasPrefix("Linux на паузе")
                || output.hasPrefix("Linux выключается")
            if refused, refusals < 3 {
                refusals += 1
                continue
            }
            if output.hasPrefix("Linux не работает") {
                return .unconfirmed(
                    "Linux выключился — передача не подтверждена.")
            }
            return .unconfirmed(output)
        }
    }

    // MARK: - Download guest file -> iPhone (chunked)

    /// Guest size+sha256 probe for a download, parsed from
    /// one marker line. nil = guest gave no verdict (the
    /// caller must not download blind on a stale listing).
    static func downloadProbe(fromGuestOutput output: String)
        -> (size: Int64, sha256: String)? {
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard line.hasPrefix("LINOVA_DL_META ") else {
                continue
            }
            let parts = line.split(separator: " ")
            guard parts.count >= 2,
                  let size = Int64(parts[1]),
                  size >= 0 else { continue }
            let sha = parts.count >= 3 ? String(parts[2]) : ""
            let hex = CharacterSet(
                charactersIn: "0123456789abcdef")
            return (size, sha.count == 64
                    && sha.unicodeScalars.allSatisfy(
                        { hex.contains($0) }) ? sha : "")
        }
        return nil
    }

    /// Pulls a guest file into Documents/Inbox chunk by
    /// chunk. The listing entry can be stale, so the guest
    /// first re-reports size+sha256; the assembled bytes
    /// must match both (sha when busybox sha256sum exists,
    /// honestly reported via shaVerified) or nothing is
    /// saved. progress(doneChunks, totalChunks) drives UI.
    static func download(_ entry: Entry, fromDir dir: String,
                         vm: VMController,
                         progress: (Int, Int) -> Void) async
        -> (url: URL?, error: String?, shaVerified: Bool) {
        // Unknown listing size (guest wc failed) cannot
        // refuse here: the fresh probe below is the first
        // truth and gets the same limit check.
        guard !entry.sizeKnown
                || entry.size <= downloadLimit else {
            return (nil, "Файл больше 256 КБ — забери через SCP: "
                    + "scp -P \(vm.config.sshPort) "
                    + "root@localhost:\(join(dir, entry.name)) .",
                    false)
        }
        let path = join(dir, entry.name)
        let probeOutput = await GuestControl.run(
            "p=\(quote(path)); "
            + "if [ ! -f \"$p\" ]; then echo LINOVA_DL_\"\"NOFILE; "
            + "elif s=$(wc -c < \"$p\" 2>/dev/null); then "
            + "s=$(printf %s \"$s\" | tr -d ' '); "
            + "h=$(sha256sum \"$p\" 2>/dev/null | cut -d' ' -f1); "
            + "printf 'LINOVA_DL_''META %s %s\\n' \"$s\" \"$h\"; "
            + "else echo LINOVA_DL_\"\"UNREADABLE; fi",
            vm: vm, timeout: 30, maxLines: 5, pollMs: 150)
        if probeOutput.contains("LINOVA_DL_UNREADABLE") {
            return (nil, "Гость не смог прочитать «\(entry.name)» "
                    + "— размер неизвестен, скачивание не "
                    + "начинаю вслепую. Обнови список.", false)
        }
        if probeOutput.contains("LINOVA_DL_NOFILE") {
            return (nil, "Файла «\(entry.name)» в госте уже нет — "
                    + "обнови список.", false)
        }
        guard let probe = downloadProbe(
            fromGuestOutput: probeOutput) else {
            return (nil, "Не подтверждено гостем: \(probeOutput)",
                    false)
        }
        guard probe.size <= downloadLimit else {
            return (nil, "Файл больше 256 КБ — забери через SCP: "
                    + "scp -P \(vm.config.sshPort) "
                    + "root@localhost:\(join(dir, entry.name)) .",
                    false)
        }
        // Stale-listing check only when the listing size
        // was real; unknown defers to the probe as truth.
        guard !entry.sizeKnown
                || probe.size == entry.size else {
            return (nil, "Файл изменился с момента списка "
                    + "(\(entry.size) → \(probe.size) байт) — "
                    + "обнови список и скачай заново.", false)
        }
        let effectiveSize = probe.size
        let chunks = max(1, Int((effectiveSize + Int64(chunkBytes) - 1)
                                / Int64(chunkBytes)))
        var data = Data()
        data.reserveCapacity(Int(effectiveSize))
        // Empty file: dd+base64 prints nothing, which the
        // decoder would read as a failed chunk.
        for chunk in 0..<(effectiveSize == 0 ? 0 : chunks) {
            progress(chunk, chunks)
            let command = "dd if=\(quote(path)) bs=\(chunkBytes) "
                + "skip=\(chunk) count=1 2>/dev/null | base64"
            let output = await GuestControl.run(
                command, vm: vm, timeout: 30,
                maxLines: 200, pollMs: 100)
            guard let piece = decodeBase64Lines(output) else {
                return (nil, "Гость не отдал кусок \(chunk + 1)/\(chunks). "
                        + "Попробуй ещё раз, когда Linux свободен.",
                        false)
            }
            data.append(piece)
        }
        progress(chunks, chunks)
        // A short read means the file changed under us; a
        // truncated copy presented as whole would be a lie.
        guard Int64(data.count) == effectiveSize else {
            return (nil, "Файл изменился во время скачивания "
                    + "(\(data.count) из \(effectiveSize) байт). Ещё раз?",
                    false)
        }
        // Same size is not same file: a same-length rewrite
        // mid-download (or a pure-base64 noise line eaten by
        // the decoder) passes the size check. The guest's
        // own sha256 from before the chunks decides; a
        // mismatch saves nothing.
        let localSHA = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
        if !probe.sha256.isEmpty, localSHA != probe.sha256 {
            return (nil, "sha256 не совпал с гостевым — файл "
                    + "менялся во время скачивания, копия не "
                    + "сохранена. Скачай ещё раз.", false)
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
            return (dest, nil, !probe.sha256.isEmpty)
        } catch {
            return (nil, "Не записалось на iPhone: "
                    + error.localizedDescription, false)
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

    /// Exact-line verdict from a guest command, or nil when
    /// the guest gave none (timeout/refusal: the action may
    /// still land, so neither ✅ nor «не вышло» is true).
    /// Markers are built by concatenation in the command
    /// (LINOVA_FS_""OK) so the echoed command line, an
    /// error naming a file «OK», or any other output
    /// containing the letters cannot fake success — the
    /// old `contains("OK")` passed exactly those.
    static func fsVerdict(fromGuestOutput output: String)
        -> Bool? {
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if line == "LINOVA_FS_OK" { return true }
            if line.hasPrefix("LINOVA_FS_FAIL") { return false }
        }
        return nil
    }

    /// nil only on the guest's own verdict: rc 0 AND the
    /// postcondition holds in the guest. A FAIL verdict
    /// surfaces the guest's own error lines; no verdict is
    /// reported as unconfirmed, never as success.
    private static func fsResult(_ output: String,
                                 failText: String) -> String? {
        switch fsVerdict(fromGuestOutput: output) {
        case .some(true):
            return nil
        case .some(false):
            let detail = output.split(separator: "\n")
                .map { $0.trimmingCharacters(
                    in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty
                    && !$0.hasPrefix("LINOVA_FS_FAIL") }
                .joined(separator: "\n")
            return detail.isEmpty ? failText
                : failText + " Гость: " + detail
        case .none:
            if output.hasPrefix("Linux не работает")
                || output.hasPrefix("Linux на паузе")
                || output.hasPrefix("Linux выключается") {
                return output
            }
            return "Не подтверждено гостем: " + output
        }
    }

    static func makeFolder(named name: String, in dir: String,
                           vm: VMController) async -> String? {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !clean.contains("/"),
              !clean.contains("\n"), clean != ".", clean != ".."
        else { return "Имя папки не подходит." }
        let path = quote(join(dir, clean))
        let output = await GuestControl.run(
            "mkdir \(path) 2>&1; rc=$?; "
            + "if [ \"$rc\" = 0 ] && [ -d \(path) ]; then "
            + "echo LINOVA_FS_\"\"OK; "
            + "else echo LINOVA_FS_\"\"FAIL_$rc; fi",
            vm: vm, timeout: 20, maxLines: 10, pollMs: 150)
        return fsResult(output,
                        failText: "Папка не создана в госте.")
    }

    static func delete(_ entry: Entry, in dir: String,
                       vm: VMController) async -> String? {
        // System folders directly under / are one fat-finger
        // away from a dead guest; files there are allowed.
        if dir == "/" && entry.isDirectory {
            return "Системную папку /\(entry.name) не удаляю."
        }
        guard !entry.name.isEmpty, entry.name != ".",
              entry.name != "..", !entry.name.contains("/"),
              !entry.name.contains("\n") else {
            return "Такое имя не удаляю."
        }
        let path = quote(join(dir, entry.name))
        let output = await GuestControl.run(
            "rm -rf \(path) 2>&1; rc=$?; "
            + "if [ \"$rc\" = 0 ] && [ ! -e \(path) ] "
            + "&& [ ! -L \(path) ]; then "
            + "echo LINOVA_FS_\"\"OK; "
            + "else echo LINOVA_FS_\"\"FAIL_$rc; fi",
            vm: vm, timeout: 30, maxLines: 10, pollMs: 150)
        return fsResult(output,
                        failText: "Не удалилось в госте.")
    }

    /// Ask the guest to open a file on its desktop and
    /// report only what the guest confirmed: file exists,
    /// xdg-open and the desktop session are really there,
    /// launch command dispatched. The window itself is
    /// never claimed — xdg-open forks and its exit says
    /// nothing about an app appearing.
    static func openInGuest(_ entry: Entry, in dir: String,
                            vm: VMController) async -> String {
        let path = quote(join(dir, entry.name))
        let output = await GuestControl.run(
            "p=\(path); "
            + "if [ ! -e \"$p\" ] && [ ! -L \"$p\" ]; then "
            + "echo LINOVA_OPEN_\"\"NOFILE; "
            + "elif ! command -v xdg-open >/dev/null 2>&1; then "
            + "echo LINOVA_OPEN_\"\"NOXDG; "
            + "elif ! id gasan >/dev/null 2>&1; then "
            + "echo LINOVA_OPEN_\"\"NOUSER; "
            + "elif [ ! -S /tmp/.X11-unix/X0 ]; then "
            + "echo LINOVA_OPEN_\"\"NODISPLAY; "
            + "else runuser -u gasan -- env DISPLAY=:0 "
            + "XDG_RUNTIME_DIR=/run/user/1000 xdg-open \"$p\" "
            + ">/dev/null 2>&1 & echo LINOVA_OPEN_\"\"SENT; fi",
            vm: vm, timeout: 20, maxLines: 5, pollMs: 150)
        if output.contains("LINOVA_OPEN_SENT") {
            return "📤 Команда открытия «\(entry.name)» отправлена "
                + "гостю. Окно появится в Linux, если там есть "
                + "приложение для этого типа файла."
        }
        if output.contains("LINOVA_OPEN_NOFILE") {
            return "Файла «\(entry.name)» в госте уже нет — "
                + "обнови список."
        }
        if output.contains("LINOVA_OPEN_NOXDG") {
            return "В госте нет xdg-open — рабочий стол ещё "
                + "не установлен."
        }
        if output.contains("LINOVA_OPEN_NOUSER") {
            return "В госте нет пользователя gasan — первая "
                + "установка ещё не завершилась."
        }
        if output.contains("LINOVA_OPEN_NODISPLAY") {
            return "Рабочий стол Linux ещё не запущен — "
                + "открывать негде. Дождись XFCE на экране."
        }
        if output.hasPrefix("Linux не работает")
            || output.hasPrefix("Linux на паузе")
            || output.hasPrefix("Linux выключается") {
            return output
        }
        return "Не подтверждено гостем: " + output
    }
}
