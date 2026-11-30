import SwiftUI
import Vision
import Translation
import CoreImage
import CoreVideo

// One worker, no queued video frames. The renderer never waits for OCR.
final class SubtitleEngine {
    private let lock = NSLock()
    private let worker = DispatchQueue(label: "iplay5.subtitles", qos: .userInitiated)
    private let context = CIContext()
    private var busy = false
    private var lastScan = Date.distantPast
    private var signature: [UInt8] = []
    private var lastOCR = Date.distantPast

    func feed(_ frame: CVPixelBuffer) {
        guard #available(iOS 18.0, *), UserDefaults.standard.object(forKey: "subtitleEnabled") as? Bool ?? true else { return }
        lock.lock()
        guard !busy, Date().timeIntervalSince(lastScan) >= 0.05 else { lock.unlock(); return }
        busy = true
        lastScan = Date()
        lock.unlock()
        worker.async { [self] in
            defer { lock.lock(); busy = false; lock.unlock() }
            let fraction = UserDefaults.standard.object(forKey: "subtitleFraction") as? Double ?? 0.35
            let f = CGFloat(min(0.6, max(0.1, fraction)))
            let image = CIImage(cvPixelBuffer: frame)
            let size = image.extent.size
            guard size.width > 0, size.height > 0 else { return }
            var crop = image.cropped(to: CGRect(x: image.extent.minX, y: image.extent.minY, width: size.width, height: size.height * f))
            let scale = min(1, 1100 / size.width)
            crop = crop.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let cg = context.createCGImage(crop, from: crop.extent) else { return }
            var bytes = [UInt8](repeating: 0, count: 576)
            bytes.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(data: raw.baseAddress, width: 48, height: 12, bitsPerComponent: 8, bytesPerRow: 48, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) {
                    ctx.interpolationQuality = .low
                    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 48, height: 12))
                }
            }
            if signature.count == bytes.count, Date().timeIntervalSince(lastOCR) < 0.5 {
                let diff = zip(signature, bytes).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                if Double(diff) / Double(bytes.count) < 0.8 { return }
            }
            signature = bytes
            lastOCR = Date()
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["en-US"]
            request.minimumTextHeight = 0.04
            do { try VNImageRequestHandler(cgImage: cg).perform([request]) } catch { return }
            let observations = (request.results ?? []).filter {
                ($0.topCandidates(1).first?.confidence ?? 0) > 0.4 && $0.boundingBox.midX > 0.2 && $0.boundingBox.midX < 0.8
            }.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            let lines = observations.compactMap { $0.topCandidates(1).first?.string }
            var box: CGRect? = nil
            for obs in observations { box = box.map { $0.union(obs.boundingBox) } ?? obs.boundingBox }
            let mapped = box.map { CGRect(x: $0.minX, y: $0.minY * f, width: $0.width, height: $0.height * f) }
            let result = SubtitleReading(lines: Self.group(lines), box: mapped, size: size)
            DispatchQueue.main.async { [weak self] in self?.reading = result }
        }
    }

    @Published var reading = SubtitleReading(lines: [], box: nil, size: CGSize(width: 16, height: 9))

    private static func group(_ lines: [String]) -> [String] {
        var result: [String] = [], current = ""
        for line in lines {
            if line.range(of: "^[A-Za-z][A-Za-z0-9 .'-]{0,20}:", options: .regularExpression) != nil, !current.isEmpty { result.append(current); current = "" }
            current = current.isEmpty ? line : current + " " + line
            if let last = line.last, ".?!…\"”".contains(last) { result.append(current); current = "" }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
extension SubtitleEngine: ObservableObject {}

struct SubtitleReading {
    let lines: [String]
    let box: CGRect?
    let size: CGSize
}

@available(iOS 18.0, *)
struct SubtitleOverlay: View {
    @ObservedObject var engine: SubtitleEngine
    let mode: DisplayMode
    @AppStorage("subtitleEnabled") private var enabled = true
    @AppStorage("subtitleOpacity") private var opacity = 0.95
    @State private var config: TranslationSession.Configuration?
    @State private var key = ""
    @State private var lines: [String] = []
    @State private var arabic = ""
    @State private var box: CGRect?
    @State private var size = CGSize(width: 16, height: 9)
    @State private var cache: [String: String] = [:]
    @State private var emptySince: Date?
    @State private var errorText = ""

    var body: some View {
        GeometryReader { geo in
            if enabled, let box, !arabic.isEmpty {
                let sw = geo.size.width, sh = geo.size.height
                let scale = mode == .fit ? min(sw / size.width, sh / size.height) : max(sw / size.width, sh / size.height)
                let dw = size.width * scale, dh = size.height * scale
                let fw = min(box.width * dw + 24, sw * 0.98)
                let fh = min(sh, box.height * dh + 12)
                let cx = min(max((sw-dw)/2 + box.midX*dw, fw/2), sw-fw/2)
                let cy = min(max((sh-dh)/2 + (1-box.midY)*dh, fh/2), sh-fh/2)
                Text(arabic)
                    .font(.system(size: dh * 0.034, weight: .regular, design: .serif))
                    .minimumScaleFactor(0.5)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .environment(\.layoutDirection, .rightToLeft)
                    .frame(width: max(1, fw-8), height: fh)
                    .frame(width: fw, height: fh)
                    .background(Color.black.opacity(opacity), in: RoundedRectangle(cornerRadius: 8))
                    .position(x: cx, y: cy)
            }
            if enabled, !errorText.isEmpty {
                Text(errorText).font(.caption).foregroundStyle(.white).padding(6).background(.black.opacity(0.8)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .allowsHitTesting(false)
        .onReceive(engine.$reading) { reading in
            guard enabled else { return }
            size = reading.size
            if reading.lines.isEmpty {
                if emptySince == nil { emptySince = Date() }
                if let emptySince, Date().timeIntervalSince(emptySince) >= 0.4 { clear() }
                return
            }
            emptySince = nil
            let next = reading.lines.joined(separator: "|")
            if next == key { box = reading.box; return }
            if !key.isEmpty, Self.similarity(next, key) >= 0.85 { return }
            let old = Self.normalized(key), new = Self.normalized(next)
            if old.isEmpty || !(new.contains(old) || old.contains(new)) { arabic = "" }
            key = next; lines = reading.lines; box = reading.box
            if let hit = cache[next] { arabic = hit; return }
            if config == nil { config = .init(source: .init(identifier: "en"), target: .init(identifier: "ar")) }
            else { config?.invalidate() }
        }
        .onChange(of: enabled) { _, _ in clear(); config = nil; errorText = "" }
        .translationTask(config) { session in
            let current = key, input = lines
            guard enabled, !current.isEmpty, !input.isEmpty else { return }
            do {
                let requests = input.enumerated().map { TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset)) }
                let responses = try await session.translations(from: requests)
                let text = responses.sorted { (Int($0.clientIdentifier ?? "0") ?? 0) < (Int($1.clientIdentifier ?? "0") ?? 0) }.map(\.targetText).joined(separator: "\n")
                guard !Task.isCancelled else { return }
                if cache.count >= 1000 { cache.removeAll(keepingCapacity: true) }
                cache[current] = text
                if enabled, current == key { arabic = text; errorText = "" }
            } catch {
                if !Task.isCancelled, enabled, current == key { errorText = "Translation unavailable. Check language download and try toggling Subtitles." }
            }
        }
    }

    private func clear() { key = ""; lines = []; arabic = ""; box = nil }
    private static func normalized(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
    private static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(normalized(a)), y = Array(normalized(b))
        if x.isEmpty || y.isEmpty { return x.isEmpty && y.isEmpty ? 1 : 0 }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [Int](repeating: 0, count: y.count+1); cur[0] = i
            for j in 1...y.count { cur[j] = min(prev[j]+1, cur[j-1]+1, prev[j-1]+(x[i-1] == y[j-1] ? 0 : 1)) }
            prev = cur
        }
        return 1 - Double(prev[y.count])/Double(max(x.count,y.count))
    }
}

struct SubtitleSettingsPage: View {
    @AppStorage("subtitleEnabled") private var enabled = true
    @AppStorage("subtitleFraction") private var fraction = 0.35
    @AppStorage("subtitleOpacity") private var opacity = 0.95
    var body: some View {
        Form {
            if #available(iOS 18.0, *) {
                Toggle("Arabic subtitles", isOn: $enabled)
                Text("Scan area: \(Int(fraction * 100))%")
                Slider(value: $fraction, in: 0.1...0.6, step: 0.05)
                Text("Background opacity: \(Int(opacity * 100))%")
                Slider(value: $opacity, in: 0.5...1, step: 0.05)
                Text("Enable English subtitles in your game. Apple Translation may request a language download.")
            } else { Text("Arabic subtitles require iOS 18 or later.") }
        }.navigationTitle("Subtitles")
    }
}
