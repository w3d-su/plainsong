import Darwin

/// The `keepWarm` and `regionWalk` arms' walk (probe code only,
/// `docs/perf/2026-11-28-idle-first-keystroke.md`). It visits the heap regions the
/// compressor took during the idle (malloc, untagged, unnested shared-region data, Core
/// Animation, CoreUI, stacks) and, when `read`, loads one byte from each of their pages
/// that is this process's own compressible memory.
///
/// `MINCORE_INCORE` alone means resident in the machine, not mapped by this process: a
/// clean page of a mapped file or of the shared cache's data is resident when any process
/// uses it, and reading it maps it here, growing the resident size by memory that is
/// neither this process's footprint nor compressible. So the walk reads only pages
/// `mincore` reports resident and anonymous (`MINCORE_ANONYMOUS`), in regions whose share
/// mode is private or copy-on-write; it counts the other resident pages without reading them.
enum IdleProbeHeapWarmer {
    static let tags: Set<UInt32> = CompressedPageAttribution.mallocTags.union([
        0, UInt32(VM_MEMORY_MALLOC_LARGE), UInt32(VM_MEMORY_MALLOC_LARGE_REUSED), UInt32(VM_MEMORY_UNSHARED_PMAP),
        UInt32(VM_MEMORY_LAYERKIT), UInt32(VM_MEMORY_COREUI), UInt32(VM_MEMORY_STACK),
    ])

    /// Share modes whose anonymous pages belong to this process alone.
    static let privateShareModes: Set<UInt8> = [
        UInt8(SM_PRIVATE), UInt8(SM_COW), UInt8(SM_PRIVATE_ALIASED), UInt8(SM_LARGE_PAGE),
    ]

    struct Counts: Codable {
        /// Walks during the idle.
        var walks = 0
        /// Resident anonymous pages of private regions: read by `keepWarm`, only queried
        /// by `regionWalk`.
        var anonymousPages = 0
        /// Resident pages that are file-backed or in shared regions, never read.
        var otherResidentPages = 0
        /// Pages whose residency query or read failed.
        var failedPages = 0
        /// Time spent walking, and the time from the end of the last walk to the end of
        /// the idle (the whole idle when it was too short for a walk). The keystroke starts
        /// a little later still: the final sleep overshoots, and the counters are read.
        var milliseconds = 0.0
        var quietMilliseconds: Double?

        mutating func add(_ other: Counts) {
            walks += other.walks
            anonymousPages += other.anonymousPages
            otherResidentPages += other.otherResidentPages
            failedPages += other.failedPages
            milliseconds += other.milliseconds
        }
    }

    static func walk(read: Bool) -> Counts {
        let pageSize = CompressedPageAttribution.pageSize
        var counts = Counts(walks: 1)
        var sum: UInt64 = 0
        var address: mach_vm_address_t = 0
        var size: mach_vm_size_t = 0
        var depth: natural_t = 0
        var vector = [CChar](repeating: 0, count: 4096)
        let anonymousResident = MINCORE_INCORE | MINCORE_ANONYMOUS
        while true {
            var info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size
            )
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                    mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { break }
            if info.is_submap != 0 {
                depth += 1
                continue
            }
            if tags.contains(info.user_tag), info.protection & VM_PROT_READ != 0, info.pages_resident > 0 {
                if !privateShareModes.contains(info.share_mode) {
                    counts.otherResidentPages += Int(info.pages_resident)
                    address += size
                    continue
                }
                var start = UInt(address)
                let end = UInt(address + size)
                while start < end {
                    let length = min(end - start, UInt(vector.count) * pageSize)
                    let pages = Int(length / pageSize)
                    if mincore(UnsafeRawPointer(bitPattern: start), Int(length), &vector) != 0 {
                        counts.failedPages += pages
                    } else {
                        for index in 0 ..< pages {
                            let flags = Int32(UInt8(bitPattern: vector[index]))
                            guard flags & MINCORE_INCORE != 0 else { continue }
                            guard flags & anonymousResident == anonymousResident else {
                                counts.otherResidentPages += 1
                                continue
                            }
                            counts.anonymousPages += 1
                            let page = mach_vm_address_t(start + UInt(index) * pageSize)
                            sum &+= page
                            guard read else { continue }
                            var byte: UInt8 = 0
                            if IdleProbeProcessor.read(at: page, into: &byte) {
                                sum &+= UInt64(byte)
                            } else {
                                counts.failedPages += 1
                            }
                        }
                    }
                    start += length
                }
            }
            address += size
        }
        IdleProbeProcessor.blackHole &+= sum
        return counts
    }
}
