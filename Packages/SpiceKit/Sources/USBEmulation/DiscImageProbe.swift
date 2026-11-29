import Foundation

/// The disc volume signature found by ``DiscImageProbe``.
public enum DiscImageFormat: String, Sendable, Hashable, CaseIterable {
    /// ISO 9660 volume descriptor (`CD001`) at a volume-descriptor sector.
    case iso9660
    /// UDF volume recognition sequence (`BEA01`/`NSR02`/`NSR03`), including ISO/UDF hybrid discs.
    case udf
}

/// Why a user-selected file can't be attached to the emulated CD/DVD drive (AGENTS.md §7b).
public enum DiscImageError: Error, Equatable, Sendable, LocalizedError {
    /// `.dmg` files are UDIF disk images, not ISO 9660/UDF discs.
    case dmgNotSupported
    case unsupportedExtension(String)
    case tooSmall
    case notADiscImage
    case unreadable

    public var errorDescription: String? {
        switch self {
        case .dmgNotSupported:
            "DMG files are macOS disk images, not ISO/UDF disc images, and can't be mounted as a CD-ROM."
        case .unsupportedExtension:
            "Only .iso and .img files can be mounted as a CD-ROM."
        case .tooSmall:
            "The file is too small to contain a disc image."
        case .notADiscImage:
            "The file has no ISO 9660 or UDF volume, so it can't be mounted as a CD-ROM."
        case .unreadable:
            "The file couldn't be read."
        }
    }
}

/// Checks that a chosen file is really a CD/DVD image before the emulated USB drive presents
/// it to the guest. Only the first few volume-descriptor sectors are read; the image itself
/// is never loaded into memory (AGENTS.md §7b).
///
/// ISO 9660 places a `CD001` identifier at byte 1 of every volume descriptor, starting at
/// sector 16 (offset 32 768, so the identifier is at offset 32 769). UDF discs start with the
/// volume recognition sequence: a `BEA01` descriptor followed by `NSR02` or `NSR03`. On a
/// hybrid ISO/UDF disc the ISO descriptors come first, so the UDF sequence appears in a later
/// sector; the probe therefore scans the first 16 descriptor sectors after the system area.
public enum DiscImageProbe {
    public static let supportedExtensions: Set<String> = ["iso", "img"]
    public static let blockSize = 2048
    /// ISO 9660/UDF system area: sectors 0…15.
    public static let systemAreaSize = 16 * blockSize
    /// Volume descriptors scanned after the system area (covers hybrid ISO/UDF layouts).
    public static let volumeDescriptorSectors = 16
    /// Upper bound of a probe: 16 system-area sectors plus 16 volume-descriptor sectors.
    public static let maximumProbeBytes = systemAreaSize + volumeDescriptorSectors * blockSize

    /// Validates the extension and content of a chosen file and returns the disc format.
    ///
    /// - Note: The caller must already hold security-scoped access to `url`.
    public static func validate(url: URL) throws(DiscImageError) -> DiscImageFormat {
        let fileExtension = url.pathExtension.lowercased()
        if fileExtension == "dmg" { throw .dmgNotSupported }
        guard supportedExtensions.contains(fileExtension) else { throw .unsupportedExtension(fileExtension) }
        let source: FileBlockSource
        do { source = try FileBlockSource(url: url) } catch { throw .unreadable }
        defer { source.close() }
        return try probe(source: source)
    }

    /// Probes an already-open image. At most ``maximumProbeBytes`` are read.
    public static func probe(source: any BlockSource) throws(DiscImageError) -> DiscImageFormat {
        // The last possible volume-descriptor sector must be readable for a signature to count.
        guard source.size >= UInt64(systemAreaSize + blockSize) else { throw .tooSmall }
        let descriptors: [UInt8]
        do {
            descriptors = try source.read(offset: UInt64(systemAreaSize),
                                          count: volumeDescriptorSectors * blockSize)
        } catch {
            throw .unreadable
        }
        if hasISO9660Descriptor(descriptors) { return .iso9660 }
        if hasUDFVolumeRecognitionSequence(descriptors) { return .udf }
        throw .notADiscImage
    }

    /// `CD001` at byte 1 of a descriptor sector (offset 32 769 for sector 16). Boot records
    /// (type 0) carry the same identifier, so an El Torito ISO matches here too.
    static func hasISO9660Descriptor(_ descriptors: [UInt8]) -> Bool {
        let identifier = Array("CD001".utf8)
        let base = 1
        guard descriptors.count >= base + identifier.count else { return false }
        return Array(descriptors[base..<base + identifier.count]) == identifier
    }

    /// UDF volume recognition sequence: `BEA01` immediately followed (in a later descriptor
    /// sector) by `NSR02` or `NSR03`.
    static func hasUDFVolumeRecognitionSequence(_ descriptors: [UInt8]) -> Bool {
        let beacon = Array("BEA01".utf8)
        let nsr02 = Array("NSR02".utf8)
        let nsr03 = Array("NSR03".utf8)
        let sectors = descriptors.count / blockSize
        guard sectors > 1 else { return false }
        for sector in 0..<(sectors - 1) {
            let descriptor = sector * blockSize
            guard Array(descriptors[(descriptor + 1)..<(descriptor + 6)]) == beacon else { continue }
            for later in (sector + 1)..<sectors {
                let offset = later * blockSize + 1
                guard offset + 5 <= descriptors.count else { break }
                let identifier = Array(descriptors[offset..<offset + 5])
                if identifier == nsr02 || identifier == nsr03 { return true }
            }
        }
        return false
    }
}
