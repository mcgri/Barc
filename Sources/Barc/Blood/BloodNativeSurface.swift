import AppKit
import CoreGraphics
import Darwin
import Foundation
import Metal
import os

/// Metadata for a single raw-pixel frame published by Blood into shared memory.
struct BloodNativeSurfaceFrame: Equatable, Sendable {
    let generation: UInt64
    let slot: Int
    let sequence: UInt64
    let pixelWidth: Int
    let pixelHeight: Int
    let rowBytes: Int
    let backingScale: CGFloat
    let scrollX: CGFloat
    let scrollY: CGFloat
    let timestamp: Double

    var logicalSize: NSSize {
        let scale = max(1.0, backingScale)
        return NSSize(
            width: CGFloat(pixelWidth) / scale,
            height: CGFloat(pixelHeight) / scale
        )
    }
}

/// Active GPU read lease for one shared-memory slot.
///
/// While leased, the corresponding bit in the shared header's `in_flight_mask`
/// stays set so the Blood page process never overwrites the slot while Metal
/// is sampling it. Calling `release()` (or letting the lease deallocate) clears
/// the bit cleanly.
final class BloodNativeSlotLease: @unchecked Sendable {
    let slot: Int
    let sequence: UInt64
    let pixelWidth: Int
    let pixelHeight: Int
    let rowBytes: Int
    let backingScale: CGFloat
    let texture: MTLTexture

    private let onRelease: @Sendable () -> Void
    private let stateLock = OSAllocatedUnfairLock(initialState: false)

    init(
        slot: Int,
        sequence: UInt64,
        pixelWidth: Int,
        pixelHeight: Int,
        rowBytes: Int,
        backingScale: CGFloat,
        texture: MTLTexture,
        onRelease: @escaping @Sendable () -> Void
    ) {
        self.slot = slot
        self.sequence = sequence
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.rowBytes = rowBytes
        self.backingScale = backingScale
        self.texture = texture
        self.onRelease = onRelease
    }

    func release() {
        let shouldRun = stateLock.withLock { released -> Bool in
            if released { return false }
            released = true
            return true
        }
        if shouldRun {
            onRelease()
        }
    }

    deinit {
        release()
    }
}

/// Triple-buffered shared-memory raw pixel surface shared between a Barc
/// windowed Blood tab and its isolated Blood Browser page process.
///
/// Layout matches `BarcSurfaceHeader` in `barc_surface.c` byte-for-byte:
/// - Page-aligned 16 KiB header followed by 3 page-aligned raw pixel slots.
/// - Rows are aligned to >=256 bytes (and Metal's `minimumLinearTextureAlignment`)
///   so Apple Silicon unified memory can wrap the `mmap` directly via
///   `MTLDevice.makeBuffer(bytesNoCopy:)` and `MTLBuffer.makeTexture(...)`
///   with zero pixel copies and zero PNG/base64 serialization.
final class BloodNativeSurface: @unchecked Sendable {
    enum Layout {
        static let magic: UInt64 = 0x3146_5255_5343_5242 // "BRCSURF1" LE
        static let version: UInt32 = 1
        static let slotCount: Int = 3
        static let headerBytes: Int = 16_384
        static let rowAlignment: Int = 256
        static let maxDimension: Int = 4_096
        static let pixelFormatRGBA8Premultiplied: UInt32 = 1

        // Exact byte offsets matching `BarcSurfaceHeader` in `barc_surface.c`.
        static let offMagic = 0
        static let offVersion = 8
        static let offSlotCount = 12
        static let offToken = 16
        static let offMaxWidth = 24
        static let offMaxHeight = 28
        static let offSlotStride = 32
        static let offPixelFormat = 36
        static let offSlotOffsets = 40      // 3 * UInt64
        static let offSlotByteSize = 64
        static let offSlotSeq = 72          // 3 * UInt64
        static let offSlotWidth = 96        // 3 * UInt32
        static let offSlotHeight = 108      // 3 * UInt32
        static let offSlotRowBytes = 120    // 3 * UInt32
        static let offSlotScale = 132       // 3 * Float
        static let offSlotScrollX = 144     // 3 * Float
        static let offSlotScrollY = 156     // 3 * Float
        static let offSlotTimeNS = 168      // 3 * UInt64
        static let offLatestSlot = 192      // atomic UInt32
        static let offInFlightMask = 196    // atomic UInt32
        static let offPublishedSeq = 200    // atomic UInt64
        static let offFramesDropped = 208   // atomic UInt64
        static let offGeneration = 216      // UInt64
        static let headerStructSize = 224
    }

    enum SurfaceError: Error, LocalizedError {
        case invalidDimensions(width: Int, height: Int)
        case directoryCreationFailed(String)
        case openFailed(Int32)
        case truncateFailed(Int32)
        case mapFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidDimensions(let w, let h):
                return "Invalid native Blood surface dimensions \(w)x\(h)."
            case .directoryCreationFailed(let path):
                return "Could not prepare Blood native surface directory at \(path)."
            case .openFailed(let err):
                return "Could not create Blood shared-memory surface (errno \(err))."
            case .truncateFailed(let err):
                return "Could not size Blood shared-memory surface (errno \(err))."
            case .mapFailed(let err):
                return "Could not map Blood shared-memory surface (errno \(err))."
            }
        }
    }

    let fileURL: URL
    let token: UInt64
    let generation: UInt64
    let maxWidth: Int
    let maxHeight: Int
    let slotStride: Int
    let slotByteSize: Int
    let totalByteSize: Int
    let slotOffsets: [Int]

    private let lock = OSAllocatedUnfairLock()
    private var baseAddress: UnsafeMutableRawPointer?
    private var metalBuffer: MTLBuffer?
    private var unlinked = false
    private var closed = false
    private var inFlightCounts: [Int] = [0, 0, 0]

    init(
        cacheDirectory: URL,
        tabID: UUID,
        generation: UInt64,
        pixelWidth: Int,
        pixelHeight: Int,
        metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    ) throws {
        let clampedW = max(64, min(Layout.maxDimension, Self.alignUp(pixelWidth, to: 128)))
        let clampedH = max(64, min(Layout.maxDimension, Self.alignUp(pixelHeight, to: 128)))
        guard clampedW >= 64, clampedH >= 64, clampedW <= Layout.maxDimension, clampedH <= Layout.maxDimension else {
            throw SurfaceError.invalidDimensions(width: pixelWidth, height: pixelHeight)
        }

        let resolvedCache = try BloodSandboxProfile.prepareCacheDirectory(cacheDirectory)
        let surfacesDir = resolvedCache.appending(path: "surfaces", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(
                at: surfacesDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw SurfaceError.directoryCreationFailed(surfacesDir.path)
        }

        let linearAlign = max(
            Layout.rowAlignment,
            metalDevice?.minimumLinearTextureAlignment(for: .rgba8Unorm) ?? Layout.rowAlignment
        )
        let stride = Self.alignUp(clampedW * 4, to: linearAlign)
        let pageSize = max(Layout.headerBytes, Int(getpagesize()))
        let slotSize = Self.alignUp(stride * clampedH, to: pageSize)
        let offsets = (0..<Layout.slotCount).map { Layout.headerBytes + $0 * slotSize }
        let total = Self.alignUp(Layout.headerBytes + Layout.slotCount * slotSize, to: pageSize)

        let nonce = Self.randomToken()
        let filename = "blood-\(tabID.uuidString.lowercased())-g\(generation)-\(String(nonce & 0xFFFF, radix: 16)).shm"
        let url = surfacesDir.appending(path: filename, directoryHint: .notDirectory)

        let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw SurfaceError.openFailed(errno)
        }

        if ftruncate(fd, off_t(total)) != 0 {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(url.path)
            throw SurfaceError.truncateFailed(err)
        }

        let mapped = mmap(nil, total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        let mapErr = errno
        Darwin.close(fd)
        guard mapped != MAP_FAILED, let base = mapped else {
            _ = Darwin.unlink(url.path)
            throw SurfaceError.mapFailed(mapErr)
        }

        // Zero header page so all metadata and atomic counters begin cleanly at 0.
        memset(base, 0, Layout.headerBytes)

        base.storeBytes(of: Layout.magic, toByteOffset: Layout.offMagic, as: UInt64.self)
        base.storeBytes(of: Layout.version, toByteOffset: Layout.offVersion, as: UInt32.self)
        base.storeBytes(of: UInt32(Layout.slotCount), toByteOffset: Layout.offSlotCount, as: UInt32.self)
        base.storeBytes(of: nonce, toByteOffset: Layout.offToken, as: UInt64.self)
        base.storeBytes(of: UInt32(clampedW), toByteOffset: Layout.offMaxWidth, as: UInt32.self)
        base.storeBytes(of: UInt32(clampedH), toByteOffset: Layout.offMaxHeight, as: UInt32.self)
        base.storeBytes(of: UInt32(stride), toByteOffset: Layout.offSlotStride, as: UInt32.self)
        base.storeBytes(of: Layout.pixelFormatRGBA8Premultiplied, toByteOffset: Layout.offPixelFormat, as: UInt32.self)
        for i in 0..<Layout.slotCount {
            base.storeBytes(of: UInt64(offsets[i]), toByteOffset: Layout.offSlotOffsets + i * 8, as: UInt64.self)
        }
        base.storeBytes(of: UInt64(slotSize), toByteOffset: Layout.offSlotByteSize, as: UInt64.self)
        base.storeBytes(of: UInt32.max, toByteOffset: Layout.offLatestSlot, as: UInt32.self)
        base.storeBytes(of: UInt32(0), toByteOffset: Layout.offInFlightMask, as: UInt32.self)
        base.storeBytes(of: UInt64(0), toByteOffset: Layout.offPublishedSeq, as: UInt64.self)
        base.storeBytes(of: UInt64(0), toByteOffset: Layout.offFramesDropped, as: UInt64.self)
        base.storeBytes(of: generation, toByteOffset: Layout.offGeneration, as: UInt64.self)

        self.fileURL = url
        self.token = nonce
        self.generation = generation
        self.maxWidth = clampedW
        self.maxHeight = clampedH
        self.slotStride = stride
        self.slotByteSize = slotSize
        self.totalByteSize = total
        self.slotOffsets = offsets
        self.baseAddress = base

        if let metalDevice {
            self.metalBuffer = metalDevice.makeBuffer(
                bytesNoCopy: base,
                length: total,
                options: .storageModeShared,
                deallocator: nil
            )
        }
    }

    deinit {
        close()
    }

    var tokenString: String {
        String(token)
    }

    var isClosed: Bool {
        lock.withLock { closed }
    }

    var hasZeroCopyMetalBuffer: Bool {
        lock.withLock { metalBuffer != nil && !closed }
    }

    func canFit(pixelWidth: Int, pixelHeight: Int) -> Bool {
        pixelWidth > 0 && pixelHeight > 0 && pixelWidth <= maxWidth && pixelHeight <= maxHeight
    }

    /// Removes the backing file path from the filesystem once the Blood page
    /// process has mapped it. Both processes retain coherent access to the
    /// underlying VM object until unmapped or exited, leaving zero leaked files.
    func unlinkBackingFile() {
        let shouldUnlink = lock.withLock { () -> Bool in
            if unlinked { return false }
            unlinked = true
            return true
        }
        if shouldUnlink {
            _ = Darwin.unlink(fileURL.path)
        }
    }

    /// Acquires a zero-copy `MTLTexture` lease for a published slot, marking
    /// the slot in-flight in the shared header so the engine cannot overwrite it
    /// until the GPU completes.
    func acquireMetalLease(for frame: BloodNativeSurfaceFrame) -> BloodNativeSlotLease? {
        guard frame.generation == generation,
              frame.slot >= 0, frame.slot < Layout.slotCount else {
            return nil
        }

        let slot = frame.slot
        let acquired: (MTLBuffer, Int, Int, Int, CGFloat, UInt64)? = lock.withLockUnchecked {
            guard !closed, let base = baseAddress, let buffer = metalBuffer else {
                return nil
            }
            // Pin slot in `in_flight_mask` before reading slot metadata/pixels.
            inFlightCounts[slot] += 1
            writeInFlightMaskLocked(base: base)

            let slotSeq = base.load(fromByteOffset: Layout.offSlotSeq + slot * 8, as: UInt64.self)
            let w = Int(base.load(fromByteOffset: Layout.offSlotWidth + slot * 4, as: UInt32.self))
            let h = Int(base.load(fromByteOffset: Layout.offSlotHeight + slot * 4, as: UInt32.self))
            let rowBytes = Int(base.load(fromByteOffset: Layout.offSlotRowBytes + slot * 4, as: UInt32.self))
            let scale = CGFloat(base.load(fromByteOffset: Layout.offSlotScale + slot * 4, as: Float.self))

            guard slotSeq > 0,
                  w > 0, w <= maxWidth,
                  h > 0, h <= maxHeight,
                  rowBytes >= w * 4,
                  rowBytes * h <= slotByteSize else {
                inFlightCounts[slot] -= 1
                writeInFlightMaskLocked(base: base)
                return nil
            }
            return (buffer, w, h, rowBytes, max(1.0, scale), slotSeq)
        }

        guard let (buffer, w, h, rowBytes, scale, seq) = acquired else {
            return nil
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared

        guard let texture = buffer.makeTexture(
            descriptor: descriptor,
            offset: slotOffsets[slot],
            bytesPerRow: rowBytes
        ) else {
            releaseSlotPin(slot)
            return nil
        }

        return BloodNativeSlotLease(
            slot: slot,
            sequence: seq,
            pixelWidth: w,
            pixelHeight: h,
            rowBytes: rowBytes,
            backingScale: scale,
            texture: texture,
            onRelease: { [weak self] in
                self?.releaseSlotPin(slot)
            }
        )
    }

    /// Reads the latest frame metadata directly from shared memory.
    func readLatestFrameMetadata() -> BloodNativeSurfaceFrame? {
        lock.withLock {
            guard !closed, let base = baseAddress else { return nil }
            let latest = Int(base.load(fromByteOffset: Layout.offLatestSlot, as: UInt32.self))
            guard latest >= 0, latest < Layout.slotCount else { return nil }
            let seq = base.load(fromByteOffset: Layout.offSlotSeq + latest * 8, as: UInt64.self)
            let w = Int(base.load(fromByteOffset: Layout.offSlotWidth + latest * 4, as: UInt32.self))
            let h = Int(base.load(fromByteOffset: Layout.offSlotHeight + latest * 4, as: UInt32.self))
            let rowBytes = Int(base.load(fromByteOffset: Layout.offSlotRowBytes + latest * 4, as: UInt32.self))
            let scale = CGFloat(base.load(fromByteOffset: Layout.offSlotScale + latest * 4, as: Float.self))
            let scrollX = CGFloat(base.load(fromByteOffset: Layout.offSlotScrollX + latest * 4, as: Float.self))
            let scrollY = CGFloat(base.load(fromByteOffset: Layout.offSlotScrollY + latest * 4, as: Float.self))
            let timeNS = base.load(fromByteOffset: Layout.offSlotTimeNS + latest * 8, as: UInt64.self)
            guard seq > 0, w > 0, h > 0, rowBytes >= w * 4 else { return nil }
            return BloodNativeSurfaceFrame(
                generation: generation,
                slot: latest,
                sequence: seq,
                pixelWidth: w,
                pixelHeight: h,
                rowBytes: rowBytes,
                backingScale: max(1.0, scale),
                scrollX: scrollX,
                scrollY: scrollY,
                timestamp: Double(timeNS) / 1_000_000_000.0
            )
        }
    }

    /// On-demand CPU snapshot directly from the already-mapped raw RGBA8 slot
    /// (used only for tab thumbnails / compatibility probes, never for live display).
    func makeSnapshotImage(slot requestedSlot: Int? = nil) -> NSImage? {
        let copyInfo: (Data, Int, Int, Int, CGFloat)? = lock.withLock {
            guard !closed, let base = baseAddress else { return nil }
            let slot: Int
            if let requestedSlot, requestedSlot >= 0, requestedSlot < Layout.slotCount {
                slot = requestedSlot
            } else {
                let latest = Int(base.load(fromByteOffset: Layout.offLatestSlot, as: UInt32.self))
                guard latest >= 0, latest < Layout.slotCount else { return nil }
                slot = latest
            }

            inFlightCounts[slot] += 1
            writeInFlightMaskLocked(base: base)
            defer {
                inFlightCounts[slot] -= 1
                writeInFlightMaskLocked(base: base)
            }

            let seq = base.load(fromByteOffset: Layout.offSlotSeq + slot * 8, as: UInt64.self)
            let w = Int(base.load(fromByteOffset: Layout.offSlotWidth + slot * 4, as: UInt32.self))
            let h = Int(base.load(fromByteOffset: Layout.offSlotHeight + slot * 4, as: UInt32.self))
            let rowBytes = Int(base.load(fromByteOffset: Layout.offSlotRowBytes + slot * 4, as: UInt32.self))
            let scale = max(1.0, CGFloat(base.load(fromByteOffset: Layout.offSlotScale + slot * 4, as: Float.self)))

            guard seq > 0, w > 0, h > 0, w <= maxWidth, h <= maxHeight,
                  rowBytes >= w * 4, rowBytes * h <= slotByteSize else {
                return nil
            }
            let src = base.advanced(by: slotOffsets[slot])
            let data = Data(bytes: src, count: rowBytes * h)
            return (data, w, h, rowBytes, scale)
        }

        guard let (data, w, h, rowBytes, scale) = copyInfo,
              let provider = CGDataProvider(data: data as CFData) else {
            return nil
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            .union(.byteOrder32Big)
        guard let cgImage = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: rowBytes,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }

        let logicalSize = NSSize(width: CGFloat(w) / scale, height: CGFloat(h) / scale)
        return NSImage(cgImage: cgImage, size: logicalSize)
    }

    /// Reads an RGBA pixel from the given slot (for tests & verification).
    func samplePixel(slot: Int, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        lock.withLock {
            guard !closed, let base = baseAddress,
                  slot >= 0, slot < Layout.slotCount else { return nil }
            let w = Int(base.load(fromByteOffset: Layout.offSlotWidth + slot * 4, as: UInt32.self))
            let h = Int(base.load(fromByteOffset: Layout.offSlotHeight + slot * 4, as: UInt32.self))
            let rowBytes = Int(base.load(fromByteOffset: Layout.offSlotRowBytes + slot * 4, as: UInt32.self))
            guard x >= 0, y >= 0, x < w, y < h, rowBytes * h <= slotByteSize else { return nil }
            let offset = slotOffsets[slot] + y * rowBytes + x * 4
            return (
                base.load(fromByteOffset: offset + 0, as: UInt8.self),
                base.load(fromByteOffset: offset + 1, as: UInt8.self),
                base.load(fromByteOffset: offset + 2, as: UInt8.self),
                base.load(fromByteOffset: offset + 3, as: UInt8.self)
            )
        }
    }

    func close() {
        let (ptr, size, shouldUnlink): (UnsafeMutableRawPointer?, Int, Bool) = lock.withLockUnchecked {
            if closed { return (nil, 0, false) }
            closed = true
            let base = baseAddress
            baseAddress = nil
            metalBuffer = nil
            let needUnlink = !unlinked
            unlinked = true
            return (base, totalByteSize, needUnlink)
        }
        if shouldUnlink {
            _ = Darwin.unlink(fileURL.path)
        }
        if let ptr, size > 0 {
            _ = munmap(ptr, size)
        }
    }

    /// Removes any leftover `.shm` surface files inside `<cacheDir>/surfaces/`.
    static func cleanupSurfaceFiles(in cacheDirectory: URL) {
        let surfacesDir = cacheDirectory.appending(path: "surfaces", directoryHint: .isDirectory)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: surfacesDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for item in items where item.pathExtension == "shm" {
            _ = Darwin.unlink(item.path)
        }
    }

    private func releaseSlotPin(_ slot: Int) {
        lock.withLock {
            guard !closed, let base = baseAddress, slot >= 0, slot < Layout.slotCount else { return }
            if inFlightCounts[slot] > 0 {
                inFlightCounts[slot] -= 1
                writeInFlightMaskLocked(base: base)
            }
        }
    }

    private func writeInFlightMaskLocked(base: UnsafeMutableRawPointer) {
        var mask: UInt32 = 0
        for i in 0..<Layout.slotCount where inFlightCounts[i] > 0 {
            mask |= (1 << UInt32(i))
        }
        base.storeBytes(of: mask, toByteOffset: Layout.offInFlightMask, as: UInt32.self)
    }

    private static func alignUp(_ value: Int, to alignment: Int) -> Int {
        guard alignment > 1 else { return value }
        return ((value + alignment - 1) / alignment) * alignment
    }

    private static func randomToken() -> UInt64 {
        var value: UInt64 = 0
        let status = withUnsafeMutableBytes(of: &value) { buf in
            SecRandomCopyBytes(kSecRandomDefault, buf.count, buf.baseAddress!)
        }
        if status != errSecSuccess || value == 0 {
            value = UInt64.random(in: 1...UInt64.max)
        }
        return value
    }
}
