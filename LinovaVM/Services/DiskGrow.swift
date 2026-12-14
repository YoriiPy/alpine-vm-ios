import Foundation

/// Host-side growth of the guest data disk.
///
/// Raising «Диск» in settings only truncated the image file
/// bigger (Engine): the MBR partition and the FAT32 volume
/// inside kept the old size forever, because SetupScript
/// creates /dev/vda1 once and never grows it, and Alpine has
/// no fatresize. The guest silently kept the old capacity
/// under a settings screen claiming the new one.
///
/// This grows partition + FAT32 volume offline, before QEMU
/// starts, when the guest cannot have it mounted:
///   1. validate MBR (single FAT32 partition) and BPB; any
///      mismatch is a no-op skip, the guest boots old-size
///      exactly as before;
///   2. APFS-clone the disk beside itself and drop a marker;
///      a kill mid-grow is detected next start, the clone is
///      restored and the grow retried — the move of the data
///      region (the FAT tables grow, so data shifts forward)
///      is never left half-applied;
///   3. move the data region backwards in 1 MiB chunks,
///      skipping zero chunks whose destination is already
///      zero, so the sparse image stays sparse;
///   4. rewrite both FATs (old entries + zero extension),
///      BPB + backup boot sector, FSInfo free-cluster count
///      (+ backup), MBR partition size; fsync; drop marker
///      and clone.
/// FAT16 volumes and multi-partition disks are skipped with
/// a journaled reason, never guessed at.
enum DiskGrow {
    enum Outcome: Equatable {
        case notNeeded
        case grown(fromGB: Int, toGB: Int, recovered: Bool)
        case skipped(String)
    }

    private static let sector: UInt64 = 512

    static func growIfNeeded(disk: URL,
                             targetBytes: UInt64) -> Outcome {
        let fm = FileManager.default
        let pregrow = URL(fileURLWithPath: disk.path + ".pregrow")
        let marker = URL(fileURLWithPath: disk.path + ".grow-pending")
        var recovered = false
        // Kill mid-grow: marker + clone both present means the
        // disk may be half-moved. Restore the clone and retry
        // from the known-good old layout.
        if fm.fileExists(atPath: marker.path) {
            if fm.fileExists(atPath: pregrow.path) {
                do {
                    try fm.removeItem(at: disk)
                    try fm.moveItem(at: pregrow, to: disk)
                    recovered = true
                    Stability.journalNow(
                        "disk grow recovered: pregrow clone restored")
                } catch {
                    return .skipped("не восстановил диск после прерванного роста")
                }
            } else {
                Stability.journalNow(
                    "disk grow marker without clone, dropped")
            }
            try? fm.removeItem(at: marker)
        } else if fm.fileExists(atPath: pregrow.path) {
            // Kill after a finished grow, before clone cleanup:
            // the disk is already grown, the clone is an orphan.
            try? fm.removeItem(at: pregrow)
            Stability.journalNow("disk grow orphan clone removed")
        }
        guard fm.fileExists(atPath: disk.path) else {
            return .notNeeded
        }
        do {
            return try grow(disk: disk, pregrow: pregrow,
                            marker: marker,
                            targetBytes: targetBytes,
                            recovered: recovered)
        } catch let skip as Skip {
            return .skipped(skip.reason)
        } catch {
            Stability.journalNow("disk grow failed: \(error)")
            return .skipped("рост диска не удался, гость со старым размером")
        }
    }

    private struct Skip: Error { let reason: String }

    private static func grow(disk: URL, pregrow: URL, marker: URL,
                             targetBytes: UInt64,
                             recovered: Bool) throws -> Outcome {
        let fm = FileManager.default
        let fh = try FileHandle(forUpdating: disk)
        defer { try? fh.close() }
        let fileSectors = targetBytes / sector
        guard fileSectors <= UInt64(UInt32.max) else {
            throw Skip(reason: "диск слишком большой для MBR")
        }
        // --- validate MBR: exactly one FAT32 partition ---
        var mbr = try read(fh, at: 0, count: 512)
        guard mbr[510] == 0x55, mbr[511] == 0xAA else {
            return .notNeeded // blank disk: setup creates it
        }
        let p0 = 446
        guard mbr[p0 + 4] == 0x0B || mbr[p0 + 4] == 0x0C else {
            throw Skip(reason: "раздел диска не FAT32")
        }
        for i in 1..<4 where mbr[446 + i * 16 + 4] != 0 {
            throw Skip(reason: "на диске несколько разделов")
        }
        let partStart = UInt64(le32(mbr, p0 + 8))
        let partCount = UInt64(le32(mbr, p0 + 12))
        guard partStart > 0, partCount > 0,
              partStart + partCount <= fileSectors else {
            throw Skip(reason: "таблица разделов диска повреждена")
        }
        let newCount = fileSectors - partStart
        guard newCount > partCount else { return .notNeeded }
        // --- validate FAT32 BPB ---
        let bs = try read(fh, at: partStart * sector, count: 512)
        guard bs[510] == 0x55, bs[511] == 0xAA,
              le16(bs, 11) == 512,
              String(bytes: bs[82..<90], encoding: .ascii) == "FAT32   "
        else { throw Skip(reason: "том диска не FAT32") }
        let spc = UInt64(bs[13])
        let reserved = UInt64(le16(bs, 14))
        let numFATs = UInt64(bs[16])
        let totSec = UInt64(le32(bs, 32))
        let fatSz = UInt64(le32(bs, 36))
        let extFlags = le16(bs, 40)
        let fsInfoSec = UInt64(le16(bs, 48))
        let bkBootSec = UInt64(le16(bs, 50))
        guard spc > 0, spc & (spc - 1) == 0, spc <= 128,
              reserved > 0, numFATs == 1 || numFATs == 2,
              le16(bs, 17) == 0, le16(bs, 22) == 0,
              totSec > 0, totSec <= partCount, fatSz > 0,
              extFlags & 0x0080 == 0
        else { throw Skip(reason: "параметры FAT32 не поддержаны") }
        let oldClusters = (totSec - reserved - numFATs * fatSz) / spc
        guard oldClusters >= 65525 else {
            throw Skip(reason: "том слишком мал для FAT32")
        }
        // New FAT size: fixed point, clusters depend on it.
        var newFatSz = fatSz
        for _ in 0..<20 {
            let clusters = (newCount - reserved
                            - numFATs * newFatSz) / spc
            let need = ((clusters + 2) * 4 + sector - 1) / sector
            if need <= newFatSz { break }
            newFatSz = need
        }
        let newClusters = (newCount - reserved
                           - numFATs * newFatSz) / spc
        guard newClusters > oldClusters else {
            return .notNeeded
        }
        let dataMoves = newFatSz > fatSz
        if dataMoves {
            // The pregrow clone is copy-on-write, but every
            // block the move touches diverges from it: require
            // free space for the allocated part of the disk,
            // or boot old-size instead of filling the phone.
            let allocated = (try? disk.resourceValues(
                forKeys: [.fileAllocatedSizeKey]))?
                .fileAllocatedSize ?? 0
            let free = (try? disk.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage ?? 0
            guard free >= Int64(allocated) else {
                throw Skip(reason: "нет свободного места для безопасного роста диска")
            }
        }
        // --- clone + marker before touching anything ---
        try? fm.removeItem(at: pregrow)
        do {
            try fm.copyItem(at: disk, to: pregrow)
        } catch {
            throw Skip(reason: "не сделал страховочную копию диска")
        }
        let markerData = Data(
            "grow \(partCount)->\(newCount)\n".utf8)
        guard fm.createFile(atPath: marker.path,
                            contents: markerData) else {
            try? fm.removeItem(at: pregrow)
            throw Skip(reason: "не записал маркер роста диска")
        }
        if dataMoves {
            let oldData = (partStart + reserved
                           + numFATs * fatSz) * sector
            let newData = (partStart + reserved
                           + numFATs * newFatSz) * sector
            let shift = newData - oldData
            let dataBytes = oldClusters * spc * sector
            // Backwards: destination overlaps the source tail.
            var pos = dataBytes
            while pos > 0 {
                let n = min(UInt64(1024 * 1024), pos)
                pos -= n
                let chunk = try read(fh, at: oldData + pos,
                                     count: Int(n))
                if chunk.contains(where: { $0 != 0 }) {
                    try write(fh, at: oldData + pos + shift,
                              bytes: chunk)
                } else if oldData + pos + shift
                            < oldData + dataBytes {
                    // Zero source over stale destination: clear
                    // it, but only if it is not already zero —
                    // writing zeros would de-sparsify the image.
                    let dest = try read(
                        fh, at: oldData + pos + shift,
                        count: Int(n))
                    if dest.contains(where: { $0 != 0 }) {
                        try write(fh, at: oldData + pos + shift,
                                  bytes: chunk)
                    }
                }
            }
            // Both FATs: old entries, zero extension. Old FAT1
            // sat before the data region and was not moved over.
            let oldFAT = try read(
                fh, at: (partStart + reserved) * sector,
                count: Int(fatSz * sector))
            let zeros = [UInt8](
                repeating: 0,
                count: Int((newFatSz - fatSz) * sector))
            for i in 0..<numFATs {
                let base = (partStart + reserved
                            + i * newFatSz) * sector
                try write(fh, at: base, bytes: oldFAT)
                try write(fh, at: base + fatSz * sector,
                          bytes: zeros)
            }
        }
        // --- BPB + backup boot sector ---
        for sec in bkBootSec > 0
            ? [partStart, partStart + bkBootSec] : [partStart] {
            var b = try read(fh, at: sec * sector, count: 512)
            guard b[510] == 0x55, b[511] == 0xAA else { continue }
            put32(&b, 32, UInt32(newCount))
            put32(&b, 36, UInt32(newFatSz))
            try write(fh, at: sec * sector, bytes: b)
        }
        // --- FSInfo free count + backup ---
        let fsSecs = bkBootSec > 0 && fsInfoSec > 0
            ? [fsInfoSec, bkBootSec + 1] : [fsInfoSec]
        for off in fsSecs where off > 0 {
            var b = try read(fh, at: (partStart + off) * sector,
                             count: 512)
            guard le32(b, 0) == 0x41615252,
                  le32(b, 484) == 0x61417272 else { continue }
            let freeClusters = le32(b, 488)
            if freeClusters != 0xFFFF_FFFF {
                put32(&b, 488, freeClusters
                      + UInt32(newClusters - oldClusters))
                try write(fh, at: (partStart + off) * sector,
                          bytes: b)
            }
        }
        // --- MBR partition size last ---
        put32(&mbr, p0 + 12, UInt32(newCount))
        try write(fh, at: 0, bytes: mbr)
        try fh.synchronize()
        // Marker first: a kill after this leaves only an
        // orphan clone, never a restore of the old disk.
        try? fm.removeItem(at: marker)
        try? fm.removeItem(at: pregrow)
        let fromGB = Int(partCount * sector / 1_073_741_824)
        let toGB = Int(newCount * sector / 1_073_741_824)
        Stability.journalNow(
            "disk grown \(partCount)->\(newCount) sectors fat \(fatSz)->\(newFatSz) recovered=\(recovered)")
        return .grown(fromGB: fromGB, toGB: toGB,
                      recovered: recovered)
    }

    // MARK: - byte helpers

    private static func read(_ fh: FileHandle, at offset: UInt64,
                             count: Int) throws -> [UInt8] {
        try fh.seek(toOffset: offset)
        let data = fh.readData(ofLength: count)
        guard data.count == count else {
            throw Skip(reason: "диск короче таблицы разделов")
        }
        return [UInt8](data)
    }

    private static func write(_ fh: FileHandle, at offset: UInt64,
                              bytes: [UInt8]) throws {
        try fh.seek(toOffset: offset)
        fh.write(Data(bytes))
    }

    private static func le16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | UInt16(b[o + 1]) << 8
    }

    private static func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8
            | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }

    private static func put32(_ b: inout [UInt8], _ o: Int,
                              _ v: UInt32) {
        b[o] = UInt8(v & 0xFF)
        b[o + 1] = UInt8((v >> 8) & 0xFF)
        b[o + 2] = UInt8((v >> 16) & 0xFF)
        b[o + 3] = UInt8((v >> 24) & 0xFF)
    }
}
