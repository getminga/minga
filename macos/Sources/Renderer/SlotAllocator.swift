/// Pure slot allocation and cache management for the line texture atlas.
///
/// Manages key-to-slot mapping, content hash caching, LRU eviction, and
/// UV coordinate computation. No Metal dependency; fully unit-testable.
///
/// `LineTextureAtlas` wraps this with an `MTLTexture` for actual GPU uploads.

import simd

/// Unstyled gutter strings are drawn with one face and one ink. The atlas
/// itself is replaced with the primary font, weight, ligatures or backing scale.
package struct GutterRaster: Hashable {
    package enum Face: Hashable { case regular, bold, italic }

    package let text: String
    package let fg: UInt32
    package let face: Face
    package let maxPixelWidth: Int

    // CoreText consumes the original code units. Swift String equality alone
    // would also match canonically equivalent spellings of an annotation.
    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fg == rhs.fg && lhs.face == rhs.face && lhs.maxPixelWidth == rhs.maxPixelWidth
            && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

/// Every entry belongs to a pane for full-refresh invalidation. Only the
/// content that actually owns a row or an object uses its ID as a key.
package enum AtlasKey: Hashable {
    case bufferRow(windowId: UInt16, rowId: UInt64)
    case gutterText(windowId: UInt16, raster: GutterRaster)
    case gutterTwist(windowId: UInt16, variant: UInt64, shared: Bool)
    case lineAnnotation(windowId: UInt16, row: UInt16, subIndex: UInt16)
    case inlineObjectIcon(windowId: UInt16, icon: UInt64)
    case inlineObjectLabel(windowId: UInt16, objectId: UInt32, onCursor: Bool)
    case inlineObjectThumbnail(windowId: UInt16, objectId: UInt32)
    case markedText(windowId: UInt16)

    var windowId: UInt16 {
        switch self {
        case .bufferRow(let id, _), .gutterText(let id, _), .gutterTwist(let id, _, _),
             .lineAnnotation(let id, _, _), .inlineObjectIcon(let id, _), .inlineObjectLabel(let id, _, _),
             .inlineObjectThumbnail(let id, _), .markedText(let id):
            id
        }
    }
}

/// Metadata for one slot in the atlas.
package struct AtlasSlot: Equatable {
    package var contentHash: Int = 0
    package var pixelWidth: Int = 0
    package var lastWrittenFrame: UInt64 = 0
    /// The cache key that currently owns this slot, or nil if the slot is free.
    package var ownerKey: AtlasKey? = nil
}

/// Reason an atlas key needs rasterization and upload.
package enum MissReason: Equatable {
    /// The key was not present in the atlas.
    case newKey
    /// The key was present, but its content hash changed.
    case hashChanged
    /// The atlas was full and the least-recently-used key was evicted.
    case evicted(oldKey: AtlasKey)
}

/// Result of a slot lookup or reservation request.
package enum LookupResult: Equatable {
    /// Cache hit: the slot already contains the right content.
    case hit(slotIndex: Int)
    /// Cache miss: the slot is reserved and needs new content uploaded.
    case reserved(slotIndex: Int, reason: MissReason)
    /// No free slots or victims outside the current draw.
    case full
}

package struct SlotAllocator: Equatable {
    /// Per-slot metadata.
    private var slots: [AtlasSlot] = []

    /// Maps cache keys to slot indices.
    private var keyToSlot: [AtlasKey: Int] = [:]

    /// Free slot indices.
    private var freeSlots: [Int] = []

    /// Current frame counter for LRU tracking.
    private var frameCounter: UInt64 = 0

    /// Current capacity.
    package private(set) var capacity: Int = 0

    /// Number of occupied slots.
    package var occupiedCount: Int { capacity - freeSlots.count }

    /// Initialize with zero capacity. Call `ensureCapacity` before use.
    package init() {}

    /// Grow capacity if needed. Never shrinks. Preserves existing slots.
    package mutating func ensureCapacity(maxSlots: Int) {
        guard maxSlots > capacity else { return }

        let oldCount = capacity
        capacity = maxSlots
        slots.append(contentsOf: Array(repeating: AtlasSlot(), count: maxSlots - oldCount))
        // New slots are free, added in reverse order for LIFO allocation.
        freeSlots.append(contentsOf: ((oldCount)..<maxSlots).reversed())
    }

    /// Advance frame counter.
    package mutating func beginFrame() {
        frameCounter += 1
    }

    /// Look up an existing slot or reserve one upload slot for the given key and content hash.
    ///
    /// - `.hit`: slot is cached with matching hash. No upload needed.
    /// - `.reserved(.hashChanged)`: existing key reused its slot with new content. Upload needed.
    /// - `.reserved(.newKey)`: new key took a free slot. Upload needed.
    /// - `.reserved(.evicted)`: an old key was evicted to make room. Upload needed.
    /// - `.full`: no capacity, or every slot is referenced by this frame.
    package mutating func lookupOrReserve(key: AtlasKey, contentHash: Int) -> LookupResult {
        lookupOrReserveCountingEvictionScan(key: key, contentHash: contentHash).result
    }

    /// Performs `lookupOrReserve` and also reports how many slots eviction inspected.
    ///
    /// The count is 0 when no eviction was needed and the slot count when one was.
    /// Tests use it to prove that evicting from a full atlas is one linear pass.
    package mutating func lookupOrReserveCountingEvictionScan(
        key: AtlasKey, contentHash: Int
    ) -> (result: LookupResult, slotsScanned: Int) {
        if let slotIndex = keyToSlot[key] {
            slots[slotIndex].lastWrittenFrame = frameCounter
            if slots[slotIndex].pixelWidth > 0, slots[slotIndex].contentHash == contentHash {
                return (.hit(slotIndex: slotIndex), 0)
            }
            return (.reserved(slotIndex: slotIndex, reason: .hashChanged), 0)
        }

        if let free = freeSlots.popLast() {
            keyToSlot[key] = free
            slots[free].lastWrittenFrame = frameCounter
            slots[free].ownerKey = key
            return (.reserved(slotIndex: free, reason: .newKey), 0)
        }

        let eviction = evictOldest()
        guard let (evictIndex, evictedKey) = eviction.victim else {
            return (.full, eviction.slotsScanned)
        }
        keyToSlot[key] = evictIndex
        // A reservation is not a hit until the upload succeeds, even if an
        // unrenderable glyph leaves the previous owner's bytes in the slot.
        slots[evictIndex] = AtlasSlot(lastWrittenFrame: frameCounter, ownerKey: key)
        return (.reserved(slotIndex: evictIndex, reason: .evicted(oldKey: evictedKey)), eviction.slotsScanned)
    }

    /// Mark a slot as successfully uploaded with the given hash and width.
    package mutating func markUploaded(slotIndex: Int, contentHash: Int, pixelWidth: Int) {
        guard slotIndex < slots.count else { return }
        slots[slotIndex].contentHash = contentHash
        slots[slotIndex].pixelWidth = pixelWidth
        slots[slotIndex].lastWrittenFrame = frameCounter
    }

    /// Get the pixel width of a cached slot (for UV computation).
    package func pixelWidth(forSlot slotIndex: Int) -> Int {
        guard slotIndex < slots.count else { return 0 }
        return slots[slotIndex].pixelWidth
    }

    /// Compute UV origin and size for a slot.
    ///
    /// - Parameters:
    ///   - slotIndex: Slot index in the atlas.
    ///   - pixelWidth: Actual content width.
    ///   - slotHeight: Height of each slot in pixels.
    ///   - atlasWidth: Total atlas width in pixels.
    ///   - atlasHeight: Total atlas height in pixels.
    package static func uvForSlot(_ slotIndex: Int, pixelWidth: Int,
                          slotHeight: Int, atlasWidth: Int,
                          atlasHeight: Int) -> (SIMD2<Float>, SIMD2<Float>) {
        let aw = Float(atlasWidth)
        let ah = Float(atlasHeight)
        guard aw > 0, ah > 0 else { return (.zero, SIMD2<Float>(1, 1)) }

        let origin = SIMD2<Float>(0, Float(slotIndex * slotHeight) / ah)
        let size = SIMD2<Float>(
            pixelWidth > 0 ? Float(pixelWidth) / aw : 0,
            Float(slotHeight) / ah
        )
        return (origin, size)
    }

    /// Clear all slots. Capacity is preserved.
    package mutating func invalidateAll() {
        for i in 0..<slots.count {
            slots[i].contentHash = 0
            slots[i].pixelWidth = 0
            slots[i].ownerKey = nil
        }
        keyToSlot.removeAll(keepingCapacity: true)
        freeSlots = Array((0..<capacity).reversed())
    }

    /// Clear slots belonging to one window. Capacity and unrelated window slots are preserved.
    package mutating func invalidateWindow(_ windowId: UInt16) {
        let removed = keyToSlot.filter { key, _slotIndex in key.windowId == windowId }
        guard !removed.isEmpty else { return }

        for slotIndex in removed.values {
            slots[slotIndex].contentHash = 0
            slots[slotIndex].pixelWidth = 0
            slots[slotIndex].ownerKey = nil
            freeSlots.append(slotIndex)
        }

        for key in removed.keys {
            keyToSlot.removeValue(forKey: key)
        }
    }

    // MARK: - Private

    /// Frees the least recently written occupied slot in one pass over the slots.
    /// Ties go to the lowest slot index. `slotsScanned` counts the slots inspected.
    private mutating func evictOldest() -> (victim: (index: Int, key: AtlasKey)?, slotsScanned: Int) {
        // Quads already encoded for this draw must keep their texture.
        var oldestFrame = frameCounter
        var oldestIndex = -1
        var slotsScanned = 0

        for (i, slot) in slots.enumerated() {
            slotsScanned += 1
            if slot.ownerKey != nil, slot.lastWrittenFrame < oldestFrame {
                oldestFrame = slot.lastWrittenFrame
                oldestIndex = i
            }
        }

        guard oldestIndex >= 0, let oldKey = slots[oldestIndex].ownerKey else {
            return (nil, slotsScanned)
        }
        keyToSlot.removeValue(forKey: oldKey)
        slots[oldestIndex].ownerKey = nil
        return ((oldestIndex, oldKey), slotsScanned)
    }
}
