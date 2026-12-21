import Foundation
import CNDI

/// Localiza e carrega a libndi.dylib em tempo de execução.
final class NDIRuntime {
    static let shared = NDIRuntime()

    private(set) var loaded = false
    private(set) var loadedPath = ""
    private(set) var version = ""
    private(set) var errorMessage = ""

    func load() -> Bool {
        if loaded { return true }
        var candidates: [String] = []
        // 1º: biblioteca embutida no próprio app
        if let fw = Bundle.main.privateFrameworksPath {
            candidates.append(fw + "/libndi.dylib")
        }
        if let res = Bundle.main.resourcePath {
            candidates.append(res + "/ndi/libndi.dylib")
        }
        let env = ProcessInfo.processInfo.environment
        for key in ["NDI_RUNTIME_DIR_V6", "NDI_RUNTIME_DIR_V5"] {
            if let dir = env[key] { candidates.append(dir + "/libndi.dylib") }
        }
        candidates += [
            "/usr/local/lib/libndi.dylib",
            "/Library/NDI SDK for Apple/lib/macOS/libndi.dylib",
            "/Library/NDI Advanced SDK for Apple/lib/macOS/libndi_advanced.dylib",
            "/Applications/NDI Video Monitor.app/Contents/Frameworks/libndi.dylib",
        ]
        var tried: [String] = []
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            tried.append(path)
            if cndi_load(path) {
                if cndi_initialize() {
                    loaded = true
                    loadedPath = path
                    version = String(cString: cndi_version())
                    return true
                } else {
                    errorMessage = "NDI carregado mas não inicializou (CPU não suportada?)"
                    return false
                }
            }
        }
        if tried.isEmpty {
            errorMessage = "Biblioteca NDI não encontrada dentro do app. Gere o app com ./build_app.sh (ele embute o NDI)."
        } else {
            errorMessage = "Falha ao carregar NDI: \(String(cString: cndi_load_error()))"
        }
        return false
    }

    /// Procura o executável "NDI Record" que vem no NDI SDK for Apple.
    static func findNDIRecordTool() -> String? {
        // 1º: ferramenta embutida no próprio app
        if let res = Bundle.main.resourcePath {
            let embedded = res + "/ndi/ndi-record"
            if FileManager.default.isExecutableFile(atPath: embedded) { return embedded }
        }
        let roots = [
            "/Library/NDI SDK for Apple/bin",
            "/Library/NDI Advanced SDK for Apple/bin",
            "/Library/NDI SDK for Apple",
            "/usr/local/bin",
        ]
        let fm = FileManager.default
        for root in roots {
            guard let en = fm.enumerator(atPath: root) else { continue }
            while let rel = en.nextObject() as? String {
                if rel.components(separatedBy: "/").count > 4 { en.skipDescendants(); continue }
                let name = (rel as NSString).lastPathComponent.lowercased()
                guard name.contains("record"), name.contains("ndi") || root.contains("NDI") else { continue }
                if name.hasSuffix(".app") || name.hasSuffix(".h") || name.hasSuffix(".txt") || name.hasSuffix(".pdf") { continue }
                let full = (root as NSString).appendingPathComponent(rel)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue, fm.isExecutableFile(atPath: full) {
                    return full
                }
            }
        }
        return nil
    }
}

func withOptionalCString<R>(_ s: String, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    let t = s.trimmingCharacters(in: .whitespaces)
    if t.isEmpty { return body(nil) }
    return t.withCString { body($0) }
}

/// Descobre fontes NDI na rede.
final class SourceFinder: ObservableObject {
    @Published private(set) var sources: [String] = []
    private var running = false
    private let lock = NSLock()

    func start(groups: String, extraIPs: String) {
        guard NDIRuntime.shared.loaded else { return }
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        lock.unlock()
        let t = Thread { [weak self] in
            guard let self else { return }
            self.run(groups: groups, extraIPs: extraIPs)
        }
        t.name = "ndi.find"
        t.qualityOfService = .utility
        t.start()
    }

    func stop() {
        lock.lock(); running = false; lock.unlock()
    }

    private var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    private func run(groups: String, extraIPs: String) {
        let finder: UnsafeMutableRawPointer? = withOptionalCString(groups) { g in
            withOptionalCString(extraIPs) { ip in
                var settings = NDIlib_find_create_t(show_local_sources: true, p_groups: g, p_extra_ips: ip)
                return cndi_find_create(&settings)
            }
        }
        guard let finder else { return }
        while isRunning {
            _ = cndi_find_wait(finder, 1000)
            var count: UInt32 = 0
            var names: [String] = []
            if let list = cndi_find_sources(finder, &count) {
                for i in 0..<Int(count) {
                    if let n = list[i].p_ndi_name { names.append(String(cString: n)) }
                }
            }
            names.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.sources != names { self.sources = names }
            }
        }
        cndi_find_destroy(finder)
    }
}
