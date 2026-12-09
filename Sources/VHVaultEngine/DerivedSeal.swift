import Foundation
import VHRecovery
import VLVaultfmt

/// Seals what this Mac derives from a Desktop-held vault's files (thumbnails) for keeping on this Mac, with the vault's
/// own content encryption and nothing else: a VHF1 file-content object (kind 1, `vl_vaultfmt_sealer_*`) under the
/// vault's current key, bound to the vault's uid and to an object uid of its own, opened with `vl_vaultfmt_opener_*`
/// against that vault and object uid (every chunk authenticated before a byte is passed on, the whole object checked by
/// `opener_finish`). No construction, key or derivation of Desktop's own: the library seals and opens exactly as it does
/// a file's content, and its keyring holds the keys (locked memory, wiped when freed).
///
/// Each sealing has a fresh object uid (``Uid/random()``), never the file's: the sealed bytes are then never a valid
/// version of the file's own object `o/<file uid>`. What the sealed plaintext belongs to (the file's uid and generation)
/// is inside it (``ThumbnailBundle``), checked after it authenticated.
struct DerivedSealer: Sendable {
    let vaultUID: Uid
    let keys: any VaultKeySource

    /// `plaintext` sealed under the vault's current key for the object `objectUID`.
    func seal(_ plaintext: Data, objectUID: Uid) throws(VaultError) -> Data {
        let version: UInt32
        do { version = try keys.currentVersion() } catch {
            throw VaultError(local: "no_vault_key", "This Mac holds no key of this vault.")
        }
        return try withKeyring(versions: version ... version) { ring throws(VaultError) in
            let collector = Collector()
            let ctx = Unmanaged.passUnretained(collector).toOpaque()
            var sealer: OpaquePointer?
            var vaultBytes = vaultUID.bytes
            var objectBytes = objectUID.bytes
            let started = vaultBytes.withUnsafeMutableBufferPointer { v in
                objectBytes.withUnsafeMutableBufferPointer { o in
                    vl_vaultfmt_sealer_new(ring, version, v.baseAddress, o.baseAddress, Collector.sink, ctx, &sealer)
                }
            }
            guard started == VaultStatus.ok, let sealer else { throw VaultError(status: started, message: "sealing") }
            defer { vl_vaultfmt_sealer_free(sealer) }
            let written = plaintext.withUnsafeBytes { p in
                vl_vaultfmt_sealer_write(sealer, p.baseAddress?.assumingMemoryBound(to: UInt8.self), p.count)
            }
            guard written == VaultStatus.ok else { throw VaultError(status: written, message: "sealing") }
            var size: UInt64 = 0
            let finished = vl_vaultfmt_sealer_finish(sealer, &size)
            guard finished == VaultStatus.ok, size == UInt64(collector.data.count) else {
                throw VaultError(status: finished, message: "sealing")
            }
            return collector.data
        }
    }

    /// The plaintext of `sealed`, an object of this vault sealed for `objectUID` under any key version this Mac holds;
    /// throws (vhf1_*) unless every byte of it authenticated.
    func open(_ sealed: Data, objectUID: Uid) throws(VaultError) -> Data {
        try withOpener { opener throws(VaultError) in try opener.open(sealed, objectUID: objectUID) }
    }

    /// `body` with an ``Opener`` over one keyring of every key version this Mac holds (one read of the keys for many
    /// objects, as Finder's batches of thumbnails need). The opener is valid only during `body`.
    func withOpener<T>(_ body: (Opener) throws(VaultError) -> T) throws(VaultError) -> T {
        let current: UInt32
        do { current = try keys.currentVersion() } catch {
            throw VaultError(local: "no_vault_key", "This Mac holds no key of this vault.")
        }
        guard current >= 1 else { throw VaultError(local: "no_vault_key", "This Mac holds no key of this vault.") }
        return try withKeyring(versions: 1 ... current) { ring throws(VaultError) in
            try body(Opener(vaultUID: vaultUID, ring: ring))
        }
    }

    /// Opens objects of one vault with a keyring lent by ``withOpener(_:)``.
    struct Opener {
        let vaultUID: Uid
        let ring: OpaquePointer

        func open(_ sealed: Data, objectUID: Uid) throws(VaultError) -> Data {
            let headerSize = Int(VL_VAULTFMT_HEADER_SIZE)
            guard sealed.count >= headerSize else {
                throw VaultError(status: VaultStatus.invalidArgument, message: "a sealed thumbnail")
            }
            var vaultBytes = vaultUID.bytes
            var objectBytes = objectUID.bytes
            var opener: OpaquePointer?
            let opened: Int32 = sealed.withUnsafeBytes { s in
                vaultBytes.withUnsafeMutableBufferPointer { v in
                    objectBytes.withUnsafeMutableBufferPointer { o in
                        var expect = vl_vaultfmt_expectation(kind: Int32(VL_VAULTFMT_KIND_FILE_CONTENT), vault_uid: v.baseAddress,
                                                             object_uid: o.baseAddress, generation: nil)
                        return vl_vaultfmt_opener_new(s.baseAddress?.assumingMemoryBound(to: UInt8.self), headerSize, &expect,
                                                      ring, UInt64(sealed.count), &opener)
                    }
                }
            }
            guard opened == VaultStatus.ok, let opener else { throw VaultError(status: opened, message: "a sealed thumbnail") }
            defer { vl_vaultfmt_opener_free(opener) }
            let collector = Collector()
            let ctx = Unmanaged.passUnretained(collector).toOpaque()
            let updated: Int32 = sealed.withUnsafeBytes { s in
                let rest = UnsafeRawBufferPointer(rebasing: s[headerSize...])
                return vl_vaultfmt_opener_update(opener, rest.baseAddress?.assumingMemoryBound(to: UInt8.self), rest.count,
                                                 Collector.sink, ctx)
            }
            guard updated == VaultStatus.ok else { throw VaultError(status: updated, message: "a sealed thumbnail") }
            let finished = vl_vaultfmt_opener_finish(opener)
            guard finished == VaultStatus.ok else { throw VaultError(status: finished, message: "a sealed thumbnail") }
            return collector.data
        }
    }

    /// A keyring holding the versions of `versions` this Mac has, for the duration of `body`. The key bytes pass through
    /// one buffer of this function's, wiped after each copy.
    private func withKeyring<T>(versions: ClosedRange<UInt32>,
                                _ body: (OpaquePointer) throws(VaultError) -> T) throws(VaultError) -> T {
        var ring: OpaquePointer?
        guard vl_vaultfmt_keyring_new(&ring) == VaultStatus.ok, let ring else {
            throw VaultError(status: VaultStatus.internalError, message: "a keyring")
        }
        defer { vl_vaultfmt_keyring_free(ring) }
        let raw = UnsafeMutableRawBufferPointer.allocate(byteCount: 32, alignment: 1)
        defer {
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.deallocate()
        }
        for version in versions where (try? keys.copyKey(version: version, into: raw)) == true {
            _ = vl_vaultfmt_keyring_add(ring, version, raw.baseAddress!.assumingMemoryBound(to: UInt8.self), 32)
            raw.initializeMemory(as: UInt8.self, repeating: 0)
        }
        return try body(ring)
    }

    /// A sink's bytes, appended.
    fileprivate final class Collector {
        var data = Data()

        static let sink: vl_vaultfmt_sink_fn = { ctx, bytes, length in
            let collector = Unmanaged<Collector>.fromOpaque(ctx!).takeUnretainedValue()
            if let bytes, length > 0 { collector.data.append(bytes, count: length) }
            return 0
        }
    }
}

extension Vault {
    /// What seals and opens this vault's derived data on this Mac (``DerivedSealer``): its uid and this Mac's keys.
    var derivedSealer: DerivedSealer { DerivedSealer(vaultUID: uid, keys: keysBox.keys) }
}
