import CryptoKit
import Darwin
import Foundation

/// Bounded, signed helper binary inspection shared by the app, updater and
/// privileged installer. The build marker is compiled into the helper binary;
/// a candidate must match the declared version and SHA-256 before replacement.
public struct HIDHelperBinaryInspection: Equatable {
    public let sha256: String
    public let markerVersion: String?
    public let isARM64Executable: Bool
    public let byteCount: Int

    public init(sha256: String, markerVersion: String?, isARM64Executable: Bool, byteCount: Int) {
        self.sha256 = sha256
        self.markerVersion = markerVersion
        self.isARM64Executable = isARM64Executable
        self.byteCount = byteCount
    }

    public var isValidVersionedCandidate: Bool {
        guard let markerVersion else { return false }
        return HIDHelperVersion.isValid(markerVersion)
    }
}

public enum HIDHelperBinaryIdentity {
    public static let markerPrefix = "KEYLINE_HID_HELPER_VERSION="

    public static func validSHA256(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0)
        }
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Reads a bounded regular file without following symlinks and returns its
    /// SHA-256, embedded marker version and Mach-O arm64 executable status.
    public static func inspect(path: String) -> HIDHelperBinaryInspection? {
        guard !path.isEmpty else { return nil }
        var info = stat()
        guard path.withCString({ lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= off_t(HIDHelperConstants.maxHelperBinaryBytes) else {
            return nil
        }
        let fd = path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var fileInfo = stat()
        guard fstat(fd, &fileInfo) == 0, (fileInfo.st_mode & S_IFMT) == S_IFREG,
              fileInfo.st_size > 0,
              fileInfo.st_size <= off_t(HIDHelperConstants.maxHelperBinaryBytes) else { return nil }
        let expected = Int(fileInfo.st_size)
        var data = Data()
        data.reserveCapacity(expected)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < expected {
            let remaining = min(buffer.count, expected - data.count)
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                read(fd, raw.baseAddress, remaining)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        guard data.count == expected else { return nil }
        return inspect(data: data)
    }

    public static func inspect(data: Data) -> HIDHelperBinaryInspection? {
        guard !data.isEmpty, data.count <= HIDHelperConstants.maxHelperBinaryBytes else { return nil }
        return HIDHelperBinaryInspection(
            sha256: sha256Hex(data),
            markerVersion: embeddedVersion(in: data),
            isARM64Executable: isARM64MachOExecutable(data),
            byteCount: data.count
        )
    }

    /// Extracts the first valid `KEYLINE_HID_HELPER_VERSION=<numeric>` marker.
    /// Compiled binaries can contain the bare `KEYLINE_HID_HELPER_VERSION=`
    /// prefix constant (followed by NUL) before the versioned build marker, so
    /// every occurrence is examined in order and values rejected by
    /// `HIDHelperVersion.isValid` are skipped. A value ends at the first byte
    /// outside digits/dots or the bounded limit.
    public static func embeddedVersion(in data: Data) -> String? {
        let marker = Data(markerPrefix.utf8)
        guard !data.isEmpty, data.count <= HIDHelperConstants.maxHelperBinaryBytes,
              !marker.isEmpty else { return nil }
        var searchStart = data.startIndex
        while searchStart < data.endIndex {
            guard let range = data.range(of: marker, options: [], in: searchStart..<data.endIndex) else {
                return nil
            }
            var end = range.upperBound
            let limit = min(data.endIndex, end + HIDHelperConstants.maxVersionStringBytes)
            while end < limit {
                let byte = data[end]
                if (48...57).contains(byte) || byte == 46 {
                    end += 1
                } else {
                    break
                }
            }
            if end > range.upperBound {
                let value = String(decoding: data[range.upperBound..<end], as: UTF8.self)
                if HIDHelperVersion.isValid(value) { return value }
            }
            // Advance past only the prefix so a later (or overlapping) marker
            // is still found even when this occurrence had no valid value.
            searchStart = range.lowerBound + 1
        }
        return nil
    }

    /// Little-endian 64-bit Mach-O executable with CPU_TYPE_ARM64.
    public static func isARM64MachOExecutable(_ data: Data) -> Bool {
        guard data.count >= 32 else { return false }
        let bytes = [UInt8](data.prefix(32))
        let magic = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
        guard magic == 0xFEEDFACF else { return false }
        let cpuType = UInt32(bytes[4]) | (UInt32(bytes[5]) << 8)
            | (UInt32(bytes[6]) << 16) | (UInt32(bytes[7]) << 24)
        let fileType = UInt32(bytes[12]) | (UInt32(bytes[13]) << 8)
            | (UInt32(bytes[14]) << 16) | (UInt32(bytes[15]) << 24)
        return cpuType == 0x0100000C && fileType == 2
    }
}

/// Strict daemon plist policy shared by the app probe and privileged installer.
/// The only accepted top-level keys are Label (exact String), Program (exact
/// String) and MachServices (exactly one service mapping to a real Boolean
/// true). Any additional launchd key is rejected, not merely a short denylist.
public enum HIDHelperPlistPolicy {
    public static func validate(
        data: Data,
        expectedLabel: String = HIDHelperConstants.machServiceName,
        expectedProgram: String = HIDHelperConstants.installedHelperPath,
        expectedMachService: String = HIDHelperConstants.machServiceName
    ) -> Bool {
        guard let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = object as? [String: Any],
              Set(dictionary.keys) == ["Label", "Program", "MachServices"],
              let label = dictionary["Label"] as? String, label == expectedLabel,
              let program = dictionary["Program"] as? String, program == expectedProgram,
              let services = dictionary["MachServices"] as? [String: Any],
              services.count == 1,
              let rawService = services[expectedMachService],
              let boolean = rawService as? NSNumber,
              CFGetTypeID(boolean) == CFBooleanGetTypeID(),
              boolean.boolValue else { return false }
        return true
    }

    public static func validateExpectedBytes(_ data: Data) -> Bool {
        validate(data: data) && data == Data(HIDHelperConstants.expectedDaemonPlistXML.utf8)
    }
}

