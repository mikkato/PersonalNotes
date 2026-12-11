import Cocoa
import FlutterMacOS

/// Порт канала 'pn/device' (контракт — MainActivity.kt:261).
/// Детект блокировки экрана — NSDistributedNotificationCenter
/// com.apple.screenIsLocked / com.apple.screenIsUnlocked (аналог
/// SCREEN_OFF/USER_PRESENT + keyguard tie-breaker на Android).
enum PnDevice {
    private static var screenLocked = false
    /// экран блокировали и разблокировали, пока процесс жил (аналог
    /// deviceWasLocked)
    private static var unlockedSincePause = false

    /// Ставится из AppDelegate до запуска Flutter — ловим события замка
    /// на всё время жизни процесса (аналог регистрации IntentFilter в onCreate).
    static func installLockWatcher() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"),
                        object: nil, queue: .main) { _ in
            screenLocked = true
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"),
                        object: nil, queue: .main) { _ in
            // tie-breaker ключгарда не нужен: событие приходит уже после
            // разблокировки, screenIsLocked всё ещё закрыт не бывает
            if screenLocked { unlockedSincePause = true }
            screenLocked = false
        }
    }

    // MARK: папка экспорта («Хранить локально», аналог SAF-двойки)
    // На macOS uri = абсолютный путь; security-scoped bookmarks не нужны —
    // песочница выключена (Release.entitlements).
    private static var pendingFolderResult: FlutterResult?

    // MARK: канал
    static func attach(to registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "pn/device",
                                           binaryMessenger: registrar.messenger)
        channel.setMethodCallHandler { call, result in
            switch call.method {
            case "consumeUnlock":
                let v = unlockedSincePause
                unlockedSincePause = false
                result(v)
            case "deviceInfo":
                result(deviceInfo())
            case "openUrl":
                if let s = (call.arguments as? [String: Any])?["url"] as? String,
                   let url = URL(string: s) {
                    result(NSWorkspace.shared.open(url))
                } else {
                    result(false)
                }
            case "restart":
                // поднимаем свой экземпляр обёрткой и гасим процесс
                // (аналог launch-intent поверх себя на Android)
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/bin/sh")
                task.arguments = ["-c",
                    "sleep 0.4; open '\(Bundle.main.bundlePath)'"]
                try? task.run()
                result(true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    NSApplication.shared.terminate(nil)
                }
            case "chooseFolder":
                if pendingFolderResult != nil {
                    result(FlutterError(code: "busy",
                        message: "Выбор папки уже идёт", details: nil))
                    return
                }
                pendingFolderResult = result
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.prompt = "Выбрать"
                panel.begin { resp in
                    let res = PnDevice.pendingFolderResult
                    PnDevice.pendingFolderResult = nil
                    if resp == .OK, let url = panel.url {
                        res?(url.path)
                    } else {
                        res?(nil)
                    }
                }
            case "folderInfo":
                guard let uri = (call.arguments as? [String: Any])?["uri"] as? String,
                      !uri.isEmpty else {
                    result(["ok": false]); return
                }
                let fm = FileManager.default
                var isDir: ObjCBool = false
                let exists = fm.fileExists(atPath: uri, isDirectory: &isDir)
                    && isDir.boolValue
                var writable = false
                if exists {
                    writable = fm.isWritableFile(atPath: uri)
                }
                result(["ok": exists, "granted": writable,
                        "name": (uri as NSString).lastPathComponent])
            case "writeToFolder":
                let args = call.arguments as? [String: Any]
                guard let dir = args?["uri"] as? String,
                      let name = args?["name"] as? String,
                      (args?["srcPath"] != nil || args?["dataB64"] != nil)
                else {
                    result(FlutterError(code: "args",
                        message: "uri/name and srcPath|dataB64 required",
                        details: nil))
                    return
                }
                // АТОМИНАРНО как на Android: tmp → удалить старый → rename.
                DispatchQueue.global().async {
                    let outDir = URL(fileURLWithPath: dir)
                    let final = outDir.appendingPathComponent(name)
                    let tmp = outDir.appendingPathComponent(".pn-tmp-\(name)")
                    do {
                        try? FileManager.default.removeItem(at: tmp)
                        if let src = args?["srcPath"] as? String {
                            try FileManager.default.copyItem(
                                at: URL(fileURLWithPath: src), to: tmp)
                        } else if let b64 = args?["dataB64"] as? String,
                                  let data = Data(base64Encoded:
                                    b64.replacingOccurrences(of: "\n", with: "")) {
                            try data.write(to: tmp)
                        }
                        var overwriteWarn = false
                        if FileManager.default.fileExists(atPath: final.path) {
                            try? FileManager.default.removeItem(at: final)
                            if FileManager.default.fileExists(atPath: final.path) {
                                overwriteWarn = true
                            }
                        }
                        DispatchQueue.main.async {
                            if overwriteWarn {
                                // старый не удалился — новый кладём рядом под tmp-именем
                                result(["ok": true,
                                        "path": "\(name) (старая версия не удалена)"])
                            } else {
                                do {
                                    try FileManager.default.moveItem(at: tmp, to: final)
                                    result(["ok": true, "path": name])
                                } catch {
                                    result(["ok": false,
                                            "error": error.localizedDescription])
                                }
                            }
                        }
                    } catch {
                        DispatchQueue.main.async {
                            result(["ok": false,
                                    "error": error.localizedDescription])
                        }
                    }
                }
            case "forgetFolder":
                result(true) // persistable-грантов нет — no-op
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    private static func deviceInfo() -> [String: Any] {
        let proc = ProcessInfo.processInfo
        var info: [String: Any] = [
            "model": Host.current().localizedName ?? "Mac",
            "macos": proc.operatingSystemVersionString,
            "ramTotal": proc.physicalMemory,
            "ramAvail": availableMemory(),
        ]
        var st = statfs()
        if statfs("/", &st) == 0 {
            let bsize = UInt64(st.f_bsize)
            info["diskTotal"] = bsize * UInt64(st.f_blocks)
            info["diskFree"] = bsize * UInt64(st.f_bavail)
        }
        if let pi = Bundle.main.infoDictionary {
            info["appVersion"] = pi["CFBundleShortVersionString"] ?? "?"
            info["appBuild"] = pi["CFBundleVersion"] ?? "0"
        }
        return info
    }

    /// свободная память = free + inactive страницы (как availMem на Android)
    private static func availableMemory() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let pageSize = UInt64(vm_kernel_page_size)
        return UInt64(stats.free_count + stats.inactive_count) * pageSize
    }
}
