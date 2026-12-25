import AppKit
import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Test app only (`--check-clean <folder>`): the real Clean Photo view in a window far off screen.
/// Makes two pictures full of hidden metadata and an AI marker, cleans them, tries every option,
/// checks the results byte by byte, and saves pictures of the window and sample copies to the folder.
@MainActor
enum CleanCheck {
    private static let secrets = ["SECRET", "SECRETCAM", "MODEL-X", "SECRETSOFT", "SECRET-AUTHOR", "SECRET-DESC",
                                  "SECRET-LENS", "SECRET-COMMENT", "SECRET-XMP", "SECRET-C2PA", "SECRET-PNG"]

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-clean"), args.indices.contains(i + 1) else { return }
        Task { await run(URL(fileURLWithPath: args[i + 1], isDirectory: true)) }
    }

    private static func run(_ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        var failures = 0
        var notes: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check clean: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            notes.append("\(ok ? "PASS" : "FAIL") \(name): \(detail)")
            if !ok { failures += 1 }
        }

        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sources = folder.appendingPathComponent("sources", isDirectory: true)
        try? FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)

        // Two originals: a JPEG packed with metadata and an AI-looking trailing marker, and a PNG with alpha and text.
        let jpegSource = sources.appendingPathComponent("secret-photo.jpg")
        let pngSource = sources.appendingPathComponent("alpha-picture.png")
        let patternSource = sources.appendingPathComponent("pattern.png")
        do {
            try writeJPEG(jpegSource)
            if let d = try? Data(contentsOf: jpegSource) {
                var more = d
                more.append(Data("<x:xmpmeta>SECRET-XMP</x:xmpmeta> c2pa jumb SECRET-C2PA SynthID".utf8))
                try more.write(to: jpegSource)
            }
            try writePNG(pngSource, width: 480, height: 360, alpha: true) { ctx, w, h in
                ctx.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 0.7))
                ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
                ctx.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.9, alpha: 1))
                ctx.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h))
                ctx.clear(CGRect(x: 20, y: 20, width: 40, height: 40))
            }
            try writePNG(patternSource, width: 96, height: 96, alpha: false) { ctx, w, h in
                ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                for y in 0..<h { for x in 0..<w {
                    let v = CGFloat((x + y) % 4) / 255.0
                    ctx.setFillColor(CGColor(red: 0.48 + v, green: 0.48 + v, blue: 0.48 + v, alpha: 1))
                    ctx.fill(CGRect(x: x, y: y, width: 1, height: 1))
                } }
            }
        } catch {
            check("test_files_made", false, "\(error)")
            AppLog.write("check clean: done failures=\(failures)")
            return
        }

        let model = CleanModel.shared
        model.folder = folder
        var open = true
        model.windowIsOpen = { open }
        model.format = .smart
        model.metadata = .none
        model.scrub = true

        let host = NSHostingView(rootView: CleanView().background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 600, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        func picture(_ name: String) async {
            try? await Task.sleep(for: .milliseconds(500))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
        }
        await picture("1-empty")

        model.add([URL(fileURLWithPath: "/etc/hosts")])
        check("not_a_picture", model.items.isEmpty && model.dropProblem != nil, model.dropProblem ?? "nothing said")

        let jpegBefore = (try? FileManager.default.attributesOfItem(atPath: jpegSource.path))
        model.add([jpegSource, pngSource])
        for _ in 0..<150 {
            if model.items.count == 2, model.items.allSatisfy({ item in
                if item.source != nil { return true }
                if case .failed = item.stage { return true }
                return false
            }) { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let jpegItem = model.items.first(where: { $0.original == jpegSource }),
              let pngItem = model.items.first(where: { $0.original == pngSource }),
              let jpegInfo = jpegItem.source, let pngInfo = pngItem.source else {
            check("pictures_are_read", false, "\(model.items.map(\.stage))")
            AppLog.write("check clean: done failures=\(failures)")
            return
        }
        check("jpeg_metadata_found", jpegInfo.found.contains("location") && jpegInfo.found.contains("camera info")
              && jpegInfo.found.contains("XMP") && jpegInfo.found.contains("content credentials"),
              "found=\(jpegInfo.found)")
        check("png_alpha_and_text_found", pngInfo.hasAlpha && pngInfo.found.contains("text"),
              "alpha=\(pngInfo.hasAlpha) found=\(pngInfo.found)")
        check("jpeg_shape", jpegInfo.width == 900 && jpegInfo.height == 600, "\(jpegInfo.width)x\(jpegInfo.height)")
        notes.append("before: JPEG \(jpegInfo.width)x\(jpegInfo.height) \(jpegInfo.bytes) bytes found=\(jpegInfo.found)")
        notes.append("before: PNG \(pngInfo.width)x\(pngInfo.height) \(pngInfo.bytes) bytes alpha=\(pngInfo.hasAlpha) found=\(pngInfo.found)")

        await picture("2-ready")

        model.start()
        await model.finished()
        guard let jpegResult = model.result(jpegItem), let pngResult = model.result(pngItem) else {
            check("clean_makes_copies", false, "jpeg=\(String(describing: model.result(jpegItem))) png=\(String(describing: model.result(pngItem)))")
            AppLog.write("check clean: done failures=\(failures)")
            return
        }
        check("jpeg_copy_named", jpegResult.url.lastPathComponent == "Clean Photo.jpg" && jpegResult.formatName == "JPEG",
              jpegResult.url.lastPathComponent)
        check("png_copy_named", pngResult.url.lastPathComponent == "Clean Photo.png" && pngResult.formatName == "PNG",
              pngResult.url.lastPathComponent)
        let jpegOut = try? Data(contentsOf: jpegResult.url)
        let pngOut = try? Data(contentsOf: pngResult.url)
        let jpegText = String(data: jpegOut ?? Data(), encoding: .isoLatin1) ?? ""
        let pngText = String(data: pngOut ?? Data(), encoding: .isoLatin1) ?? ""
        check("jpeg_no_secrets", !secrets.contains(where: { jpegText.contains($0) }),
              "bytes=\(jpegResult.bytes)")
        check("png_no_secrets", !secrets.contains(where: { pngText.contains($0) }),
              "bytes=\(pngResult.bytes)")
        check("jpeg_no_metadata_markers",
              !jpegText.contains("x:xmpmeta") && !jpegText.contains("adobe:ns:meta/") && !jpegText.contains("c2pa") && !jpegText.contains("jumb"),
              "bytes=\(jpegResult.bytes)")
        let jpegAfter = try? CleanEngine.inspect(jpegResult.url)
        let pngAfter = try? CleanEngine.inspect(pngResult.url)
        do {
            if let jpegOut { try CleanForensics.verify(jpegOut, kind: .jpeg) }
            if let pngOut { try CleanForensics.verify(pngOut, kind: .png) }
            check("byte_level_forensics_verify", true, "JPEG and PNG containers contain only image data")
        } catch {
            check("byte_level_forensics_verify", false, "\(error)")
        }
        check("jpeg_has_no_metadata", jpegAfter?.found.isEmpty == true && jpegResult.camera == nil,
              "found=\(jpegAfter?.found ?? []) camera=\(jpegResult.camera ?? "-")")
        check("jpeg_has_no_thumbnail", !hasEmbeddedThumbnail(jpegResult.url), "thumb=\(hasEmbeddedThumbnail(jpegResult.url))")
        check("jpeg_same_size", jpegAfter?.width == jpegInfo.width && jpegAfter?.height == jpegInfo.height,
              "\(jpegAfter?.width ?? 0)x\(jpegAfter?.height ?? 0)")
        check("png_keeps_alpha", pngAfter?.hasAlpha == true && pngResult.camera == nil && (pngAfter?.found.isEmpty ?? false),
              "alpha=\(pngAfter?.hasAlpha ?? false) camera=\(pngResult.camera ?? "-") found=\(pngAfter?.found ?? [])")
        let alphaBefore = alphaStats(pngSource), alphaAfter = alphaStats(pngResult.url)
        check("png_alpha_values_survive",
              alphaAfter != nil && alphaBefore != nil && alphaAfter!.zero > 500 && alphaAfter!.semi > 50_000 && alphaAfter!.opaque > 50_000,
              "before=\(String(describing: alphaBefore)) after=\(String(describing: alphaAfter))")
        check("done_row_has_copy_preview", pngItem.resultThumbnails[model.choice(pngItem)] != nil
              && jpegItem.resultThumbnails[model.choice(jpegItem)] != nil,
              "previews=\(pngItem.resultThumbnails.count),\(jpegItem.resultThumbnails.count)")
        notes.append("after JPEG: \(jpegResult.url.lastPathComponent) \(jpegResult.bytes) bytes found=\(jpegAfter?.found ?? []) camera=\(jpegResult.camera ?? "-")")
        notes.append("after PNG: \(pngResult.url.lastPathComponent) \(pngResult.bytes) bytes alpha=\(pngAfter?.hasAlpha ?? false) found=\(pngAfter?.found ?? []) camera=\(pngResult.camera ?? "-")")
        notes.append("PNG alpha pixels (zero/semi/opaque): before=\(String(describing: alphaBefore)) after=\(String(describing: alphaAfter))")

        await picture("3-done")

        let jpegNow = (try? FileManager.default.attributesOfItem(atPath: jpegSource.path))
        check("original_untouched",
              jpegBefore?[.size] as? Int == jpegNow?[.size] as? Int
              && jpegBefore?[.modificationDate] as? Date == jpegNow?[.modificationDate] as? Date,
              "same size and date")

        // Changing an option makes the pictures ready again: a second, separate file with nothing in it.
        model.scrub = false
        check("changing_options_makes_ready_again", model.waiting.count == 2, "waiting=\(model.waiting.count)")
        model.start()
        await model.finished()
        let jpegNone = model.result(jpegItem), pngNone = model.result(pngItem)
        let jpegNoneAfter = jpegNone.flatMap { try? CleanEngine.inspect($0.url) }
        let pngNoneAfter = pngNone.flatMap { try? CleanEngine.inspect($0.url) }
        check("jpeg_none_has_no_metadata", jpegNone?.url.lastPathComponent == "Clean Photo 2.jpg"
              && jpegNone?.camera == nil && jpegNoneAfter?.found.isEmpty == true,
              "name=\(jpegNone?.url.lastPathComponent ?? "-") found=\(jpegNoneAfter?.found ?? [])")
        check("png_none_has_no_metadata", pngNone?.url.lastPathComponent == "Clean Photo 2.png"
              && pngNone?.camera == nil && pngNoneAfter?.found.isEmpty == true,
              "name=\(pngNone?.url.lastPathComponent ?? "-") found=\(pngNoneAfter?.found ?? [])")

        // Pixel scrubbing: off redraws through a fresh bitmap (clean container/profile) but does not resample/grain;
        // on resamples and adds fine grain so pixels change slightly.
        model.clear()
        model.format = .png
        model.metadata = .none
        model.scrub = false
        model.add([patternSource])
        for _ in 0..<100 where model.items.first?.source == nil { try? await Task.sleep(for: .milliseconds(50)) }
        model.start()
        await model.finished()
        guard let patternItem = model.items.first, let plain = model.result(patternItem) else {
            check("pattern_ready", false, "no result")
            AppLog.write("check clean: done failures=\(failures)")
            return
        }
        let originalPixels = rgba(patternSource), plainPixels = rgba(plain.url)
        let plainInfo = try? CleanEngine.inspect(plain.url)
        check("no_scrub_makes_clean_copy", originalPixels != nil && plainPixels != nil
              && plainInfo?.found.isEmpty == true && plainInfo?.width == 96 && plainInfo?.height == 96,
              "found=\(plainInfo?.found ?? []) size=\(plainInfo?.width ?? 0)x\(plainInfo?.height ?? 0)")

        model.scrub = true
        model.start()
        await model.finished()
        guard let scrubbed = model.result(patternItem), let scrubbedPixels = rgba(scrubbed.url),
              let before = originalPixels else {
            check("scrub_makes_copy", false, "no result")
            AppLog.write("check clean: done failures=\(failures)")
            return
        }
        var diffSum = 0, changed = 0, worst = 0
        let n = min(before.bytes.count, scrubbedPixels.bytes.count)
        for i in 0..<n where i % 4 != 3 {
            let d = abs(Int(before.bytes[i]) - Int(scrubbedPixels.bytes[i]))
            diffSum += d
            if d > 0 { changed += 1 }
            worst = max(worst, d)
        }
        let channels = max(1, n / 4 * 3)
        let mean = Double(diffSum) / Double(channels)
        let changedShare = Double(changed) / Double(channels)
        check("scrub_changes_pixels_but_looks_same", changedShare > 0.9 && mean > 0.1 && mean < 4.0 && worst <= 25,
              "changed=\(String(format: "%.0f%%", changedShare * 100)) mean=\(String(format: "%.2f", mean)) worst=\(worst)")
        notes.append("pixels: no-scrub clean fresh bitmap; scrub changed \(String(format: "%.0f%%", changedShare * 100)) of channels, mean \(String(format: "%.2f", mean)) levels, worst \(worst)")

        // JPEG output from a transparent picture is flattened, not broken, and HEIC writes too.
        model.clear()
        model.format = .jpeg
        model.metadata = .none
        model.scrub = true
        model.add([pngSource])
        for _ in 0..<100 where model.items.first?.source == nil { try? await Task.sleep(for: .milliseconds(50)) }
        model.start()
        await model.finished()
        let flat = model.items.first.flatMap { model.result($0) }
        let flatInfo = flat.flatMap { try? CleanEngine.inspect($0.url) }
        check("jpeg_from_transparent_png", flat?.formatName == "JPEG" && flatInfo?.hasAlpha == false
              && flatInfo?.found == [] && flat != nil,
              "name=\(flat?.url.lastPathComponent ?? "-") alpha=\(flatInfo?.hasAlpha ?? true) found=\(flatInfo?.found ?? [])")

        model.clear()
        model.format = .heic
        model.add([patternSource])
        for _ in 0..<100 where model.items.first?.source == nil { try? await Task.sleep(for: .milliseconds(50)) }
        model.start()
        await model.finished()
        let heic = model.items.first.flatMap { model.result($0) }
        let heicInfo = heic.flatMap { try? CleanEngine.inspect($0.url) }
        check("heic_writes", heic?.formatName == "HEIC" && heic?.url.pathExtension == "heic"
              && heicInfo?.found == []
              && (try? CleanForensics.verify(Data(contentsOf: heic!.url), kind: .heic)) != nil,
              "name=\(heic?.url.lastPathComponent ?? "-") found=\(heicInfo?.found ?? [])")

        // Closing the window while it works: it carries on, says so once, and lets go of the list.
        model.clear()
        model.format = .smart
        model.scrub = true
        model.metadata = .none
        model.add([patternSource])
        for _ in 0..<100 where model.items.first?.source == nil { try? await Task.sleep(for: .milliseconds(50)) }
        model.start()
        open = false
        model.windowClosed()
        await model.finished()
        check("closing_says_done_and_empties", model.items.isEmpty
              && AppModel.shared.notice == "Your clean picture is in Downloads.",
              "items=\(model.items.count) notice=\(AppModel.shared.notice ?? "-")")

        // Toolbar picture, same view the app uses.
        let toolbar = NSHostingView(rootView: MainToolbarButtons(popOut: { _ in })
            .environment(AppModel.shared).padding(12).background(Color(nsColor: .windowBackgroundColor)))
        toolbar.frame = NSRect(origin: .zero, size: toolbar.fittingSize)
        if let rep = toolbar.bitmapImageRepForCachingDisplay(in: toolbar.bounds) {
            toolbar.cacheDisplay(in: toolbar.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("4-toolbar.png"))
        }

        window.contentView = nil
        window.orderOut(nil)
        try? notes.joined(separator: "\n").write(to: folder.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        AppLog.write("check clean: done failures=\(failures)")
    }

    // MARK: test pictures

    private static func writeJPEG(_ url: URL) throws {
        let w = 900, h = 600
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for y in stride(from: 0, to: h, by: 10) {
            for x in stride(from: 0, to: w, by: 10) {
                let r = CGFloat(x) / CGFloat(w), g = CGFloat(y) / CGFloat(h)
                let b: CGFloat = ((x / 10 + y / 10) % 2 == 0) ? 0.75 : 0.25
                ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
                ctx.fill(CGRect(x: x, y: y, width: 10, height: 10))
            }
        }
        let image = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.92,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2024:01:02 03:04:05",
                kCGImagePropertyExifUserComment: "SECRET-COMMENT",
                kCGImagePropertyExifLensModel: "SECRET-LENS"
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "SECRETCAM",
                kCGImagePropertyTIFFModel: "MODEL-X",
                kCGImagePropertyTIFFSoftware: "SECRETSOFT",
                kCGImagePropertyTIFFArtist: "SECRET-AUTHOR",
                kCGImagePropertyTIFFImageDescription: "SECRET-DESC"
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: NSNumber(value: -8.65),
                kCGImagePropertyGPSLatitudeRef: "S",
                kCGImagePropertyGPSLongitude: NSNumber(value: 115.13),
                kCGImagePropertyGPSLongitudeRef: "E"
            ]
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CleanError.writeFailed("test JPEG") }
    }

    private static func writePNG(_ url: URL, width w: Int, height h: Int, alpha: Bool,
                                 paint: (CGContext, Int, Int) -> Void) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        paint(ctx, w, h)
        let image = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        var props: [CFString: Any] = [:]
        if url.lastPathComponent == "alpha-picture.png" {
            props[kCGImagePropertyPNGDictionary] = [
                kCGImagePropertyPNGDescription: "SECRET-PNG-TEXT",
                kCGImagePropertyPNGAuthor: "SECRET-PNG-AUTHOR",
                kCGImagePropertyPNGSoftware: "SECRET-PNG-SOFT"
            ]
            props[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFMake: "SECRETCAM",
                kCGImagePropertyTIFFArtist: "SECRET-PNG-AUTHOR"
            ]
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CleanError.writeFailed("test PNG") }
    }

    private static func alphaStats(_ url: URL) -> (zero: Int, semi: Int, opaque: Int)? {
        guard let pixels = rgba(url) else { return nil }
        var zero = 0, semi = 0, opaque = 0
        var i = 3
        while i < pixels.bytes.count {
            let a = pixels.bytes[i]
            if a <= 2 { zero += 1 } else if a < 250 { semi += 1 } else { opaque += 1 }
            i += 4
        }
        return (zero, semi, opaque)
    }

    private static func rgba(_ url: URL) -> (width: Int, height: Int, bytes: [UInt8])? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = cg.width, h = cg.height
        let count = w * h * 4
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 8)
        defer { ptr.deallocate() }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: ptr, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: count))
        return (w, h, bytes)
    }
    private static func hasEmbeddedThumbnail(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        // A normal JPEG we write has one image; an embedded JPEG thumbnail adds another SOI marker.
        let bytes = [UInt8](data)
        var sois = 0
        var i = 0
        while i + 1 < bytes.count {
            if bytes[i] == 0xFF && bytes[i + 1] == 0xD8 { sois += 1; if sois > 1 { return true } }
            i += 1
        }
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let thumbs = props[kCGImagePropertyThumbnailImages] as? [Any], !thumbs.isEmpty {
            return true
        }
        return false
    }

}
