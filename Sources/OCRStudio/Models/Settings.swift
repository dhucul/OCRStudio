import Foundation

/// How to treat PDFs that already contain a selectable text layer.
enum TextLayerPolicy: String, Codable, CaseIterable, Sendable {
    case skip            // keep existing text, don't OCR
    case forceOCR        // always OCR (rasterize + re-recognize)
    case ocrIfSparse     // OCR only when the existing text looks too short to be real

    var label: String {
        switch self {
        case .skip: return "Skip pages that already have text"
        case .forceOCR: return "Always re-OCR every page"
        case .ocrIfSparse: return "OCR only if existing text is sparse"
        }
    }
}

/// User-facing configuration, persisted via `UserDefaults`.
struct Settings: Codable, Sendable {
    // OCR
    var recognitionLanguages: [String] = ["en-US"]
    var automaticLanguageDetection: Bool = true
    var detectBarcodes: Bool = true

    // Preprocessing
    var autoCropDeskew: Bool = false       // off by default: only helps photographed docs
    var enhanceContrast: Bool = true
    var denoise: Bool = true
    var grayscale: Bool = false

    // Scanned-page handling
    var autoCropScannedPages: Bool = true  // trim empty scanner-bed margins, centering content
    var skipBlankPages: Bool = true        // drop blank feeder pages (e.g. duplex backs)

    // Ingest / rasterization
    var rasterDPI: Double = 200
    var textLayerPolicy: TextLayerPolicy = .ocrIfSparse

    // Output
    var outputDirectory: URL?
    var watchFolder: URL?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case recognitionLanguages
        case automaticLanguageDetection
        case detectBarcodes
        case autoCropDeskew
        case enhanceContrast
        case denoise
        case grayscale
        case autoCropScannedPages
        case skipBlankPages
        case rasterDPI
        case textLayerPolicy
        case outputDirectory
        case watchFolder
    }

    /// Decode each field independently so settings saved by an older app version
    /// retain their values when newer fields are introduced.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? values.decode(T.self, forKey: key)) ?? fallback
        }
        recognitionLanguages = value(.recognitionLanguages, recognitionLanguages)
        automaticLanguageDetection = value(.automaticLanguageDetection, automaticLanguageDetection)
        detectBarcodes = value(.detectBarcodes, detectBarcodes)
        autoCropDeskew = value(.autoCropDeskew, autoCropDeskew)
        enhanceContrast = value(.enhanceContrast, enhanceContrast)
        denoise = value(.denoise, denoise)
        grayscale = value(.grayscale, grayscale)
        autoCropScannedPages = value(.autoCropScannedPages, autoCropScannedPages)
        skipBlankPages = value(.skipBlankPages, skipBlankPages)
        let dpi = value(.rasterDPI, rasterDPI)
        if dpi.isFinite, (36...1_200).contains(dpi) { rasterDPI = dpi }
        textLayerPolicy = value(.textLayerPolicy, textLayerPolicy)
        outputDirectory = try? values.decode(URL.self, forKey: .outputDirectory)
        watchFolder = try? values.decode(URL.self, forKey: .watchFolder)
    }

    var preprocessOptions: ImagePreprocessOptions {
        ImagePreprocessOptions(autoCropDeskew: autoCropDeskew,
                               enhanceContrast: enhanceContrast,
                               denoise: denoise,
                               grayscale: grayscale)
    }

    var ocrOptions: OCROptions {
        OCROptions(languages: recognitionLanguages,
                   automaticLanguageDetection: automaticLanguageDetection,
                   detectBarcodes: detectBarcodes)
    }

    // MARK: Persistence

    private static let key = "OCRStudio.Settings"

    static func load() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(Settings.self, from: data)
        else { return Settings() }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}
