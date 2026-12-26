import Darwin
import Foundation
import WorkspaceCore

struct BulkDirectoryItem {
    let name: String
    let kind: WorkspaceFileSystemItemKind
    let identity: WorkspaceFileSystemIdentity
    let modified: Date?
    let isHidden: Bool
    let needsMountStat: Bool
}

enum BulkAttrParser {
    static func attrList() -> attrlist {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        var common = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        common |= attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE)
        common |= attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS)
        common |= attrgroup_t(ATTR_CMN_FILEID) | attrgroup_t(ATTR_CMN_ERROR)
        list.commonattr = common
        list.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        return list
    }

    static func parse(_ buffer: [UInt8], count: Int, defaultDevice: UInt64) -> [BulkDirectoryItem] {
        var items: [BulkDirectoryItem] = []
        items.reserveCapacity(count)
        buffer.withUnsafeBytes { raw in
            var entryOffset = 0
            for _ in 0 ..< count {
                guard entryOffset + MemoryLayout<UInt32>.size <= raw.count else { break }
                let entryLength = Int(raw.loadUnaligned(fromByteOffset: entryOffset, as: UInt32.self))
                guard entryLength >= MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size,
                      entryOffset + entryLength <= raw.count
                else { break }
                if let parsed = parseEntry(
                    raw, offset: entryOffset, length: entryLength, defaultDevice: defaultDevice
                ) {
                    items.append(parsed)
                }
                entryOffset += entryLength
            }
        }
        return items
    }

    private static func parseEntry(
        _ raw: UnsafeRawBufferPointer, offset: Int, length: Int, defaultDevice: UInt64
    ) -> BulkDirectoryItem? {
        var cursor = offset + MemoryLayout<UInt32>.size
        let returned = raw.loadUnaligned(fromByteOffset: cursor, as: attribute_set_t.self)
        cursor += MemoryLayout<attribute_set_t>.size
        let common = returned.commonattr
        if (common & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
            let entryError = raw.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
            cursor += MemoryLayout<UInt32>.size
            if entryError != 0 { return nil }
        }
        guard (common & attrgroup_t(ATTR_CMN_NAME)) != 0,
              let name = readName(raw, refOffset: cursor, entryBounds: offset ..< (offset + length))
        else { return nil }
        cursor += MemoryLayout<attrreference_t>.size

        let device = readField(raw, mask: ATTR_CMN_DEVID, in: common, cursor: &cursor, as: dev_t.self)
            .map(DarwinFS.deviceID) ?? defaultDevice
        let kind = readObjType(raw, common: common, cursor: &cursor)
        let modified = readField(raw, mask: ATTR_CMN_MODTIME, in: common, cursor: &cursor, as: timespec.self)
            .map(date(from:))
        let bsdFlags = readField(raw, mask: ATTR_CMN_FLAGS, in: common, cursor: &cursor, as: UInt32.self) ?? 0
        let inode = readField(raw, mask: ATTR_CMN_FILEID, in: common, cursor: &cursor, as: UInt64.self) ?? 0
        let isMountPoint = (returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS)) != 0
            && (raw.loadUnaligned(fromByteOffset: cursor, as: UInt32.self) & UInt32(DIR_MNTSTATUS_MNTPOINT)) != 0
        return BulkDirectoryItem(
            name: name,
            kind: kind,
            identity: WorkspaceFileSystemIdentity(device: device, inode: inode),
            modified: modified,
            isHidden: name.utf8.first == 0x2E || (bsdFlags & UInt32(UF_HIDDEN)) != 0,
            needsMountStat: isMountPoint || (bsdFlags & UInt32(SF_FIRMLINK)) != 0
        )
    }

    private static func readField<T>(
        _ raw: UnsafeRawBufferPointer, mask: Int32, in common: attrgroup_t, cursor: inout Int, as type: T.Type
    ) -> T? {
        guard (common & attrgroup_t(mask)) != 0 else { return nil }
        let value = raw.loadUnaligned(fromByteOffset: cursor, as: type)
        cursor += MemoryLayout<T>.size
        return value
    }

    private static func readName(_ raw: UnsafeRawBufferPointer, refOffset: Int, entryBounds: Range<Int>) -> String? {
        let nameRef = raw.loadUnaligned(fromByteOffset: refOffset, as: attrreference_t.self)
        let start = refOffset + Int(nameRef.attr_dataoffset)
        let length = Int(nameRef.attr_length)
        guard start >= entryBounds.lowerBound, length > 0, start + length <= entryBounds.upperBound else { return nil }
        let bytes = UnsafeRawBufferPointer(rebasing: raw[start ..< (start + length)])
        let trimmed = bytes.last == 0 ? bytes.dropLast() : bytes[...]
        return String(bytes: trimmed, encoding: .utf8)
    }

    private static func readObjType(
        _ raw: UnsafeRawBufferPointer, common: attrgroup_t, cursor: inout Int
    ) -> WorkspaceFileSystemItemKind {
        guard let objType = readField(
            raw, mask: ATTR_CMN_OBJTYPE, in: common, cursor: &cursor, as: fsobj_type_t.self
        ) else {
            return .other
        }
        return switch Int32(objType) {
        case Int32(VREG.rawValue): .regularFile
        case Int32(VDIR.rawValue): .directory
        case Int32(VLNK.rawValue): .symbolicLink
        default: .other
        }
    }

    static func classify(name: String, isDirectory: Bool) -> WorkspaceFileKind {
        if isDirectory { return .directory }
        guard let ext = lowercasedExtension(of: name) else { return .other }
        if ext == "md" || ext == "markdown" { return .markdown }
        if ext == "mdx" { return .mdx }
        return imageExtensions.contains(ext) ? .image : .other
    }

    static func lowercasedExtension(of name: String) -> String? {
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: 0x2E), dot != utf8.startIndex else { return nil }
        let afterDot = utf8.index(after: dot)
        guard afterDot < utf8.endIndex else { return nil }
        return WorkspaceIgnoredDirectories.asciiLowercased(String(name[afterDot...]))
    }

    static func date(from ts: timespec) -> Date {
        Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000)
    }

    static func identityString(from expectation: WorkspaceItemMutationExpectation) -> String {
        let kind = switch expectation.kind {
        case .regularFile: "file"
        case .directory: "directory"
        case .symbolicLink: "symlink"
        case .other: "other"
        }
        return "fs:\(expectation.identity.device):\(expectation.identity.inode):\(kind)"
    }

    static let imageExtensions: Set<String> = [
        "apng", "avif", "gif", "heic", "heif", "jpeg", "jpg", "png", "svg", "tif", "tiff", "webp",
    ]
    static let knownPackageExtensions: Set<String> = [
        "app", "appex", "bundle", "doccarchive", "framework", "kext", "key", "mdimporter",
        "numbers", "pages", "pkg", "playground", "plugin", "prefpane", "qlgenerator",
        "rtfd", "saver", "scnassets", "wdgt", "xcassets", "xcodeproj", "xcworkspace",
    ]
}
