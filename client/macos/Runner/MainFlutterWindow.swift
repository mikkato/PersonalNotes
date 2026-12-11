import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // нативные каналы порта (контракт — MainActivity.kt)
    let reg = flutterViewController.registrar(forPlugin: "PnNative")
    PnLog.attach(to: reg)
    PnDevice.attach(to: reg)

    super.awakeFromNib()
  }
}
