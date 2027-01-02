import Foundation
import WebKit
import AVFoundation
import UIKit

struct ProjectConfig: Decodable {
    var id: String
    var width: Int
    var height: Int
    var fps: Int
    var durationInFrames: Int
    var durationSeconds: Double { Double(durationInFrames) / Double(max(fps, 1)) }

    /// Validasi config dari JS proyek: negatif/nol/raksasa/ganjil jadi
    /// error jelas di sini, bukan crash UInt32()/CMTimeScale atau
    /// writer yang gagal misterius di tengah render.
    func validate() throws {
        try c2vValidateDimensions(width: width, height: height, fps: fps)
        guard durationInFrames >= 1 else {
            throw RenderError.jsError(
                "config tidak valid: durationInFrames \(durationInFrames) harus minimal 1")
        }
        // Cap 1 jam: di atas itu hampir pasti config salah (mis.
        // milidetik dikira frame) dan render tidak akan selesai.
        guard durationInFrames <= fps * 3600, durationSeconds <= 3600 else {
            throw RenderError.jsError(
                "config tidak valid: durasi \(durationInFrames) frame @\(fps)fps (\(Int(durationSeconds)) detik) melebihi batas 1 jam")
        }
    }
}

/// Mesin render proyek Remotion ZIP: bundle JS dari Rust dijalankan di
/// WKWebView, frame diambil deterministik lewat __captureAsync(frame)
/// (menunggu delayRender; hasil Promise tidak diterima sebagai string),
/// audio public/*.mp3 di-mux sebagai AAC.
@MainActor
final class ProjectEngine: ObservableObject {
    @Published var isRendering = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var statusText: String = ""
    @Published var config: ProjectConfig?
    @Published var audioWarning: String?
    /// Frame checkpoint render proyek aktif (0 = tidak ada);
    /// tombol render jadi "Lanjutkan" bila >0.
    @Published var resumeFrame: Int = 0

    private var cancelRequested = false
    // Flag proses web dipisah per webview: preview dan render adalah
    // WKWebView berbeda. Satu flag bersama bikin proses preview yang
    // mati membatalkan render yang sehat, dan proses render yang mati
    // meracuni scrub preview selamanya (sampai proyek dimuat ulang).
    private var previewProcessTerminated = false
    private var renderProcessTerminated = false
    private var webView: WKWebView?
    private var previewDelegate: LoadDelegate?
    private var renderDelegate: LoadDelegate?
    private var mixFetchInFlight = false
    private var previewInFlight = false
    private var pendingPreviewFrame: Int?
    /// Handler skema c2v-asset:// bersama preview+render; map file
    /// diganti per proyek yang dimuat.
    private let assetHandler = C2VAssetSchemeHandler()
    private var lastPreviewFrame = 0
    private(set) var project: ImportedProject?

    func cancel() { cancelRequested = true }

    /// Error abort yang sedang berlaku (proses web mati / batal).
    /// Proses yang relevan tergantung fase: render memakai webview
    /// render, load memakai webview preview.
    private func abortError() -> Error? {
        let terminated = isRendering ? renderProcessTerminated
                                     : previewProcessTerminated
        if terminated {
            return RenderError.jsError(
                "proses web WKWebView berhenti (memori penuh?); coba lagi atau turunkan resolusi proyek")
        }
        if cancelRequested { return RenderError.cancelled }
        return nil
    }

    private var abort: @MainActor () -> Error? {
        { [weak self] in self?.abortError() }
    }

    /// Vendor three.js 0.169.0 (Code2Video/Vendor/three-vendor.js),
    /// dimuat hanya untuk proyek berpenanda /*c2v-three*/ dari bundler.
    private static let threeVendorJS: String? = {
        guard let url = Bundle.main.url(forResource: "three-vendor", withExtension: "js"),
              let js = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return js
    }()

    /// Escape agar string proyek berisi "</script>" tidak memutus shell.
    private static func escapeScript(_ js: String) -> String {
        js.replacingOccurrences(of: "</script", with: "<\\/script",
                                options: .caseInsensitive)
    }

    /// Penangkap error JS pertama saat shell dimuat, dipasang
    /// SEBELUM aset/vendor/bundle. SyntaxError di script bundle
    /// tidak bisa ditangkap try/catch di script yang sama (seluruh
    /// script gagal parse, __getConfig tidak pernah terdaftar) —
    /// window.onerror yang menerimanya. Hanya error pertama dan
    /// hanya sebelum config terbaca (__config terisi) yang disimpan,
    /// supaya error async benign saat render tidak menggagalkan
    /// proyek yang sudah jalan. Cerminan di ShellHtml.kt.
    static let errorCaptureScript = """
    <script>(function(){window.__bundleError=window.__bundleError||null;\
    function cap(m){if(!window.__bundleError&&!window.__config&&m)\
    window.__bundleError=String(m).slice(0,2000);}\
    window.addEventListener('error',function(e){if(e&&e.message)\
    cap(e.message+(e.lineno?' (baris '+e.lineno+(e.colno?':'+e.colno:'')+')':''));},true);\
    window.addEventListener('unhandledrejection',function(e){var r=e&&e.reason;\
    cap('unhandledrejection: '+((r&&r.stack)||r));});})();</script>
    """

    static func shellHTML(bundleJS: String, assets: [String: String] = [:]) -> String {
        let vendorJS = threeVendorJS ?? "window.__vendorMissing=true;"
        let vendor = bundleJS.hasPrefix("/*c2v-three*/")
            ? "<script>try{" + escapeScript(vendorJS)
                + "}catch(e){window.__bundleError=window.__bundleError||('vendor three: '+(e&&e.stack||e));}</script>"
            : ""
        // JSON aset ditanam di <script>: "<" di-escape jadi < supaya
        // nama file / data URI berisi "</script>" atau "<!--" tidak
        // bisa memutus shell. Escape ini valid di string JSON.
        let assetsJSON = ((try? JSONSerialization.data(withJSONObject: assets))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>html,body{margin:0;padding:0;background:#000;height:100%;overflow:hidden}
        #root{position:absolute;inset:0}canvas{width:100%;height:100%;display:block}</style>
        </head><body><div id="root"></div>
        \(Self.errorCaptureScript)
        <script>window.__assets=\(assetsJSON);</script>
        \(vendor)
        <script>try{\(escapeScript(bundleJS))}catch(e){window.__bundleError=window.__bundleError||String(e&&e.stack||e);}</script>
        </body></html>
        """
    }

    /// Pesan asli exception JS dari WKWebView (bukan generik
    /// "A JavaScript exception occurred").
    static func jsErrorMessage(_ error: Error) -> String {
        if let renderError = error as? RenderError,
           let description = renderError.errorDescription {
            return description
        }
        let ns = error as NSError
        if let msg = ns.userInfo["WKJavaScriptExceptionMessage"] as? String,
           !msg.isEmpty {
            return msg
        }
        return error.localizedDescription
    }

    /// evaluateJavaScript dengan timeout+batal, error JS dipetakan ke
    /// pesan asli exception-nya.
    private func evaluate(_ wv: WKWebView, _ js: String, timeout: TimeInterval,
                          label: String) async throws -> Any? {
        do {
            return try await c2vEvaluateJS(wv, js, timeout: timeout,
                                           label: label, abort: abort)
        } catch let error as RenderError {
            throw error
        } catch {
            throw RenderError.jsError(Self.jsErrorMessage(error))
        }
    }

    /// Eval capture (start/poll/chunk): kegagalan "unsupported
    /// type" dari WKWebView dicoba ulang eval yang sama maks 10x
    /// backoff 0,5..5 dtk (total ~30 dtk; hasil capture tetap
    /// tersimpan di JS, retry tidak menggambar ulang frame).
    /// Render panjang/panas (knalpot frame 2958/2989 build 22)
    /// menolak eval pendek sekalipun; 3x retry tidak cukup.
    /// Error lain tidak di-retry.
    private func evaluateCaptureRetry(_ wv: WKWebView, _ js: String,
                                      timeout: TimeInterval,
                                      label: String) async throws -> Any? {
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await evaluate(wv, js, timeout: timeout,
                                          label: label)
            } catch let error as RenderError {
                let text = error.errorDescription ?? ""
                guard text.contains("unsupported type"), attempt < 10,
                      abortError() == nil else { throw error }
                statusText = "Menunggu mesin render pulih… (\(attempt)/10)"
                try? await Task.sleep(nanoseconds:
                    UInt64(min(attempt, 10)) * 500_000_000)
            }
        }
    }

    /// Muat bundle ke WebView dan baca config komposisi.
    func load(project: ImportedProject) async throws -> ProjectConfig {
        // Guard load/render ganda: tidak menimpa webview, delegate,
        // atau continuation pemuatan yang sedang jalan.
        guard !isLoading, !isRendering else {
            throw RenderError.writerFailed(
                isRendering ? "render masih berjalan" : "proyek lain masih dimuat")
        }
        isLoading = true
        cancelRequested = false
        previewProcessTerminated = false
        defer { isLoading = false }
        c2vCleanupOldTmpFiles()
        if let oldDir = self.project?.assetDir, oldDir != project.assetDir {
            try? FileManager.default.removeItem(at: oldDir)
        }
        assetHandler.files = project.assetFiles
        self.project = project
        config = nil
        resumeFrame = 0
        // Peringatan audio proyek sebelumnya jangan ikut tampil di
        // proyek yang baru dimuat ini.
        audioWarning = nil
        let wv = await makeWebView(width: 1080, height: 1920)
        webView = wv
        do {
            previewDelegate = try await c2vLoadHTML(
                Self.shellHTML(bundleJS: project.bundleJS, assets: project.assets),
                in: wv, abort: abort,
                onTerminate: { [weak self] in self?.previewProcessTerminated = true })
            try await waitReady(wv)
            let js = String(cString: c2v_project_config_js())
            let result = try await evaluate(wv, js, timeout: 15, label: "config")
            guard let text = result as? String else {
                throw RenderError.jsError("config komposisi tidak terbaca")
            }
            if text.hasPrefix("ERR:") {
                throw RenderError.jsError(String(text.dropFirst(4)))
            }
            let cfg: ProjectConfig
            do {
                cfg = try JSONDecoder().decode(ProjectConfig.self, from: Data(text.utf8))
            } catch {
                throw RenderError.jsError(
                    "config komposisi tidak valid (\(error.localizedDescription)); config mentah: \(String(text.prefix(200)))")
            }
            try cfg.validate()
            config = cfg
            resumeFrame = checkpointResumeFrame(project: project, cfg: cfg)
            await fetchMixIfNeeded(wv)
            // Preview frame 30: frame 0 sering fade-in hitam penuh.
            _ = try? await preview(frame: min(30, max(cfg.durationInFrames - 1, 0)))
            return cfg
        } catch {
            // Load gagal: jangan tinggalkan webview/config separuh jadi
            // yang bisa di-render atau di-scrub UI.
            config = nil
            webView = nil
            previewDelegate = nil
            throw error
        }
    }

    /// WebView preview untuk UI (scrub slider memanggil __setFrame).
    func previewWebView() -> WKWebView? { webView }

    /// Scrub preview dengan conflation: panggilan saat preview lain
    /// masih jalan tidak menumpuk evaluateJavaScript — hanya frame
    /// terakhir yang diminta yang dijalankan setelahnya. Frame
    /// di-clamp ke rentang komposisi.
    func preview(frame: Int) async throws {
        // isLoading tidak memblokir: load() sendiri memanggil preview
        // frame awal. UI men-disable slider selama loading.
        guard !isRendering, let wv = webView else { return }
        let maxFrame = max((config?.durationInFrames ?? 1) - 1, 0)
        let clamped = min(max(frame, 0), maxFrame)
        lastPreviewFrame = clamped
        if previewInFlight {
            pendingPreviewFrame = clamped
            return
        }
        previewInFlight = true
        defer {
            previewInFlight = false
            pendingPreviewFrame = nil
        }
        var target: Int? = clamped
        while let current = target {
            target = nil
            try await setPreviewFrame(wv, frame: current)
            // delayRender yang dibuat effect frame ini (font/gambar
            // async) ditunggu dulu, lalu frame yang sama digambar
            // ulang supaya preview tidak hitam/kosong. Scrub ke frame
            // lain membatalkan penantian ini (conflation di bawah).
            var rounds = 0
            while rounds < 3 {
                let outcome = try await waitPendingDelay(wv, frame: current)
                if outcome == .superseded || outcome == .settledClean { break }
                rounds += 1
                try await setPreviewFrame(wv, frame: current)
            }
            if let pending = pendingPreviewFrame, pending != current {
                target = pending
            }
            pendingPreviewFrame = nil
        }
    }

    private enum DelayWaitOutcome { case settledClean, settledAfterWait, superseded }

    /// Satu kali __setFrame preview; error JS diteruskan apa adanya.
    private func setPreviewFrame(_ wv: WKWebView, frame: Int) async throws {
        let js = String(cString: c2v_project_preview_js(UInt32(frame)))
        // Preview tidak ikut batal render (cancelRequested basi);
        // hanya proses web mati yang mengabort.
        let result: Any?
        do {
            result = try await c2vEvaluateJS(
                wv, js, timeout: 10, label: "preview frame \(frame)",
                abort: { [weak self] in
                    (self?.previewProcessTerminated ?? false)
                        ? RenderError.jsError("proses web WKWebView berhenti (memori penuh?)")
                        : nil
                })
        } catch let error as RenderError {
            throw error
        } catch {
            throw RenderError.jsError(Self.jsErrorMessage(error))
        }
        if let text = result as? String, text.hasPrefix("ERR:") {
            throw RenderError.jsError(
                String(text.dropFirst(text.hasPrefix("ERR:js:") ? 7 : 4)))
        }
    }

    /// Poll __pendingDelayCount() sampai 0 (maks 30 detik). Format
    /// mesin tidak punya fungsi itu = 0 = langsung beres. Scrub ke
    /// frame lain (.superseded) menghentikan penantian lebih awal;
    /// timeout jadi error jelas, bukan preview menggantung.
    private func waitPendingDelay(_ wv: WKWebView, frame: Int) async throws -> DelayWaitOutcome {
        let deadline = Date().addingTimeInterval(30)
        var hadPending = false
        while true {
            if previewProcessTerminated {
                throw RenderError.jsError(
                    "proses web WKWebView berhenti (memori penuh?)")
            }
            if let pending = pendingPreviewFrame, pending != frame {
                return .superseded
            }
            // Sama seperti setPreviewFrame: batal render basi tidak
            // ikut mengabort preview, hanya proses web mati.
            let result: Any?
            do {
                result = try await c2vEvaluateJS(
                    wv,
                    "(typeof window.__pendingDelayCount==='function')?window.__pendingDelayCount():0",
                    timeout: 5, label: "poll delayRender preview frame \(frame)",
                    abort: { [weak self] in
                        (self?.previewProcessTerminated ?? false)
                            ? RenderError.jsError("proses web WKWebView berhenti (memori penuh?)")
                            : nil
                    })
            } catch let error as RenderError {
                throw error
            } catch {
                throw RenderError.jsError(Self.jsErrorMessage(error))
            }
            let count = (result as? NSNumber)?.intValue ?? 0
            if count <= 0 {
                return hadPending ? .settledAfterWait : .settledClean
            }
            hadPending = true
            if Date() > deadline {
                throw RenderError.jsError(
                    "delayRender preview frame \(frame) tidak selesai dalam 30 detik (\(count) handle masih pending); continueRender tidak dipanggil")
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Capture satu frame render menunggu delayRender: mulai
    /// __captureAsync (format mesin tanpa fungsi itu jatuh ke
    /// __capture sinkron), hasilnya disimpan JS ke
    /// window.__c2vCaptureResult lalu di-poll native. Promise TIDAK
    /// pernah diterima sebagai string: hanya string dataURL/ERR:
    /// yang lolos, tipe lain jadi error jelas. Timeout total 60
    /// detik (bundle sendiri menyerah di 25 detik dengan ERR:).
    /// Capture dengan pemulihan tuntas: retry eval sabar di dalam
    /// captureFrameOnce; bila tetap "unsupported type", webview
    /// render dimuat ulang (bundle sama) dan frame deterministik
    /// yang sama dicapture ulang, maks 2x reload. Error lain
    /// (batal/proses mati/JS proyek) tidak di-retry/reload.
    private func captureFrame(_ wv: inout WKWebView, frame: Int,
                              reload: () async throws -> WKWebView)
        async throws -> String {
        var reloads = 0
        while true {
            do {
                return try await captureFrameOnce(wv, frame: frame)
            } catch let error as RenderError {
                let text = error.errorDescription ?? ""
                guard text.contains("unsupported type"), reloads < 2,
                      abortError() == nil else { throw error }
                reloads += 1
                statusText = "Memuat ulang mesin render… (\(reloads)/2)"
                wv.stopLoading()
                renderProcessTerminated = false
                wv = try await reload()
            }
        }
    }

    private func captureFrameOnce(_ wv: WKWebView, frame: Int) async throws -> String {
        // Kerja capture berat TIDAK dijalankan sinkron di dalam
        // evaluateJavaScript: eval hanya menjadwalkan setTimeout
        // lalu langsung kembali 'WAIT', frame digambar di task
        // timer, hasil di-poll. Eval sinkron yang menggambar frame
        // three.js penuh (reflection+bloom+tokoh) di frame transisi
        // knalpot-brong 2058 ditolak WKWebView sebagai
        // "result of an unsupported type" walau script-nya
        // mengembalikan string 'WAIT' (terbukti di Chromium frame
        // yang sama keluar dataURL string normal).
        let startJS = """
        (function(){try{
        if(window.__bundleError)return 'ERR:js:'+window.__bundleError;
        if(typeof window.__captureAsync!=='function'&&typeof window.__capture!=='function')
          return 'ERR:js:bundle gagal dimuat: __capture tidak terdaftar (kemungkinan syntax error di bundle/vendor)';
        window.__c2vCaptureResult=null;
        setTimeout(function(){try{
        var p=(typeof window.__captureAsync==='function')
          ?window.__captureAsync(\(frame)):window.__capture(\(frame));
        Promise.resolve(p).then(function(v){
          window.__c2vCaptureResult=(typeof v==='string')?v
            :'ERR:capture frame \(frame) mengembalikan '+(v===null?'null':typeof v)+' bukan string dataURL';
        },function(e){
          window.__c2vCaptureResult='ERR:js:'+(window.__errText?window.__errText(e):String(e&&e.stack||e));
        });
        }catch(e){window.__c2vCaptureResult='ERR:js:'+(window.__errText?window.__errText(e):String(e&&e.stack||e));}},0);
        return 'WAIT';
        }catch(e){return 'ERR:js:'+(window.__errText?window.__errText(e):String(e&&e.stack||e));}})()
        """
        let started = try await evaluateCaptureRetry(
            wv, startJS, timeout: 30, label: "capture-start frame \(frame)")
        guard let startText = started as? String else {
            throw RenderError.jsError(
                "capture frame \(frame) mengembalikan \(started == nil ? "nil" : String(describing: type(of: started!))) dari WKWebView, bukan string")
        }
        if startText.hasPrefix("ERR:") { return startText }
        guard startText == "WAIT" else {
            throw RenderError.jsError(
                "capture frame \(frame) mengembalikan '\(String(startText.prefix(60)))', bukan WAIT/ERR:")
        }
        // Poll hanya status pendek WAIT:n / DONE:panjang; dataURL
        // raksasa diambil per chunk <=256k char. Mengembalikan
        // dataURL utuh sekali eval ditolak WKWebView sebagai
        // "unsupported type" di poll frame 2484 knalpot-brong
        // (build 21, sesudah capture-start diperbaiki).
        let pollJS = """
        (function(){var r=window.__c2vCaptureResult;
        if(typeof r==='string')return 'DONE:'+r.length;
        var n=(typeof window.__pendingDelayCount==='function')
          ?window.__pendingDelayCount():0;
        return 'WAIT:'+n;})()
        """
        let deadline = Date().addingTimeInterval(150)
        var lastPending = 0
        while true {
            if let error = abortError() { throw error }
            let result = try await evaluateCaptureRetry(
                wv, pollJS, timeout: 5, label: "poll capture frame \(frame)")
            guard let text = result as? String else {
                throw RenderError.jsError(
                    "capture frame \(frame) mengembalikan \(result == nil ? "nil" : String(describing: type(of: result!))) dari WKWebView, bukan string dataURL")
            }
            if text.hasPrefix("WAIT:") {
                lastPending = Int(text.dropFirst(5)) ?? 0
            } else if text == "WAIT" {
                // Poll lama tanpa hitungan; tetap tunggu.
            } else if text.hasPrefix("DONE:"),
                      let total = Int(text.dropFirst(5)), total >= 0 {
                var assembled = ""
                assembled.reserveCapacity(total)
                var offset = 0
                while offset < total {
                    if let error = abortError() { throw error }
                    let end = min(offset + 262_144, total)
                    let chunkJS = "(function(){var r=window.__c2vCaptureResult;"
                        + "return (typeof r==='string')"
                        + "?r.substring(\(offset),\(end)):'ERR:hasil capture hilang';})()"
                    let chunkResult = try await evaluateCaptureRetry(
                        wv, chunkJS, timeout: 5,
                        label: "poll-chunk frame \(frame) offset \(offset)")
                    guard let chunk = chunkResult as? String,
                          chunk.count == end - offset else {
                        throw RenderError.jsError(
                            "chunk capture frame \(frame) offset \(offset) tidak utuh dari WKWebView")
                    }
                    assembled += chunk
                    offset = end
                }
                return assembled
            } else {
                throw RenderError.jsError(
                    "poll capture frame \(frame) mengembalikan '\(String(text.prefix(60)))', bukan WAIT/DONE")
            }
            if Date() > deadline {
                throw RenderError.jsError(
                    lastPending > 0
                        ? "delayRender capture frame \(frame) tidak selesai dalam 150 detik (\(lastPending) handle masih pending); continueRender tidak dipanggil"
                        : "capture frame \(frame) tidak selesai dalam 150 detik (JS macet?)")
            }
            // Poll 10ms (dulu 50ms): tidur poll rata-rata menambah
            // ~25ms/frame; eval status pendek + retry sabar menjaga
            // stabilitasnya di render panas.
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }


    // MARK: - Checkpoint render (segmen MP4 di disk)
    //
    // Render panjang yang gagal/dibatal di frame 2958/2989 tidak
    // boleh ulang dari 0. Frame ditulis per segmen 150 frame ke
    // file MP4 final per segmen; meta.json mencatat segmen selesai
    // untuk identitas proyek+config yang sama. Render berikutnya
    // lanjut dari segmen terakhir, di akhir segmen digabung
    // passthrough (tanpa re-encode) lalu mux audio seperti biasa.

    private struct CheckpointMeta: Codable {
        var key: String
        var totalFrames: Int
        var segmentFrames: Int
        var completedSegments: Int
    }

    private static let checkpointSegmentFrames = 150

    private func checkpointKey(project: ImportedProject,
                               cfg: ProjectConfig) -> String {
        // FNV-1a 64 atas identitas proyek+config: bundle berubah
        // atau config beda = checkpoint lain, tidak nyampur.
        var hash: UInt64 = 0xcbf29ce484222325
        func mix(_ text: String) {
            for byte in text.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x100000001b3
            }
        }
        mix(project.name)
        mix(project.bundleJS)
        mix("\(cfg.id)|\(cfg.width)x\(cfg.height)|\(cfg.fps)|\(cfg.durationInFrames)")
        return String(hash, radix: 16)
    }

    private func checkpointDir(key: String) -> URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("checkpoint-\(key)")
    }

    private func checkpointMeta(dir: URL) -> CheckpointMeta? {
        guard let data = try? Data(
            contentsOf: dir.appendingPathComponent("meta.json")) else {
            return nil
        }
        return try? JSONDecoder().decode(CheckpointMeta.self, from: data)
    }

    private func saveCheckpointMeta(_ meta: CheckpointMeta, dir: URL) {
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: dir.appendingPathComponent("meta.json"),
                            options: .atomic)
        }
    }

    private func segmentURL(dir: URL, index: Int) -> URL {
        dir.appendingPathComponent(String(format: "seg-%04d.mp4", index))
    }

    /// Frame resume sah untuk proyek+config ini (0 = tidak ada).
    /// Segmen tercatat harus benar-benar ada dan tidak kosong;
    /// segmen pertama yang hilang memotong resume di situ.
    private func checkpointResumeFrame(project: ImportedProject,
                                       cfg: ProjectConfig) -> Int {
        let key = checkpointKey(project: project, cfg: cfg)
        let dir = checkpointDir(key: key)
        guard let meta = checkpointMeta(dir: dir), meta.key == key,
              meta.totalFrames == cfg.durationInFrames,
              meta.segmentFrames == Self.checkpointSegmentFrames,
              meta.completedSegments > 0 else { return 0 }
        var valid = 0
        for index in 0..<meta.completedSegments {
            let url = segmentURL(dir: dir, index: index)
            let size = (try? FileManager.default.attributesOfItem(
                atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            if size <= 0 { break }
            valid += 1
        }
        return min(valid * meta.segmentFrames, cfg.durationInFrames)
    }

    /// Gabung segmen MP4 jadi satu file passthrough (tanpa
    /// re-encode): composition insert tiap segmen berurutan.
    private func concatSegments(_ segments: [URL], fps: Int,
                                outURL: URL) async throws {
        if segments.count == 1 {
            try? FileManager.default.removeItem(at: outURL)
            try FileManager.default.copyItem(at: segments[0], to: outURL)
            return
        }
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw RenderError.writerFailed("track gabungan segmen gagal dibuat")
        }
        var cursor = CMTime.zero
        for segment in segments {
            let asset = AVURLAsset(url: segment)
            guard let source = asset.tracks(withMediaType: .video).first else {
                throw RenderError.writerFailed(
                    "segmen checkpoint rusak: \(segment.lastPathComponent)")
            }
            let duration = asset.duration
            try track.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration),
                of: source, at: cursor)
            cursor = CMTimeAdd(cursor, duration)
        }
        try? FileManager.default.removeItem(at: outURL)
        guard let export = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetPassthrough)
        else {
            throw RenderError.writerFailed("export gabungan segmen tidak tersedia")
        }
        export.outputURL = outURL
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = false
        await export.export()
        if export.status != .completed {
            throw RenderError.writerFailed(
                export.error?.localizedDescription
                    ?? "gabung segmen checkpoint gagal")
        }
    }

    /// Render dengan preview dilepas dulu: dua webview memuat bundle
    /// + model yang sama (preview balap jalan, render webview kedua
    /// OOM di iPhone 12). Preview dimuat ulang sesudah render
    /// (sukses/gagal/batal) ke frame scrub terakhir.
    func render() async throws -> URL {
        guard !isRendering, !isLoading else {
            throw RenderError.writerFailed(
                isRendering ? "render lain masih berjalan" : "proyek masih dimuat")
        }
        let hadPreview = webView != nil
        if hadPreview {
            webView?.stopLoading()
            webView = nil
            previewDelegate = nil
        }
        do {
            let url = try await renderInternal()
            if hadPreview { await restorePreview() }
            return url
        } catch {
            if hadPreview { await restorePreview() }
            throw error
        }
    }

    /// Muat ulang webview preview proyek aktif (sesudah render).
    /// Gagal = preview kosong, hasil render tidak digagalkan;
    /// muat ulang proyek untuk memulihkannya.
    private func restorePreview() async {
        guard let project, config != nil, webView == nil else { return }
        // Batal render yang baru selesai tidak boleh mengabort
        // pemulihan preview ini.
        cancelRequested = false
        previewProcessTerminated = false
        let wv = await makeWebView(width: 1080, height: 1920)
        do {
            previewDelegate = try await c2vLoadHTML(
                Self.shellHTML(bundleJS: project.bundleJS,
                               assets: project.assets),
                in: wv, abort: abort,
                onTerminate: { [weak self] in
                    self?.previewProcessTerminated = true
                })
            try await waitReady(wv)
            webView = wv
            _ = try? await preview(frame: lastPreviewFrame)
        } catch {
            webView = nil
            previewDelegate = nil
        }
    }

    private func renderInternal() async throws -> URL {
        guard !isRendering, !isLoading else {
            throw RenderError.writerFailed(
                isRendering ? "render lain masih berjalan" : "proyek masih dimuat")
        }
        guard let project, let cfg = config else {
            throw RenderError.writerFailed("proyek belum dimuat")
        }
        try cfg.validate()
        isRendering = true
        cancelRequested = false
        renderProcessTerminated = false
        progress = 0
        // Jangan tampilkan status render sebelumnya ("Selesai") di
        // progress 0% selama shell/fetchMix awal.
        statusText = "Menyiapkan proyek…"
        audioWarning = nil
        // Layar jangan tidur di tengah render panjang.
        UIApplication.shared.isIdleTimerDisabled = true
        c2vCleanupOldTmpFiles()
        defer {
            isRendering = false
            UIApplication.shared.isIdleTimerDisabled = false
            renderDelegate = nil
        }

        // WebView render terpisah dari preview, canvas resolusi penuh.
        // reloadRenderWebView: muat ulang bundle sama ke webview baru
        // (pemulihan capture "unsupported type" sesudah retry sabar).
        func makeRenderWebView() async throws -> WKWebView {
            let fresh = await makeWebView(width: cfg.width, height: cfg.height)
            renderDelegate = try await c2vLoadHTML(
                Self.shellHTML(bundleJS: project.bundleJS,
                               assets: project.assets),
                in: fresh, abort: abort,
                onTerminate: { [weak self] in
                    self?.renderProcessTerminated = true
                })
            try await waitReady(fresh)
            _ = try await evaluate(
                fresh, String(cString: c2v_project_config_js()),
                timeout: 15, label: "config")
            await fetchMixIfNeeded(fresh)
            return fresh
        }
        var wv = try await makeRenderWebView()
        let renderProject = self.project ?? project

        // Dua tahap: render video TANPA audio dulu, mux audio belakangan.
        // Satu writer video+audio deadlock di ~frame 31-35: writer berhenti
        // menerima video menunggu audio (interleaving), audio tidak mengejar.
        let finalURL = c2vTmpURL(stem: renderProject.name, ext: "mp4")
        let outURL = renderProject.audioURL == nil ? finalURL
            : c2vTmpURL(stem: renderProject.name + "-silent", ext: "mp4")
        let total = cfg.durationInFrames
        let bitrate = Int(c2v_bitrate(UInt32(cfg.width), UInt32(cfg.height),
                                      UInt32(cfg.fps)))

        // Checkpoint segmen: lanjut dari segmen selesai terakhir
        // untuk proyek+config sama; gagal/batal menyimpan meta.
        let cpKey = checkpointKey(project: project, cfg: cfg)
        let cpDir = checkpointDir(key: cpKey)
        let segFrames = Self.checkpointSegmentFrames
        let totalSegments = (total + segFrames - 1) / segFrames
        var completedSegments = min(
            checkpointResumeFrame(project: project, cfg: cfg) / segFrames,
            totalSegments)
        if completedSegments > 0 {
            statusText = "Melanjutkan render dari frame "
                + "\(min(completedSegments * segFrames, total))/\(total)…"
            progress = Double(min(completedSegments * segFrames, total))
                / Double(total)
                * (renderProject.audioURL == nil ? 1 : 0.95)
        }
        func persistCheckpoint() {
            saveCheckpointMeta(
                CheckpointMeta(key: cpKey, totalFrames: total,
                               segmentFrames: segFrames,
                               completedSegments: completedSegments),
                dir: cpDir)
            resumeFrame = min(completedSegments * segFrames, total)
        }

        var lastUIUpdate = Date.distantPast
        var lastYield = Date()
        while completedSegments < totalSegments {
            let segIndex = completedSegments
            let segStart = segIndex * segFrames
            let segEnd = min(segStart + segFrames, total)
            let segURL = segmentURL(dir: cpDir, index: segIndex)
            try? FileManager.default.createDirectory(
                at: cpDir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: segURL)
            let writer = try AVAssetWriter(outputURL: segURL, fileType: .mp4)
            let videoInput = AVAssetWriterInput(mediaType: .video,
                                                outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: cfg.width,
                AVVideoHeightKey: cfg.height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoProfileLevelKey:
                        AVVideoProfileLevelH264HighAutoLevel,
                ],
            ])
            videoInput.expectsMediaDataInRealTime = false
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: videoInput,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String:
                        kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: cfg.width,
                    kCVPixelBufferHeightKey as String: cfg.height,
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String:
                        [String: Any](),
                ])
            guard writer.canAdd(videoInput) else {
                throw RenderError.writerFailed(
                    "input video tidak bisa ditambahkan")
            }
            writer.add(videoInput)
            guard writer.startWriting() else {
                throw RenderError.writerFailed(
                    writer.error?.localizedDescription
                        ?? "startWriting gagal")
            }
            writer.startSession(atSourceTime: .zero)
            // Pipeline konversi dalam dengan backpressure: capture
            // jalan mendahului konversi+append maks pipelineDepth
            // frame (Hybrid 4: Metal/CPU bergantian paralel; mode
            // lain 2). Buffer 1080x1920 ~8MB/frame, antrean penuh
            // = append tertua dulu, urutan tetap.
            let pipelineDepth =
                MetalFrameConverter.shared.mode == "hybrid" ? 4 : 2
            var pendingQueue: [(Int, Task<Result<CVPixelBuffer,
                                                 FrameConvertError>,
                                          Never>)] = []
            do {
                for i in segStart..<segEnd {
                    if let error = abortError() { throw error }
                    let dataURL = try await captureFrame(
                        &wv, frame: i, reload: makeRenderWebView)
                    if dataURL.hasPrefix("ERR:") {
                        throw RenderError.jsError(
                            String(dataURL.dropFirst(
                                dataURL.hasPrefix("ERR:js:") ? 7 : 4)))
                    }
                    try await c2vWaitWriterReady(
                        input: videoInput, writer: writer,
                        frame: i, abort: abort)
                    let frameIndex = i
                    let pool = adaptor.pixelBufferPool
                    let conversion = Task.detached(
                        priority: .userInitiated
                    ) { () -> Result<CVPixelBuffer, FrameConvertError> in
                        autoreleasepool {
                            guard let comma = dataURL.firstIndex(of: ","),
                                  let jpeg = Data(base64Encoded: String(
                                    dataURL[dataURL.index(
                                        after: comma)...]))
                            else { return .failure(.decodeFailed) }
                            return MetalFrameConverter.shared.pixelBuffer(
                                fromImageData: jpeg, width: cfg.width,
                                height: cfg.height, pool: pool,
                                frameIndex: frameIndex)
                        }
                    }
                    pendingQueue.append((frameIndex, conversion))
                    if pendingQueue.count >= pipelineDepth {
                        let oldest = pendingQueue.removeFirst()
                        try await c2vWaitWriterReady(
                            input: videoInput, writer: writer,
                            frame: oldest.0, abort: abort)
                        let buffer = try await c2vAwaitFrame(
                            oldest.1, frame: oldest.0, abort: abort)
                        let time = CMTime(
                            value: CMTimeValue(oldest.0 - segStart),
                            timescale: CMTimeScale(cfg.fps))
                        if !adaptor.append(buffer,
                                           withPresentationTime: time) {
                            throw RenderError.writerFailed(
                                writer.error?.localizedDescription
                                    ?? "append frame gagal")
                        }
                    }
                    let now = Date()
                    if i == total - 1
                        || now.timeIntervalSince(lastUIUpdate) >= 0.25 {
                        lastUIUpdate = now
                        progress = Double(i + 1) / Double(total)
                            * (renderProject.audioURL == nil ? 1 : 0.95)
                        statusText = "Render frame \(i + 1)/\(total)…"
                    }
                    if now.timeIntervalSince(lastYield) >= 0.05 {
                        lastYield = now
                        try? await Task.sleep(nanoseconds: 1_000_000)
                    }
                }
                while !pendingQueue.isEmpty {
                    let oldest = pendingQueue.removeFirst()
                    try await c2vWaitWriterReady(
                        input: videoInput, writer: writer,
                        frame: oldest.0, abort: abort)
                    let buffer = try await c2vAwaitFrame(
                        oldest.1, frame: oldest.0, abort: abort)
                    let time = CMTime(
                        value: CMTimeValue(oldest.0 - segStart),
                        timescale: CMTimeScale(cfg.fps))
                    if !adaptor.append(buffer,
                                       withPresentationTime: time) {
                        throw RenderError.writerFailed(
                            writer.error?.localizedDescription
                                ?? "append frame gagal")
                    }
                }
                videoInput.markAsFinished()
                try await c2vFinishWriting(writer, abort: abort)
            } catch {
                // Segmen separuh jadi dibuang; segmen selesai +
                // meta tetap: render berikutnya lanjut, bukan ulang.
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: segURL)
                persistCheckpoint()
                throw error
            }
            completedSegments += 1
            persistCheckpoint()
        }

        // Semua segmen selesai: gabung passthrough, checkpoint
        // dibersihkan hanya sesudah gabungan terbukti jadi.
        statusText = "Menyelesaikan file…"
        let segmentURLs = (0..<totalSegments).map {
            segmentURL(dir: cpDir, index: $0)
        }
        do {
            try await concatSegments(segmentURLs, fps: cfg.fps,
                                     outURL: outURL)
        } catch {
            persistCheckpoint()
            throw error
        }
        try? FileManager.default.removeItem(at: cpDir)
        resumeFrame = 0
        guard let audioURL = renderProject.audioURL else {
            progress = 1
            statusText = "Selesai"
            return outURL
        }
        // Tahap 2: mux audio (salin video terkompresi apa adanya,
        // audio decode -> AAC, dipotong sepanjang video).
        statusText = "Menggabungkan audio…"
        do {
            try await muxAudio(videoURL: outURL, audioURL: audioURL,
                               outURL: finalURL, duration: cfg.durationSeconds)
            try? FileManager.default.removeItem(at: outURL)
            progress = 1
            statusText = "Selesai"
            return finalURL
        } catch RenderError.cancelled {
            try? FileManager.default.removeItem(at: outURL)
            try? FileManager.default.removeItem(at: finalURL)
            throw RenderError.cancelled
        } catch {
            // Batal karena proses web mati juga bukan kegagalan mux
            // biasa: jangan kembalikan video separuh sebagai sukses.
            if renderProcessTerminated {
                try? FileManager.default.removeItem(at: outURL)
                try? FileManager.default.removeItem(at: finalURL)
                throw error
            }
            // File mux separuh jadi jangan tertinggal di tmp; yang
            // dikembalikan hanya video tanpa suara (outURL).
            try? FileManager.default.removeItem(at: finalURL)
            audioWarning = "Audio gagal di-mux (\(error.localizedDescription)); video tanpa suara."
            progress = 1
            statusText = "Selesai (tanpa audio)"
            return outURL
        }
    }

    /// Mux audio ke video hasil render: track video disalin terkompresi
    /// (tanpa re-encode), audio di-decode PCM lalu encode AAC 160 kbps,
    /// dipotong sepanjang `duration`. Kedua reader dipompa bergantian
    /// mengikuti kesiapan input writer; watchdog 10 detik tanpa progres
    /// + batas total 10 menit + batal = error, bukan stuck selamanya.
    private func muxAudio(videoURL: URL, audioURL: URL, outURL: URL,
                          duration: Double) async throws {
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)
        guard let videoTrack = videoAsset.tracks(withMediaType: .video).first else {
            throw RenderError.writerFailed("track video hasil render tidak ditemukan")
        }
        guard let audioTrack = audioAsset.tracks(withMediaType: .audio).first else {
            throw RenderError.writerFailed("track audio tidak ditemukan")
        }
        let videoReader = try AVAssetReader(asset: videoAsset)
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoOutput) else {
            throw RenderError.writerFailed("reader video tidak bisa ditambahkan")
        }
        videoReader.add(videoOutput)
        let audioReader = try AVAssetReader(asset: audioAsset)
        let audioOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        audioOutput.alwaysCopiesSampleData = false
        guard audioReader.canAdd(audioOutput) else {
            throw RenderError.writerFailed("reader audio tidak bisa ditambahkan")
        }
        audioReader.add(audioOutput)

        try? FileManager.default.removeItem(at: outURL)
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        let hint = videoTrack.formatDescriptions.first.map { $0 as! CMFormatDescription }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil,
                                            sourceFormatHint: hint)
        videoInput.expectsMediaDataInRealTime = false
        // Pertahankan orientasi/transform track asal.
        videoInput.transform = videoTrack.preferredTransform
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000,
        ])
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
            throw RenderError.writerFailed("input mux tidak bisa ditambahkan")
        }
        writer.add(videoInput)
        writer.add(audioInput)
        guard writer.startWriting() else {
            throw RenderError.writerFailed(writer.error?.localizedDescription ?? "mux startWriting gagal")
        }
        writer.startSession(atSourceTime: .zero)
        guard videoReader.startReading(), audioReader.startReading() else {
            writer.cancelWriting()
            throw RenderError.writerFailed("reader mux gagal mulai")
        }

        do {
            var videoDone = false
            var audioDone = false
            var lastProgress = Date()
            let muxDeadline = Date().addingTimeInterval(600)
            while !videoDone || !audioDone {
                if let error = abortError() { throw error }
                if Date() > muxDeadline {
                    throw RenderError.writerFailed("mux audio tidak selesai dalam 10 menit")
                }
                if writer.status == .failed || writer.status == .cancelled {
                    throw RenderError.writerFailed(
                        writer.error?.localizedDescription ?? "writer mux berhenti")
                }
                var progressed = false
                if !videoDone && videoInput.isReadyForMoreMediaData {
                    if let sample = videoOutput.copyNextSampleBuffer() {
                        if !videoInput.append(sample) {
                            throw RenderError.writerFailed(
                                writer.error?.localizedDescription ?? "append video mux gagal")
                        }
                    } else {
                        videoDone = true
                        videoInput.markAsFinished()
                    }
                    progressed = true
                }
                if !audioDone && audioInput.isReadyForMoreMediaData {
                    if let sample = audioOutput.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                        if pts >= duration {
                            audioDone = true
                            audioInput.markAsFinished()
                        } else if !audioInput.append(sample) {
                            throw RenderError.writerFailed(
                                writer.error?.localizedDescription ?? "append audio mux gagal")
                        }
                    } else {
                        audioDone = true
                        audioInput.markAsFinished()
                    }
                    progressed = true
                }
                if progressed {
                    lastProgress = Date()
                } else {
                    if Date().timeIntervalSince(lastProgress) > 10 {
                        throw RenderError.writerFailed("mux audio macet >10 detik")
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
            }
            try await c2vFinishWriting(writer, abort: abort)
        } catch {
            writer.cancelWriting()
            videoReader.cancelReading()
            audioReader.cancelReading()
            throw error
        }
    }

    /// Format mesin init async (font + decode VO + siapkan + sintesis
    /// mix): tunggu `__c2vReady`. Bundle Remotion tidak punya flag itu
    /// (undefined) = langsung siap. Error bundle diteruskan apa adanya.
    /// Batal/timeout eval diteruskan, tidak dianggap "siap".
    private func waitReady(_ wv: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(60)
        while true {
            if let error = abortError() { throw error }
            let result = try await evaluate(
                wv,
                "(window.__bundleError?('ERR:'+window.__bundleError):(window.__c2vReady===false?'WAIT':(typeof window.__getConfig!=='function'?'ERR:bundle gagal dimuat: __getConfig tidak terdaftar dan tidak ada error JS tertangkap (kemungkinan syntax error di bundle/vendor)':'OK')))",
                timeout: 5, label: "waitReady")
            if let text = result as? String {
                if text == "OK" { return }
                if text.hasPrefix("ERR:") {
                    throw RenderError.jsError(String(text.dropFirst(4)))
                }
            } else {
                return
            }
            if Date() > deadline {
                throw RenderError.jsError("mesin tidak siap dalam 60 detik (siapkan/decode VO macet?)")
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Ambil WAV mix (VO + musik + SFX hasil sintesis shim) per potong
    /// base64, jadikan audio proyek menggantikan VO polos. Gagal ambil
    /// = tetap pakai VO polos, render tidak digagalkan, dan
    /// `mixFetched` TIDAK ditandai — render berikutnya mencoba lagi.
    /// Hanya sukses penuh (atau memang tidak ada mix) yang menandai.
    private func fetchMixIfNeeded(_ wv: WKWebView) async {
        guard var proj = project, proj.isMesin, !proj.mixFetched,
              !mixFetchInFlight else { return }
        mixFetchInFlight = true
        defer { mixFetchInFlight = false }
        guard let lenResult = try? await evaluate(
                wv, "(window.__mixWavB64||(window.__makeMix&&window.__makeMix()),window.__mixWavB64?window.__mixWavB64.length:0)",
                timeout: 15, label: "mix"),
              let total = (lenResult as? NSNumber)?.intValue else { return }
        if total == 0 {
            // Memang tidak ada mix: tandai supaya tidak dicek terus.
            proj.mixFetched = true
            project = proj
            return
        }
        // Cap ukuran: WAV 1 jam stereo 44.1kHz/16-bit ≈ 635 MB mentah;
        // di atas cap ini hampir pasti salah dan akan OOM saat decode.
        guard total > 0, total <= 200_000_000 else { return }
        var b64 = ""
        b64.reserveCapacity(total)
        var offset = 0
        while offset < total {
            if abortError() != nil { return }
            guard let chunk = try? await evaluate(
                    wv, "window.__mixWavB64.substr(\(offset),262144)",
                    timeout: 15, label: "mix"),
                  let text = chunk as? String, !text.isEmpty else { return }
            b64 += text
            offset += text.count
        }
        // String mix di halaman dilepas: puluhan MB untuk durasi
        // panjang, tidak dibutuhkan lagi setelah diambil.
        _ = try? await evaluate(wv, "window.__mixWavB64=null",
                                timeout: 5, label: "mix-cleanup")
        guard let wav = Data(base64Encoded: b64), wav.count > 44 else { return }
        let tmp = c2vTmpURL(stem: "mix", ext: "wav")
        guard (try? wav.write(to: tmp)) != nil else { return }
        // Sukses penuh: baru sekarang tandai + ganti audio proyek.
        proj.audioURL = tmp
        proj.audioName = "mix (VO+musik+SFX)"
        proj.mixFetched = true
        project = proj
    }

    private func makeWebView(width: Int, height: Int) async -> WKWebView {
        let scale = 360.0 / Double(max(width, 1))
        let frame = CGRect(x: 0, y: 0, width: 360,
                           height: max(120, Double(height) * scale))
        let config = await C2VWebPolicy.shared.secureConfiguration()
        config.setURLSchemeHandler(assetHandler, forURLScheme: "c2v-asset")
        let wv = WKWebView(frame: frame, configuration: config)
        wv.isOpaque = true
        wv.backgroundColor = .black
        wv.scrollView.isScrollEnabled = false
        return wv
    }
}
