import Cocoa
import FlutterMacOS

/// v1.9.14-порт: полевой журнал в ~/Downloads + native crash-дампы.
/// Зеркалит PnLog.kt: тот же debounce-семантический контракт (debounce
/// живёт в Dart), те же имена файлов, зеркало крашей во внутреннем кэше.

// C-колбэки (NSSetUncaughtExceptionHandler, signal) не могут быть замыканиями
// с захватом — только глобальные функции.
func pnLogUncaughtHandler(_ e: NSException) {
    PnLog.saveCrash(name: "uncaught",
                    detail: "\(e.name.rawValue): \(e.reason ?? "")\n"
                          + e.callStackSymbols.joined(separator: "\n"))
}
func pnLogSignalHandler(_ s: Int32) {
    PnLog.saveCrash(name: "signal", detail: "fatal signal \(s)")
    // продолжаем стандартную реакцию (дефолт → core/abort)
    signal(s, SIG_DFL)
    raise(s)
}

enum PnLog {
    static var dartDumpPath: String?

    /// Ставится ДО запуска Flutter (AppDelegate.applicationDidFinishLaunching):
    /// native-краш на самом старте тоже обязан оставить файл в Downloads.
    static func installCrashHooks() {
        NSSetUncaughtExceptionHandler(pnLogUncaughtHandler)
        for sig in [SIGILL, SIGABRT, SIGBUS, SIGSEGV, SIGTRAP, SIGFPE] {
            signal(sig, pnLogSignalHandler)
        }
    }

    /// true — файл лёг в ~/Downloads.
    @discardableResult
    static func writeDownloads(name: String, text: String) -> Bool {
        guard let dir = FileManager.default.urls(for: .downloadsDirectory,
                                                 in: .userDomainMask).first
        else { return false }
        let url = dir.appendingPathComponent(name)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            return false
        }
    }

    /// зеркало Android filesDir/crash — внутренний кэш для listCrashes
    static func crashDir() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first!
        let dir = base.appendingPathComponent("PersonalNotes/crash", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir,
                                                 withIntermediateDirectories: true)
        return dir
    }

    static func saveCrash(name: String, detail: String) {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        df.locale = Locale(identifier: "en_US_POSIX")
        let fileName = "PersonalNotes-crash-\(df.string(from: Date())).txt"

        var sb = "PersonalNotes CRASH @ \(Date()) [\(name)]\n"
        let proc = ProcessInfo.processInfo
        sb += "device: \(Host.current().localizedName ?? "Mac") · macOS \(proc.operatingSystemVersionString)\n"
        if let info = Bundle.main.infoDictionary {
            sb += "version: \(info["CFBundleShortVersionString"] ?? "?") "
                + "(build \(info["CFBundleVersion"] ?? "?"))\n"
        }
        sb += "\n--- exception ---\n\(detail)\n"
        if let path = dartDumpPath, let tail = try? String(contentsOfFile: path) {
            sb += "\n--- app log (последний Dart-дамп) ---\n\(tail)\n"
        }
        let text = sb
        _ = writeDownloads(name: fileName, text: text)
        try? text.write(to: crashDir().appendingPathComponent(fileName),
                        atomically: true, encoding: .utf8)
    }

    /// Регистрация канала 'pn/log' — контракт по MainActivity.kt:209.
    static func attach(to registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "pn/log",
                                           binaryMessenger: registrar.messenger)
        channel.setMethodCallHandler { call, result in
            switch call.method {
            case "writeLog":
                let text = (call.arguments as? [String: Any])?["text"] as? String ?? ""
                let ok = writeDownloads(name: "PNote-log.txt", text: text)
                // локальная копия — источник для crash-дампа (как Android-зеркало)
                let mirror = crashDir().deletingLastPathComponent()
                    .appendingPathComponent("PNote-log.txt")
                try? text.write(to: mirror, atomically: true, encoding: .utf8)
                dartDumpPath = mirror.path
                result(ok ? "Downloads/PNote-log.txt" : nil)
            case "writeCrash":
                let text = (call.arguments as? [String: Any])?["text"] as? String ?? ""
                let df = DateFormatter()
                df.dateFormat = "yyyy-MM-dd-HH-mm-ss"
                df.locale = Locale(identifier: "en_US_POSIX")
                let fileName = "PersonalNotes-error-\(df.string(from: Date())).txt"
                _ = writeDownloads(name: fileName, text: text)
                try? text.write(to: crashDir().appendingPathComponent(fileName),
                                atomically: true, encoding: .utf8)
                result(fileName)
            case "listCrashes":
                let files = (try? FileManager.default.contentsOfDirectory(
                    at: crashDir(), includingPropertiesForKeys: nil))
                    ?? []
                let texts = files.filter { $0.pathExtension == "txt" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                    .map { (try? String(contentsOf: $0)) ?? "" }
                result(texts)
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }
}
