import AppKit
import UniformTypeIdentifiers

// iOS 图标不能有透明区域：把 macOS 图标铺在同色的底上，输出不带透明通道的 1024×1024 PNG。
// 用法：swift scripts/make-ios-icon.swift assets/icon.png iOS/LockgateMobile/Assets.xcassets/AppIcon.appiconset/icon-1024.png
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 3 else { fail("用法：make-ios-icon.swift <macOS 图标> <输出 PNG>") }
guard let source = NSImage(contentsOfFile: arguments[1])?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fail("无法读取 \(arguments[1])")
}
let size = 1024
guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { fail("无法创建画布") }
let canvas = CGRect(x: 0, y: 0, width: size, height: size)
// 底色取自图标底板靠近上边缘的一点，铺满后与底板无缝衔接。
guard let paper = NSBitmapImageRep(cgImage: source).colorAt(x: source.width / 2, y: source.height / 12)?.cgColor else {
    fail("无法读取图标底色")
}
context.setFillColor(paper)
context.fill(canvas)
// macOS 图标四周留了边距；放大一些，让图案在 iOS 的满版图标里大小合适。
let inset = -CGFloat(size) * 0.06
context.interpolationQuality = .high
context.draw(source, in: canvas.insetBy(dx: inset, dy: inset))
guard let image = context.makeImage(),
      let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: arguments[2]) as CFURL,
                                                        UTType.png.identifier as CFString, 1, nil) else { fail("无法写入 \(arguments[2])") }
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fail("无法写入 \(arguments[2])") }
