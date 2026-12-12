import Testing
import Foundation
@testable import WeightroomCore

/// Tests for the external-volume scanner. The pure logic (isTransferable,
/// parseMountTable, fstypeHas4GBLimit, capacity math) carries the weight;
/// hardware-touching scan()/fileSystemTypeTable() get light smoke checks.
struct ExternalVolumesTests {

    private func vol(_ path: String,
                     total: Int64 = 64 << 30,
                     free: Int64 = 32 << 30,
                     fs: String = "exfat",
                     removable: Bool = true,
                     readOnly: Bool = false) -> ExternalVolume {
        let url = URL(fileURLWithPath: path)
        return ExternalVolume(url: url,
                             name: url.lastPathComponent,
                             totalBytes: total,
                             freeBytes: free,
                             fileSystem: fs,
                             isRemovable: removable,
                             isReadOnly: readOnly)
    }

    // MARK: - isTransferable

    @Test func acceptsRealExternalMedia() {
        #expect(ExternalVolumes.isTransferable(vol("/Volumes/SANDISK")))
        #expect(ExternalVolumes.isTransferable(vol("/Volumes/Samsung T9", fs: "apfs")))
    }

    @Test func rejectsBootAndSystemVolumes() {
        #expect(!ExternalVolumes.isTransferable(vol("/")))
        #expect(!ExternalVolumes.isTransferable(vol("/System/Volumes/Data")))
        #expect(!ExternalVolumes.isTransferable(vol("/Volumes")))  // the parent itself
    }

    @Test func rejectsReadOnlyMounts() {
        #expect(!ExternalVolumes.isTransferable(vol("/Volumes/ROM", readOnly: true)))
    }

    @Test func rejectsZeroCapacity() {
        #expect(!ExternalVolumes.isTransferable(vol("/Volumes/Zero", total: 0)))
    }

    @Test func filterSortsByNameCaseInsensitive() {
        let result = ExternalVolumes.filterTransferable([
            vol("/Volumes/Zeta"), vol("/Volumes/alpha"), vol("/Volumes/Mike"),
        ])
        #expect(result.map(\.name) == ["alpha", "Mike", "Zeta"])
    }

    @Test func filterDropsUntransferableKeepsRest() {
        let result = ExternalVolumes.filterTransferable([
            vol("/Volumes/Good"), vol("/"), vol("/Volumes/ROM", readOnly: true),
        ])
        #expect(result.map(\.name) == ["Good"])
    }

    // MARK: - capacity math

    @Test func usedBytesIsTotalMinusFree() {
        #expect(vol("/Volumes/X", total: 100, free: 30).usedBytes == 70)
    }

    @Test func usedBytesClampsAtZero() {
        #expect(vol("/Volumes/X", total: 30, free: 100).usedBytes == 0)
    }

    // MARK: - 4 GiB limit

    @Test func onlyFATFamilyHas4GBLimit() {
        #expect(ExternalVolume.fstypeHas4GBLimit("msdos"))
        #expect(ExternalVolume.fstypeHas4GBLimit("MSDOS"))     // case-insensitive
        #expect(!ExternalVolume.fstypeHas4GBLimit("exfat"))
        #expect(!ExternalVolume.fstypeHas4GBLimit("apfs"))
        #expect(!ExternalVolume.fstypeHas4GBLimit("hfs"))
        #expect(!ExternalVolume.fstypeHas4GBLimit(""))
    }

    // MARK: - mount table parsing

    @Test func parsesStandardMountLines() {
        let output = """
            /dev/disk3s1s1 on / (apfs, sealed, local, journaled)
            /dev/disk4s1 on /Volumes/SANDISK (exfat, local)
            /dev/disk9s2 on /Volumes/OLD CARD (msdos, local)
            """
        let table = ExternalVolumes.parseMountTable(output)
        #expect(table["/"] == "apfs")
        #expect(table["/Volumes/SANDISK"] == "exfat")
        #expect(table["/Volumes/OLD CARD"] == "msdos")
    }

    @Test func unescapesOctalSpacesInMountPoints() {
        let table = ExternalVolumes.parseMountTable(
            "/dev/disk1 on /Volumes/My\\040Card (exfat, local)"
        )
        #expect(table["/Volumes/My Card"] == "exfat")
    }

    @Test func skipsMalformedLines() {
        let table = ExternalVolumes.parseMountTable(
            "garbage without separators\n/dev/disk1 on /Volumes/OK (apfs, local)"
        )
        #expect(table.count == 1)
        #expect(table["/Volumes/OK"] == "apfs")
    }

    @Test func handlesFstypeWithNoOptions() {
        let table = ExternalVolumes.parseMountTable("/dev/disk1 on /Volumes/Plain (hfs)")
        #expect(table["/Volumes/Plain"] == "hfs")
    }

    @Test func unescapeHandlesAllMountEscapes() {
        #expect(ExternalVolumes.unescapeMountFields("a\\040b\\011c") == "a b\tc")
        #expect(ExternalVolumes.unescapeMountFields("a\\040b") == "a b")
        #expect(ExternalVolumes.unescapeMountFields("back\\\\slash") == "back\\slash")
    }

    // MARK: - hardware smoke (this host is APFS)

    @Test func mountTableKnowsTheRootFilesystem() {
        let table = ExternalVolumes.fileSystemTypeTable()
        #expect(table["/"] == "apfs")
    }

    @Test func scanReturnsTransferableVolumesOnly() {
        // Whatever the host has, everything returned must pass the pure filter.
        let scanned = ExternalVolumes.scan()
        for volume in scanned {
            #expect(ExternalVolumes.isTransferable(volume))
        }
    }
}