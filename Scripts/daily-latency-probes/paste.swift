import AppKit
import ImageIO

let app = NSApplication.shared
for (width, height) in [(1280, 720), (2560, 1440), (3840, 2160)] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB,
                                  bytesPerRow: width * 4, bitsPerPixel: 32)!
    let bytes = bitmap.bitmapData!
    for row in 0 ..< height {
        for column in 0 ..< width {
            let offset = row * bitmap.bytesPerRow + column * 4
            bytes[offset] = UInt8(truncatingIfNeeded: column)
            bytes[offset + 1] = UInt8(truncatingIfNeeded: row)
            bytes[offset + 2] = UInt8(truncatingIfNeeded: row + column)
            bytes[offset + 3] = 255
        }
    }
    let board = NSPasteboard.withUniqueName()
    let tiff = bitmap.tiffRepresentation!
    board.declareTypes([.tiff], owner: nil)
    precondition(board.setData(tiff, forType: .tiff))
    for version in 0 ..< 6 {
        autoreleasepool {
            let start = ProcessInfo.processInfo.systemUptime
            precondition(board.data(forType: .png) == nil)
            #if BASELINE
                let source = NSImage(pasteboard: board)!.tiffRepresentation!
            #else
                let source = board.data(forType: .tiff)!
                let metadata = CGImageSourceCreateWithData(source as CFData, nil)!
                precondition(CGImageSourceCopyPropertiesAtIndex(metadata, 0, nil) != nil)
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            #endif
            let intermediate = NSBitmapImageRep(data: source)!
            let png = intermediate.representation(using: .png, properties: [:])!
            #if BASELINE
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            #endif
            precondition(png.count > 8)
            if version > 0 { print(String(format: "%dx%d %d %.2f ms", width, height, version, elapsed)) }
        }
    }
    board.releaseGlobally()
}
