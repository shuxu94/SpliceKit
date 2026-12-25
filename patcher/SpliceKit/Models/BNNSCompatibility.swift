import CryptoKit
import Darwin
import Foundation

// Trial 11.1 checks the legacy BNNS backend with dlsym, but also has one
// required import. dyld resolves it before SpliceKit can run a constructor.
enum BNNSCompatibility {
    private static let edelPath = "Contents/Frameworks/EDEL.framework"
    private static let mlPath = "Versions/A/Frameworks/MAMachineLearning.framework"
    private static let executable = "Versions/A/MAMachineLearning"

    enum Failure: Error, LocalizedError {
        case unknownBinary, signing
        var errorDescription: String? {
            switch self {
            case .unknownBinary: return "Unexpected Trial 11.1 MAMachineLearning binary. Refusing to change it."
            case .signing: return "Failed to sign the Trial 11.1 compatibility frameworks."
            }
        }
    }

    static func patch(_ data: inout Data) throws -> Bool {
        // Universal binary, arm64 UUID EDE7A8BD-17A6-34EB-AF3D-BC6F1A4E1DFF.
        // Re-signing moves slices and changes load commands in the first page.
        func word(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
        }
        guard data.count >= 48, word(0) == 0xcafebabe, word(4) == 2,
              word(28) == 0x0100000c else { throw Failure.unknownBinary }
        let base = Int(word(36)), size = Int(word(40))
        let end = base + 0x28000 + 3296 // end of LC_DYLD_CHAINED_FIXUPS
        guard base >= 48, size >= end - base, base + size <= data.count else {
            throw Failure.unknownBinary
        }
        // DYLD_CHAINED_IMPORT entry 0, bit 8 = weak_import for _BNNSGraphGetSize.
        let flag = base + 0x28068 + 1
        let alreadyPatched = data[flag] & 1 != 0
        var bytes = data[(base + 4096)..<end]
        bytes[flag] &= 0xfe
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == "3d75800b1de7c64071503b3a322c2a4f3b29539bd4c053182caed48f09a31d11"
        else { throw Failure.unknownBinary }
        if alreadyPatched { return false }
        data[flag] |= 1
        return true
    }

    private static func replacement(_ app: URL) throws -> Data? {
        #if arch(arm64)
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == "com.apple.FinalCutTrial",
              info["CFBundleVersion"] as? String == "440108",
              let handle = dlopen("/System/Library/Frameworks/Accelerate.framework/Accelerate", RTLD_LAZY)
        else { return nil }
        defer { dlclose(handle) }
        guard dlsym(handle, "BNNSGraphGetSize") == nil,
              dlsym(handle, "BNNSGraphCompileFromFile") == nil else { return nil }
        let binary = app.appendingPathComponent("\(edelPath)/\(mlPath)/\(executable)")
        var data = try Data(contentsOf: binary)
        return try patch(&data) ? data : nil
        #else
        return nil
        #endif
    }

    static func needsUpdate(_ app: String) -> Bool {
        (try? replacement(URL(fileURLWithPath: app))) != nil
    }

    // Stage and sign both nested bundles before swapping them into the modded
    // copy. The caller signs the outer app last, as on a regular update.
    static func apply(_ path: String) throws -> Bool {
        let app = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let data = try replacement(app) else { return false }
        let original = app.appendingPathComponent(edelPath)
        guard original.resolvingSymlinksInPath().path == original.path else { throw Failure.unknownBinary }
        let temp = app.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        let staged = temp.appendingPathComponent("EDEL.framework")
        try fm.copyItem(at: original, to: staged)
        let ml = staged.appendingPathComponent(mlPath)
        let binary = ml.appendingPathComponent(executable)
        guard binary.resolvingSymlinksInPath().path == binary.path else { throw Failure.unknownBinary }
        try data.write(to: binary, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        for bundle in [ml, staged] {
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", bundle.path]
            try sign.run()
            sign.waitUntilExit()
            guard sign.terminationStatus == 0 else { throw Failure.signing }
        }
        guard renamex_np(staged.path, original.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }
}
