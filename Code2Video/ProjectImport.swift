import Foundation
import Compression

/// Satu aset proyek di disk, disajikan ke WKWebView lewat skema
/// kustom c2v-asset:// (WKURLSchemeHandler), bukan base64 di halaman.
struct C2VAssetFile: Sendable {
    var url: URL
    var mime: String
}

/// Proyek Remotion dari ZIP yang sudah dibundle Rust jadi satu JS.
struct ImportedProject: Sendable {
    var name: String
    var bundleJS: String
    var audioURL: URL?
    var audioName: String?
    /// Aset biner (gambar/font/audio/video) sebagai data URI untuk
    /// window.__assets: public/ berkunci nama file + path relatif +
    /// path penuh, src/ berkunci path penuh (mis. "src/a/logo.png")
    /// persis yang dicari __assetValue bundler.
    var assets: [String: String] = [:]
    /// Aset besar di disk berkunci sama seperti `assets`; nilai
    /// `assets` untuk kunci ini adalah URL c2v-asset://, bukan data
    /// URI. Handler skema mencari file dari map ini (bukan dari path
    /// URL, jadi tidak ada path traversal).
    var assetFiles: [String: C2VAssetFile] = [:]
    /// Folder tmp aset disk proyek ini (dibersihkan saat proyek
    /// diganti / tmp lama >24 jam).
    var assetDir: URL?
    /// Format mesin (video.json + scripts/mesin.js), bukan Remotion.
    var isMesin: Bool = false
    /// Mix musik+SFX hasil sintesis halaman sudah diambil jadi audioURL.
    var mixFetched: Bool = false
}

enum ProjectImportError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

private struct ZipEntry: Decodable {
    var name: String
    var method: Int
    var compressedSize: Int
    var size: Int
    var dataOffset: Int
}

enum ProjectImporter {
    /// Baca ZIP: daftar entry dari core Rust (c2v_zip_entries), ekstrak
    /// teks sumber + audio, lalu bundle lewat c2v_bundle_project.
    /// Cap ukuran supaya ZIP raksasa/rusak jadi error jelas, bukan OOM.
    private static let maxZipBytes = 512 * 1024 * 1024
    private static let maxEntryBytes = 256 * 1024 * 1024
    private static let maxManifestBytes = 64 * 1024 * 1024
    private static let maxAssetsBytes = 256 * 1024 * 1024
    private static let maxEntries = 10_000
    /// Aset di atas ini (atau setelah anggaran embed habis) ditulis
    /// ke disk + URL skema, bukan data URI base64 di halaman:
    /// base64 aset balap-motor ±60 MB (x3 kunci __assets = shell
    /// ±180 MB) membunuh web process iPhone 12 saat render.
    /// Aset kecil tetap data URI persis seperti sebelumnya.
    private static let embedAssetMaxBytes = 1024 * 1024
    private static let embedAssetsBudgetBytes = 8 * 1024 * 1024

    /// URL skema untuk satu kunci aset (kunci di-encode penuh,
    /// termasuk "/", supaya handler memetakannya persis).
    static func assetURLString(key: String) -> String {
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-._~"))
        let encoded = key.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? key
        return "c2v-asset://a/\(encoded)"
    }

    /// URL skema path-preserving untuk aset public/: struktur folder
    /// dipertahankan (c2v-asset://a/vendor/three.js) supaya URL
    /// relatif di dalam player.html (./vendor/..., @font-face,
    /// importmap) ter-resolve ke aset yang sama. Handler memetakan
    /// path -> kunci public-relatif di map, bukan filesystem.
    static func publicAssetURLString(relPublic: String) -> String {
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-._~"))
        let encoded = relPublic.split(separator: "/").map {
            String($0).addingPercentEncoding(
                withAllowedCharacters: allowed) ?? String($0)
        }.joined(separator: "/")
        return "c2v-asset://a/\(encoded)"
    }

    private static func makeAssetDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "code2video-assets-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func importZip(url: URL) throws -> ImportedProject {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > maxZipBytes {
            throw ProjectImportError.message(
                "ZIP terlalu besar (\(size / 1024 / 1024) MB, maks 512 MB); kecilkan proyek / kompres asetnya")
        }
        let data = try Data(contentsOf: url)
        // ZIP 0 byte: jangan teruskan pointer yang bisa nil ke FFI
        // Rust; error jelas saja.
        guard !data.isEmpty else {
            throw ProjectImportError.message(
                "ZIP kosong (0 byte); file-nya belum terunduh/terpindah utuh?")
        }

        let json: String = data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress
            return String(cString: c2v_zip_entries(ptr, data.count))
        }
        if json.hasPrefix("ERR:") {
            throw ProjectImportError.message(String(json.dropFirst(4)))
        }
        let entries = try JSONDecoder().decode([ZipEntry].self, from: Data(json.utf8))
        guard entries.count <= maxEntries else {
            throw ProjectImportError.message(
                "ZIP berisi \(entries.count) file (maks \(maxEntries)); hapus node_modules dari ZIP")
        }

        // Akar proyek = folder yang mengandung src/index.*
        let indexNames = ["src/index.ts", "src/index.tsx", "src/index.js",
                          "src/index.jsx", "src/index.mjs"]
        let candidates = entries.filter { e in
            !e.name.contains("__MACOSX")
                && indexNames.contains(where: { e.name.hasSuffix($0) })
        }.sorted { $0.name.count < $1.name.count }
        let prefix: String
        if let indexEntry = candidates.first,
           let matched = indexNames.first(where: { indexEntry.name.hasSuffix($0) }) {
            prefix = String(indexEntry.name.dropLast(matched.count))
        } else {
            // Bukan src/index: format mesin dulu (persis lama),
            // lalu entry lain (package.json/index bersarang/
            // src/Root/file registerRoot) diputuskan bundler Rust.
            if let mesin = try importMesin(url: url, entries: entries, data: data) {
                return mesin
            }
            let codeExts = [".ts", ".tsx", ".js", ".jsx", ".mjs"]
            let entryNames = ["index.", "Root.", "main.", "entry.", "app."]
            let fallback = entries.filter { e in
                let name = e.name
                let base = name.split(separator: "/").last.map(String.init) ?? name
                return !name.contains("__MACOSX")
                    && !name.contains("node_modules/")
                    && (base == "package.json"
                        || (codeExts.contains(where: { name.hasSuffix($0) })
                            && (name.hasPrefix("src/") || name.contains("/src/")
                                || entryNames.contains(where: { base.hasPrefix($0) }))))
            }.sorted { $0.name.count < $1.name.count }.first
            guard let fallback else {
                if entries.contains(where: {
                    $0.name.hasSuffix(".py") || $0.name.hasSuffix("requirements.txt")
                }) {
                    throw ProjectImportError.message(
                        "ZIP ini proyek Python (render.py), bukan Remotion/mesin — Python tidak bisa jalan di HP. Render di komputer/Colab sesuai BACA-DULU.txt, atau pakai versi Remotion-nya.")
                }
                throw ProjectImportError.message(
                    "entry proyek tidak ditemukan di ZIP (dicari src/index.ts(x), package.json, index.ts(x), src/Root.ts(x)), dan bukan format mesin (video.json + scripts/mesin.js). Ini bukan proyek Remotion?")
            }
            if let r = fallback.name.range(of: "/src/") {
                prefix = String(fallback.name[..<r.lowerBound]) + "/"
            } else if fallback.name.hasPrefix("src/") {
                prefix = ""
            } else if let slash = fallback.name.lastIndex(of: "/") {
                prefix = String(fallback.name[...slash])
            } else {
                prefix = ""
            }
        }
        let projectName = prefix.split(separator: "/").last.map(String.init)
            ?? url.deletingPathExtension().lastPathComponent

        var manifest: [String: String] = [:]
        var assets: [String: String] = [:]
        var assetFiles: [String: C2VAssetFile] = [:]
        var assetDir: URL?
        var assetSeq = 0
        var embeddedBytes = 0
        var audioCandidates: [(name: String, rel: String, entry: ZipEntry)] = []
        let sourceExts = [".ts", ".tsx", ".js", ".jsx", ".mjs", ".json",
                          ".css", ".scss", ".sass", ".less", ".svg"]
        let audioExts = [".mp3", ".m4a", ".wav", ".aac", ".flac", ".caf", ".aiff"]
        // Aset biner yang di-embed ke __assets sebagai data URI:
        // gambar/font public/ (staticFile) DAN gambar/font/audio/
        // video src/ (import './logo.png' dll. — bundler me-resolve
        // ke __assetValue('src/...'), jadi file-nya wajib ada di
        // __assets; URL relatif gagal di halaman app).
        let assetMimes: [String: String] = [
            ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
            ".gif": "image/gif", ".webp": "image/webp", ".svg": "image/svg+xml",
            ".avif": "image/avif", ".ico": "image/x-icon",
            ".ttf": "font/ttf", ".otf": "font/otf",
            ".woff": "font/woff", ".woff2": "font/woff2",
            ".eot": "application/vnd.ms-fontobject",
            ".mp3": "audio/mpeg", ".wav": "audio/wav", ".m4a": "audio/mp4",
            ".aac": "audio/aac", ".ogg": "audio/ogg", ".flac": "audio/flac",
            ".mp4": "video/mp4", ".webm": "video/webm",
            ".mov": "video/quicktime",
            ".glb": "model/gltf-binary", ".gltf": "model/gltf+json",
            // Aset web public/ (player.html + vendor three dll.):
            // dulu dibuang saat impor -> iframe staticFile kosong,
            // preview hitam. Sekarang disajikan dari disk.
            ".html": "text/html", ".htm": "text/html",
            ".js": "text/javascript", ".mjs": "text/javascript",
            ".css": "text/css", ".json": "application/json",
            ".txt": "text/plain", ".xml": "application/xml",
            ".wasm": "application/wasm",
        ]
        let webExts: Set<String> = [".html", ".htm", ".js", ".mjs",
                                    ".css", ".json", ".txt", ".xml",
                                    ".wasm"]
        // Proyek ber-iframe HTML di public/ mereferensikan aset
        // lain secara relatif (vendor/font/gambar): semua aset
        // public/ proyek seperti itu wajib disk + URL path,
        // data URI tidak punya base untuk URL relatif.
        // Proyek tanpa HTML public tidak berubah sama sekali.
        let hasPublicHTML = entries.contains {
            $0.name.hasPrefix(prefix + "public/")
                && ($0.name.lowercased().hasSuffix(".html")
                    || $0.name.lowercased().hasSuffix(".htm"))
        }
        // Audio/video public/ ditangani native (mux/placeholder),
        // bukan __assets: jangan embed data URI raksasa yang tak dipakai.
        let avExts: Set<String> = [".mp3", ".wav", ".m4a", ".aac", ".ogg",
                                   ".flac", ".mp4", ".webm", ".mov"]
        let maxAssetBytes = 96 * 1024 * 1024

        var manifestBytes = 0
        var assetsBytes = 0
        for entry in entries where entry.name.hasPrefix(prefix) && !entry.name.hasSuffix("/") {
            let rel = String(entry.name.dropFirst(prefix.count))
            if rel.contains("__MACOSX") || rel.hasPrefix("node_modules/")
                || rel.contains("/node_modules/") { continue }
            let lower = rel.lowercased()
            let isSource = sourceExts.contains(where: { lower.hasSuffix($0) })
                && !lower.hasSuffix("package-lock.json")
                && !lower.hasSuffix("tsconfig.json")
            let isAudio = rel.hasPrefix("public/")
                && audioExts.contains(where: { lower.hasSuffix($0) })
            let assetExt = assetMimes.keys.first(where: { lower.hasSuffix($0) })
            let isAsset = assetExt != nil
                && ((rel.hasPrefix("src/") && !webExts.contains(assetExt!))
                    || (rel.hasPrefix("public/") && !avExts.contains(assetExt!)))
            guard isSource || isAudio || isAsset else { continue }
            if isAudio {
                audioCandidates.append(((rel as NSString).lastPathComponent, rel, entry))
                continue
            }
            // Aset biner di atas cap dilewati tanpa diekstrak (bukan
            // menggagalkan impor); __assetValue nanti error jelas
            // menyebut path-nya bila memang diimpor proyek.
            if isAsset && !isSource && entry.size > maxAssetBytes { continue }
            let raw = try extract(entry: entry, from: data)
            if isSource && !rel.hasPrefix("public/") {
                manifestBytes += raw.count
                guard manifestBytes <= maxManifestBytes else {
                    throw ProjectImportError.message(
                        "kode sumber proyek terlalu besar (maks 64 MB); hapus file besar dari ZIP")
                }
                manifest[rel] = String(decoding: raw, as: UTF8.self)
            }
            if isAsset, let ext = assetExt, raw.count <= maxAssetBytes {
                assetsBytes += raw.count
                guard assetsBytes <= maxAssetsBytes else {
                    throw ProjectImportError.message(
                        "aset biner proyek terlalu besar (maks total 256 MB); kompres gambar/font/audio-nya")
                }
                // Kecil = data URI lama. Besar = file di disk +
                // URL skema per kunci (handler memetakan kunci ->
                // file yang sama; shell hanya berisi URL pendek,
                // bukan base64 yang terduplikasi di 3 kunci).
                let keys = rel.hasPrefix("public/")
                    ? [rel, (rel as NSString).lastPathComponent,
                       String(rel.dropFirst("public/".count))]
                    : [rel]
                // Data URI tidak diduplikasi ke kunci basename:
                // __assetValue sudah fallback basename unik, dan
                // duplikasi base64 di JSON shell itu kelas OOM ini.
                let embedKeys = rel.hasPrefix("public/")
                    ? [rel, String(rel.dropFirst("public/".count))]
                    : [rel]
                let forceDisk = rel.hasPrefix("public/")
                    && (hasPublicHTML || webExts.contains(ext))
                if !forceDisk && raw.count <= embedAssetMaxBytes
                    && embeddedBytes + raw.count <= embedAssetsBudgetBytes {
                    embeddedBytes += raw.count
                    let uri = "data:\(assetMimes[ext]!);base64,\(raw.base64EncodedString())"
                    for key in embedKeys { assets[key] = uri }
                } else {
                    if assetDir == nil { assetDir = try makeAssetDir() }
                    assetSeq += 1
                    let fileURL = assetDir!.appendingPathComponent(
                        "\(assetSeq)\(ext)")
                    try raw.write(to: fileURL)
                    let file = C2VAssetFile(url: fileURL,
                                            mime: assetMimes[ext]!)
                    let diskURL = rel.hasPrefix("public/")
                        ? publicAssetURLString(
                            relPublic: String(rel.dropFirst("public/".count)))
                        : nil
                    for key in keys {
                        assets[key] = diskURL ?? assetURLString(key: key)
                        assetFiles[key] = file
                    }
                }
            }
        }
        // Audio: utamakan audio.mp3, selain itu urutan nama pertama.
        audioCandidates.sort {
            ($0.name == "audio.mp3" ? 0 : 1, $0.name) < ($1.name == "audio.mp3" ? 0 : 1, $1.name)
        }
        var audioURL: URL?
        var audioName: String?
        if let chosen = audioCandidates.first {
            let raw = try extract(entry: chosen.entry, from: data)
            let tmp = c2vTmpURL(stem: "audio",
                                ext: (chosen.rel as NSString).pathExtension)
            try raw.write(to: tmp)
            audioURL = tmp
            audioName = chosen.name
        }

        let manifestData = try JSONSerialization.data(withJSONObject: manifest)
        let manifestJSON = String(decoding: manifestData, as: UTF8.self)
        let bundle = manifestJSON.withCString { String(cString: c2v_bundle_project($0)) }
        if bundle.hasPrefix("ERR:") {
            if let assetDir {
                try? FileManager.default.removeItem(at: assetDir)
            }
            throw ProjectImportError.message(String(bundle.dropFirst(4)))
        }
        return ImportedProject(name: projectName, bundleJS: bundle,
                               audioURL: audioURL, audioName: audioName,
                               assets: assets, assetFiles: assetFiles,
                               assetDir: assetDir)
    }

    /// Format mesin: video.json + scripts/mesin.js (+ assets/three.min.js,
    /// assets/font.ttf, vo.mp3). Bundle = global spec/VO/font + three +
    /// mesin.js + shim Rust (__getConfig/__capture/__setFrame, sintesis
    /// musik+SFX jadi WAV yang diambil ProjectEngine).
    /// Mengembalikan nil bila format ini tidak ada di ZIP.
    private static func importMesin(url: URL, entries: [ZipEntry],
                                    data: Data) throws -> ImportedProject? {
        let names = entries.map(\.name).filter { !$0.contains("__MACOSX") }
        let prefixes = names.compactMap { name -> String? in
            guard name.hasSuffix("video.json") else { return nil }
            let prefix = String(name.dropLast("video.json".count))
            guard prefix.isEmpty || prefix.hasSuffix("/") else { return nil }
            return names.contains(prefix + "scripts/mesin.js") ? prefix : nil
        }.sorted { $0.count < $1.count }
        guard let prefix = prefixes.first else { return nil }
        func entry(_ rel: String) -> ZipEntry? {
            entries.first { $0.name == prefix + rel }
        }
        guard let specEntry = entry("video.json"),
              let mesinEntry = entry("scripts/mesin.js") else { return nil }
        let spec = String(decoding: try extract(entry: specEntry, from: data),
                          as: UTF8.self)
        // Validasi ukuran/durasi sejak impor (pesan jelas, bukan gagal render).
        let cfgCheck = spec.withCString {
            String(cString: c2v_mesin_config($0, 0))
        }
        if cfgCheck.hasPrefix("ERR:") {
            // Durasi mungkin hanya dari vo.mp3; ukuran tetap wajib valid.
            let msg = String(cfgCheck.dropFirst(4))
            if msg.contains("ukuran") {
                throw ProjectImportError.message(msg)
            }
        }
        let mesinJS = String(decoding: try extract(entry: mesinEntry, from: data),
                             as: UTF8.self)
        var threeJS = ""
        var vendorMarker = ""
        if let threeEntry = entry("assets/three.min.js") {
            threeJS = String(decoding: try extract(entry: threeEntry, from: data),
                             as: UTF8.self) + "\n"
        } else {
            // Pakai vendor three bawaan app lewat penanda shell.
            vendorMarker = "/*c2v-three*/"
        }
        // Font/VO mesin ke disk + URL skema (fetch di shim), bukan
        // base64 di bundle: VO panjang = salinan base64 besar di
        // tiap webview (preview + render).
        var assetFiles: [String: C2VAssetFile] = [:]
        var assetDir: URL?
        func storeMesinAsset(key: String, ext: String, mime: String,
                             raw: Data) throws -> String {
            if assetDir == nil { assetDir = try makeAssetDir() }
            let fileURL = assetDir!.appendingPathComponent(
                "\(assetFiles.count + 1)\(ext)")
            try raw.write(to: fileURL)
            assetFiles[key] = C2VAssetFile(url: fileURL, mime: mime)
            return "\"" + assetURLString(key: key) + "\""
        }
        var fontURL = "null"
        if let fontEntry = entry("assets/font.ttf") {
            fontURL = try storeMesinAsset(
                key: "__mesin/font.ttf", ext: ".ttf", mime: "font/ttf",
                raw: try extract(entry: fontEntry, from: data))
        }
        // VO: vo.mp3 di akar proyek, cadangan audio.mp3 / mp3 pertama.
        let voEntry = entry("vo.mp3") ?? entry("audio.mp3") ?? entries.first {
            $0.name.hasPrefix(prefix) && !$0.name.dropFirst(prefix.count).contains("/")
                && $0.name.lowercased().hasSuffix(".mp3")
        }
        var audioURL: URL?
        var audioName: String?
        var voURL = "null"
        if let voEntry {
            let raw = try extract(entry: voEntry, from: data)
            voURL = try storeMesinAsset(
                key: "__mesin/vo.mp3", ext: ".mp3", mime: "audio/mpeg",
                raw: raw)
            let tmp = c2vTmpURL(stem: "vo", ext: "mp3")
            try raw.write(to: tmp)
            audioURL = tmp
            audioName = (voEntry.name as NSString).lastPathComponent
        }
        let specJSON = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        let shim = String(cString: c2v_mesin_shim_js())
        // window.THREE dipasang DARI vendor (window.__THREE, dimuat
        // shell sebelum bundle ini) atau three.min.js lokal SEBELUM
        // mesin.js jalan: mesin.js memakai global THREE di top-level,
        // alias di shim (setelah mesin.js) datang terlambat.
        let threeAlias = "if(window.__THREE&&!window.THREE)window.THREE=window.__THREE;"
            + "if(window.THREE&&!window.__THREE)window.__THREE=window.THREE;\n"
        let bundle = vendorMarker
            + "window.__mesinSpec=\(specJSON);window.__mesinVoUrl=\(voURL);"
            + "window.__mesinFontUrl=\(fontURL);\n"
            + threeJS + threeAlias + mesinJS + "\n" + shim
        let projectName = prefix.split(separator: "/").last.map(String.init)
            ?? url.deletingPathExtension().lastPathComponent
        return ImportedProject(name: projectName, bundleJS: bundle,
                               audioURL: audioURL, audioName: audioName,
                               assets: [:], assetFiles: assetFiles,
                               assetDir: assetDir, isMesin: true)
    }

    /// Ekstrak satu entry: stored disalin, deflate di-inflate.
    /// Catatan Compression framework: COMPRESSION_ZLIB di
    /// compression_decode_buffer mengharapkan stream DEFLATE mentah
    /// (tanpa header zlib 2 byte) — persis format method 8 di ZIP.
    private static func extract(entry: ZipEntry, from data: Data) throws -> Data {
        // Ukuran dari header ZIP tidak dipercaya: negatif/raksasa/
        // overflow jadi error jelas, bukan crash subdata/Data(count:).
        guard entry.dataOffset >= 0, entry.compressedSize >= 0, entry.size >= 0,
              entry.size <= maxEntryBytes,
              entry.dataOffset <= data.count,
              entry.compressedSize <= data.count - entry.dataOffset else {
            throw ProjectImportError.message(
                "ZIP rusak: entry \(entry.name) di luar file atau ukurannya tidak wajar")
        }
        let start = entry.dataOffset
        let end = start + entry.compressedSize
        let compressed = data.subdata(in: start..<end)
        if entry.method == 0 {
            guard compressed.count == entry.size else {
                throw ProjectImportError.message(
                    "ZIP rusak: entry \(entry.name) ukuran stored tidak cocok")
            }
            return compressed
        }
        guard entry.method == 8 else {
            let methodName: String
            switch entry.method {
            case 12: methodName = "bzip2"
            case 14: methodName = "LZMA"
            case 93: methodName = "zstd"
            case 9: methodName = "deflate64"
            default: methodName = "metode \(entry.method)"
            }
            throw ProjectImportError.message(
                "ZIP memakai kompresi \(methodName) yang belum didukung (\(entry.name)); buat ulang ZIP dengan deflate biasa")
        }
        if entry.size == 0 { return Data() }
        // Entry deflate berukuran >0 tapi data terkompresi kosong =
        // ZIP rusak; tanpa guard ini baseAddress! di bawah bisa
        // force-unwrap pointer nil dari Data kosong.
        guard !compressed.isEmpty else {
            throw ProjectImportError.message(
                "ZIP rusak: entry \(entry.name) tidak punya data terkompresi")
        }
        var dst = Data(count: entry.size)
        let written: Int = dst.withUnsafeMutableBytes { dstRaw in
            compressed.withUnsafeBytes { srcRaw in
                compression_decode_buffer(
                    dstRaw.bindMemory(to: UInt8.self).baseAddress!, entry.size,
                    srcRaw.bindMemory(to: UInt8.self).baseAddress!, compressed.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == entry.size else {
            throw ProjectImportError.message("Gagal inflate \(entry.name)")
        }
        return dst
    }
}
