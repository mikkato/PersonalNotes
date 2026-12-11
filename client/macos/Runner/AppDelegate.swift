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

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
