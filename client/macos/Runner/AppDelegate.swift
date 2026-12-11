import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  @objc override func applicationDidFinishLaunching(_ notification: Notification) {
    // v1.9.14-порт (аналог PnApp.onCreate): crash-хуки ДО запуска Flutter —
    // native-краш на самом старте тоже оставляет файл в Downloads.
    // super НЕ вызывать: у FlutterAppDelegate этот optional-метод
    // не реализован → unrecognized selector (проверено крашем).
    PnLog.installCrashHooks()
    PnDevice.installLockWatcher()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  /// macOS-порт: стандартный terminate: рвёт Dart VM (shutDownEngine), пока
  /// sqlite ещё жив: GC/isolate при закрытии БД зовёт xDestroy кастомных
  /// функций drift, а их FFI-колбэки уже удалены → «Callback invoked after
  /// it has been deleted» → abort (краш 2026-12-11 15:26, SystemNavigator.pop
  /// на экране разблокировки). Гасим процесс сразу, без разборки VM:
  /// каждый sqlite-коммит уже durable, WAL дожурится при следующем открытии.
  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    DispatchQueue.main.async { exit(0) }
    return .terminateCancel
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
