import Foundation
import ImageIO
import CoreGraphics

struct OfficeSlide: Identifiable, Sendable {
    struct Item: Identifiable, Sendable {
        let id: Int
        let frame: CGRect?
        let text: String
        let image: CGImage?
        let font: CGFloat
    }
    let id: String
    let number: Int
    let ratio: CGFloat
    let items: [Item]

    static func read(_ book: OfficePackage) throws -> [Self] {
        let path = "ppt/presentation.xml"
        let presentation = try book.xml(path)
        let targets = try book.relationships(for: path, type: "slide")
        let size = presentation.child("sldSz")
        func length(_ node: OfficeElement?, _ key: String) -> CGFloat? {
            guard let s = node?.attr[key], let n = Double(s), n.isFinite, abs(n) < 1e10 else { return nil }
            return CGFloat(n)
        }
        let width = length(size, "cx") ?? 9144000, height = length(size, "cy") ?? 6858000
        guard width > 0, height > 0, (0.25...4).contains(width / height) else { throw OfficePackage.Failure.invalid }
        var result: [Self] = []
        var images: [String: CGImage] = [:]
        var pixels = 12_000_000, remaining = 3000
        for entry in presentation.child("sldIdLst")?.children ?? [] where entry.name == "sldId" {
            try Task.checkCancellation()
            guard let key = entry.attr["r:id"], let target = targets[key], target.hasPrefix("ppt/slides/"),
                  !result.contains(where: { $0.id == target }), result.count < 100 else { throw OfficePackage.Failure.limit }
            let slide = try book.xml(target)
            if ["0", "false"].contains(slide.attr["show"] ?? "") { continue }
            guard let tree = slide.child("cSld")?.child("spTree") else { throw OfficePackage.Failure.invalid }
            let rels = try book.relationships(for: target, type: "image")
            var items: [Item] = []
            // A group's children use a local coordinate system. Show them in the
            // readable outline rather than positioning them in slide coordinates.
            var shapes: [(OfficeElement, Bool)] = []
            func collect(_ container: OfficeElement, grouped: Bool) {
                for element in container.children where ["pic","sp","grpSp","graphicFrame","cxnSp"].contains(element.name) {
                    let props = element.children.first(where: { $0.name.hasPrefix("nv") })?.child("cNvPr")
                    if ["1","true"].contains(props?.attr["hidden"] ?? "") { continue }
                    if element.name == "grpSp" { collect(element, grouped: true) }
                    else { shapes.append((element, grouped)) }
                }
            }
            collect(tree, grouped: false)
            for (shape, grouped) in shapes {
                try Task.checkCancellation()
                guard remaining > 0 else { throw OfficePackage.Failure.limit }
                remaining -= 1
                let paragraphs = shape.all("p").map { $0.all("t").map(\.text).joined() }
                let content = paragraphs.joined(separator: "\n")
                let xfrm = grouped ? nil : shape.child("spPr")?.child("xfrm")
                var frame: CGRect?
                if let x = length(xfrm?.child("off"), "x"), let y = length(xfrm?.child("off"), "y"),
                   let w = length(xfrm?.child("ext"), "cx"), let h = length(xfrm?.child("ext"), "cy"),
                   w > 0, h > 0, w <= width * 2, h <= height * 2, x >= 0, x < width, y >= 0, y < height {
                    frame = CGRect(x: x/width, y: y/height, width: w/width, height: h/height)
                }
                var image: CGImage?
                if shape.name == "pic", let embed = shape.child("blipFill")?.child("blip")?.attr["r:embed"],
                   let resource = rels[embed], resource.hasPrefix("ppt/media/") {
                    if let existing = images[resource] { image = existing }
                    else if pixels > 0, let data = try? book.part(resource), let thumb = thumbnail(data),
                            thumb.width * thumb.height <= pixels {
                        pixels -= thumb.width * thumb.height
                        images[resource] = thumb
                        image = thumb
                    }
                }
                if !content.isEmpty || image != nil {
                    let points = (length(shape.all("rPr").first, "sz") ?? 1800) / 100
                    items.append(Item(id: items.count, frame: frame, text: content, image: image,
                                      font: max(0.008, min(0.15, points * 12700 / width))))
                }
            }
            result.append(Self(id: target, number: result.count+1, ratio: width / height, items: items))
        }
        guard !result.isEmpty else { throw OfficePackage.Failure.invalid }
        return result
    }

    private static func thumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?, ["public.png","public.jpeg","com.compuserve.gif"].contains(type),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(w), (1...16384).contains(h), w*h <= 40000000 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: 1200
        ] as CFDictionary)
    }
}

enum OfficeDocument: Sendable {
    case sheets([OfficeSheet])
    case slides([OfficeSlide])

    static func supports(_ name: String) -> Bool {
        ["xlsx", "pptx"].contains((name as NSString).pathExtension.lowercased())
    }

    static func load(url: URL, name: String) throws -> Self {
        try Task.checkCancellation()
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard url.isFileURL, values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, (22...OfficePackage.fileLimit).contains(size) else { throw OfficePackage.Failure.limit }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: size+1), data.count == size else { throw OfficePackage.Failure.invalid }
        let book = try OfficePackage(data)
        switch (name as NSString).pathExtension.lowercased() {
        case "xlsx": return .sheets(try OfficeSheet.read(book))
        case "pptx": return .slides(try OfficeSlide.read(book))
        default: throw OfficePackage.Failure.invalid
        }
    }
}
