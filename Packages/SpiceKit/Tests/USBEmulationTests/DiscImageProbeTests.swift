import Foundation
import Testing
@testable import USBEmulation

@Suite("Disc image probe")
struct DiscImageProbeTests {
    private let systemArea = DiscImageProbe.systemAreaSize

    /// A blank disc large enough to hold the descriptors the probe reads.
    private func image(blocks: Int = 40) -> [UInt8] {
        [UInt8](repeating: 0, count: blocks * DiscImageProbe.blockSize)
    }

    private func put(_ identifier: String, at offset: Int, in bytes: inout [UInt8], type: UInt8 = 0) {
        bytes[offset] = type
        let magic = Array(identifier.utf8)
        bytes.replaceSubrange((offset + 1)..<(offset + 1 + magic.count), with: magic)
    }

    // MARK: ISO 9660

    @Test func iso9660DescriptorAtSector16IsAccepted() throws {
        var bytes = image()
        put("CD001", at: systemArea, in: &bytes, type: 1)
        #expect(try DiscImageProbe.probe(source: MemoryBlockSource(bytes: bytes)) == .iso9660)
    }

    @Test func elToritoBootRecordAtSector16StillIdentifiesISO() throws {
        var bytes = image()
        // A boot record has type 0 but the same CD001 identifier; the primary volume
        // descriptor follows at sector 17.
        put("CD001", at: systemArea, in: &bytes, type: 0)
        put("CD001", at: systemArea + DiscImageProbe.blockSize, in: &bytes, type: 1)
        #expect(try DiscImageProbe.probe(source: MemoryBlockSource(bytes: bytes)) == .iso9660)
    }

    // MARK: UDF

    @Test func pureUDFVolumeRecognitionSequenceIsAccepted() throws {
        for nsr in ["NSR02", "NSR03"] {
            var bytes = image()
            put("BEA01", at: systemArea, in: &bytes)
            put(nsr, at: systemArea + DiscImageProbe.blockSize, in: &bytes)
            #expect(try DiscImageProbe.probe(source: MemoryBlockSource(bytes: bytes)) == .udf)
        }
    }

    @Test func hybridISOAndUDFDiscIsAccepted() throws {
        // hdiutil makehybrid and many OS installers put the ISO descriptors first and the
        // UDF recognition sequence in the following sectors.
        var bytes = image()
        put("CD001", at: systemArea, in: &bytes, type: 1)
        put("CD001", at: systemArea + DiscImageProbe.blockSize, in: &bytes, type: 255)
        put("BEA01", at: systemArea + 2 * DiscImageProbe.blockSize, in: &bytes)
        put("NSR02", at: systemArea + 3 * DiscImageProbe.blockSize, in: &bytes)
        #expect(try DiscImageProbe.probe(source: MemoryBlockSource(bytes: bytes)) == .iso9660)
    }

    @Test func UDFBeaconWithoutNSRDescriptorIsRejected() throws {
        var bytes = image()
        put("BEA01", at: systemArea, in: &bytes)
        #expect(throws: DiscImageError.notADiscImage) {
            try DiscImageProbe.probe(source: MemoryBlockSource(bytes: bytes))
        }
    }

    // MARK: Rejections

    @Test func blankAndObviousNonDiscImagesAreRejected() throws {
        var bytes = image()
        #expect(throws: DiscImageError.notADiscImage) {
            try DiscImageProbe.probe(source: MemoryBlockSource(bytes: bytes))
        }
        // Mach-O executable header; the probe doesn't need to identify it further.
        bytes[0] = 0xCF; bytes[1] = 0xFA; bytes[2] = 0xED; bytes[3] = 0xFE
        #expect(throws: DiscImageError.notADiscImage) {
            try DiscImageProbe.probe(source: MemoryBlockSource(bytes: bytes))
        }
    }

    @Test func smallImageIsRejectedWithoutReadingItWhole() throws {
        let small = MemoryBlockSource(bytes: [UInt8](repeating: 0, count: 4096))
        #expect(throws: DiscImageError.tooSmall) { try DiscImageProbe.probe(source: small) }
        let empty = MemoryBlockSource(bytes: [])
        #expect(throws: DiscImageError.tooSmall) { try DiscImageProbe.probe(source: empty) }
    }

    @Test func probeReadsAreBounded() throws {
        let recording = RecordingBlockSource(size: 8 * 1024 * 1024 * 1024)
        _ = try? DiscImageProbe.probe(source: recording)
        #expect(recording.maximumRead <= DiscImageProbe.maximumProbeBytes)
        #expect(recording.reads == 1)
    }

    // MARK: File validation (extension and content)

    @Test func validateAcceptsISOFileWithDiscSignature() throws {
        let url = try makeFile(extension: "iso") { bytes in
            self.put("CD001", at: self.systemArea, in: &bytes, type: 1)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try DiscImageProbe.validate(url: url) == .iso9660)
    }

    @Test func validateAcceptsIMGFileWithUDFSignature() throws {
        let url = try makeFile(extension: "img") { bytes in
            self.put("BEA01", at: self.systemArea, in: &bytes)
            self.put("NSR03", at: self.systemArea + DiscImageProbe.blockSize, in: &bytes)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try DiscImageProbe.validate(url: url) == .udf)
    }

    @Test func validateRejectsDMGWithItsOwnMessage() throws {
        // Even a DMG whose contents happen to look like an ISO is still a DMG by extension.
        let url = try makeFile(extension: "dmg") { bytes in
            self.put("CD001", at: self.systemArea, in: &bytes, type: 1)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: DiscImageError.dmgNotSupported) { try DiscImageProbe.validate(url: url) }
    }

    @Test func validateRejectsOtherExtensions() throws {
        let url = try makeFile(extension: "txt") { _ in }
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: DiscImageError.unsupportedExtension("txt")) {
            try DiscImageProbe.validate(url: url)
        }
    }

    @Test func validateRejectsISOExtensionWithBadContentAndUnreadableFiles() throws {
        let bad = try makeFile(extension: "iso") { _ in }
        defer { try? FileManager.default.removeItem(at: bad) }
        #expect(throws: DiscImageError.notADiscImage) { try DiscImageProbe.validate(url: bad) }

        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".iso")
        #expect(throws: DiscImageError.unreadable) { try DiscImageProbe.validate(url: missing) }
    }

    // MARK: Helpers

    private func makeFile(extension fileExtension: String,
                          edit: (inout [UInt8]) -> Void) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "." + fileExtension)
        var bytes = image()
        edit(&bytes)
        try Data(bytes).write(to: url)
        return url
    }
}

/// Reports a large (but sparse) image while recording what the probe asked for.
private final class RecordingBlockSource: BlockSource, @unchecked Sendable {  // immutable after init
    let size: UInt64
    private(set) var reads = 0
    private(set) var maximumRead = 0

    init(size: UInt64) { self.size = size }

    func read(offset: UInt64, count: Int) throws -> [UInt8] {
        reads += 1
        maximumRead = max(maximumRead, count)
        return [UInt8](repeating: 0, count: count)
    }
}
