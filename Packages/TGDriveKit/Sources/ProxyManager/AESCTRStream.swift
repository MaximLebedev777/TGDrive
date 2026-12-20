import CommonCrypto
import Foundation
import TGDriveModels

/// Stateful AES-256-CTR (big-endian counter) stream cipher backed by iOS CommonCrypto.
/// Matches OpenSSL EVP_aes_256_ctr / Python cryptography modes.CTR used by MTProto obfuscated2
/// and Flowseal/tg-ws-proxy.
public final class AESCTRStream: @unchecked Sendable {
    private var cryptor: CCCryptorRef?
    private let lock = NSLock()

    public init(key: Data, iv: Data) throws {
        guard key.count == kCCKeySizeAES256 || key.count == kCCKeySizeAES128 else {
            throw TGDriveError.proxyStartFailed("Invalid AES-CTR key length \(key.count)")
        }
        guard iv.count == kCCBlockSizeAES128 else {
            throw TGDriveError.proxyStartFailed("Invalid AES-CTR IV length \(iv.count)")
        }

        var ref: CCCryptorRef?
        let status = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &ref
                )
            }
        }

        guard status == kCCSuccess, let ref else {
            throw TGDriveError.proxyStartFailed("CCCryptorCreateWithMode failed (\(status))")
        }
        self.cryptor = ref
    }

    deinit {
        if let cryptor {
            CCCryptorRelease(cryptor)
        }
    }

    public func update(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }
        lock.lock()
        defer { lock.unlock() }

        guard let cryptor else {
            throw TGDriveError.proxyStartFailed("AES-CTR cryptor already released")
        }

        var output = Data(count: input.count)
        let outputCapacity = output.count
        var moved = 0
        let status = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                CCCryptorUpdate(
                    cryptor,
                    inPtr.baseAddress,
                    input.count,
                    outPtr.baseAddress,
                    outputCapacity,
                    &moved
                )
            }
        }
        guard status == kCCSuccess else {
            throw TGDriveError.proxyStartFailed("CCCryptorUpdate failed (\(status))")
        }
        if moved < output.count {
            output.removeSubrange(moved..<output.count)
        }
        return output
    }
}
