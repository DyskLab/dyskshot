import AppKit
import Vision

enum OCR {
    static let languageCodes: [String] = {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        return (try? req.supportedRecognitionLanguages()) ?? ["en-US"]
    }()

    static let languageNames: [String] = languageCodes.map {
        Locale.current.localizedString(forIdentifier: $0) ?? $0
    }

    /// One-shot override of the "Keep line breaks" pref (set by the OCR shortcuts).
    @MainActor static var lineBreakOverride: Bool?

    /// Recognized text of an image (blocking work off the main thread).
    static func text(in image: CGImage, language: String?, separator: String) async -> String {
        await Task.detached(priority: .userInitiated) {
            func run(_ img: CGImage) -> String {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                if let language { request.recognitionLanguages = [language] } else { request.automaticallyDetectsLanguage = true }
                try? VNImageRequestHandler(cgImage: img, options: [:]).perform([request])
                return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: separator)
            }
            // Vision often misses text that is tiny or touches the crop edge (tight selections, 1x screens),
            // so pad with the background color and upscale short captures; retry with a stronger upscale.
            let first = run(prepared(image, minHeight: 48, maxScale: 2, padding: 0.1))
            if !first.isEmpty { return first }
            return run(prepared(image, minHeight: 64, maxScale: 3, padding: 0))
        }.value
    }

    /// Upscales images shorter than `minHeight` (up to `maxScale`) and pads them with their average border color.
    static func prepared(_ image: CGImage, minHeight: Int, maxScale: Int, padding: CGFloat) -> CGImage {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return image }
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        var bg = CGColor(gray: 1, alpha: 1)
        if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) {
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            if let p = ctx.data?.assumingMemoryBound(to: UInt8.self) {
                var sum = [0.0, 0.0, 0.0], n = 0.0
                func add(_ x: Int, _ y: Int) { let i = (y * w + x) * 4; for c in 0..<3 { sum[c] += Double(p[i + c]) }; n += 1 }
                for x in 0..<w { add(x, 0); add(x, h - 1) }
                for y in 0..<h { add(0, y); add(w - 1, y) }
                bg = CGColor(red: sum[0] / n / 255, green: sum[1] / n / 255, blue: sum[2] / n / 255, alpha: 1)
            }
        }
        let scale = CGFloat(h >= minHeight ? 1 : min(maxScale, Int((Double(minHeight) / Double(h)).rounded(.up))))
        let sw = CGFloat(w) * scale, sh = CGFloat(h) * scale
        let pad = padding == 0 ? 0 : max(8, (sh * padding).rounded())
        guard let out = CGContext(data: nil, width: Int(sw + pad * 2), height: Int(sh + pad * 2), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: info) else { return image }
        out.setFillColor(bg)
        out.fill(CGRect(x: 0, y: 0, width: out.width, height: out.height))
        out.interpolationQuality = .high
        out.draw(image, in: CGRect(x: pad, y: pad, width: sw, height: sh))
        return out.makeImage() ?? image
    }

    /// Payloads of QR codes and barcodes in an image (top to bottom).
    static func codes(in image: CGImage) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            let request = VNDetectBarcodesRequest()
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            var seen = Set<String>()
            return (request.results ?? [])
                .sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
                .compactMap(\.payloadStringValue)
                .filter { !$0.isEmpty && seen.insert($0).inserted }
        }.value
    }

    /// Capture Text: QR codes/barcodes win when present (Settings → Advanced), otherwise recognized text.
    @MainActor
    static func recognize(_ capture: Capture) {
        let langIndex = Prefs.int("ocr.language")
        let language = langIndex > 0 ? languageCodes[safe: langIndex - 1] : nil
        let separator = (lineBreakOverride ?? Prefs.bool("ocr.lineBreaks")) ? "\n" : " "
        lineBreakOverride = nil
        Task { @MainActor in
            if Prefs.bool("ocr.codes") {
                let found = await codes(in: capture.image)
                if !found.isEmpty {
                    copy(found.joined(separator: "\n"))
                    let link = found.count == 1 ? URL(string: found[0]).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil } : nil
                    if let link, Prefs.bool("ocr.openLinks") { NSWorkspace.shared.open(link) }
                    let what = found.count > 1 ? "\(found.count) codes copied" : (link != nil ? "QR link copied" : "QR code copied")
                    Toast.show("\(what): \(found[0].prefix(48))\(found[0].count > 48 ? "…" : "")", symbol: "qrcode.viewfinder")
                    return
                }
            }
            let text = await text(in: capture.image, language: language, separator: separator)
            if text.isEmpty {
                Toast.show(Prefs.bool("ocr.codes") ? "No text or QR code found" : "No text found", symbol: "text.magnifyingglass")
            } else {
                copy(text)
                Toast.show("Text copied", symbol: "text.viewfinder")
            }
        }
    }

    @MainActor
    private static func copy(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }
}
