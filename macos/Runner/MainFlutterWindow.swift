import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  // halcyon/window (lib/services/window/window_geometry_service.dart): the
  // same methods and argument shapes as the Windows and Linux runners.
  private var windowChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    // The window starts hidden (MainMenu.xib visibleAtLaunch="NO"); Dart sets
    // its restored bounds and shows it.
    if #available(macOS 11.0, *) {
      self.titlebarSeparatorStyle = .none
    }

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerWindowChannel(messenger: flutterViewController.engine.binaryMessenger)
    // FlutterViewController starts the engine in viewWillAppear, which a
    // hidden window never reaches; start it here so Dart can restore and show
    // the window. viewWillAppear skips its start when the engine runs.
    if !flutterViewController.engine.run(withEntrypoint: nil) {
      fatalError("Flutter engine failed to start")
    }

    super.awakeFromNib()
  }

  // macOS screen space: points (scale 1 to Flutter logical px), origin at the
  // bottom left of the first screen. The channel uses a top-left origin.
  private var desktopTop: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }

  private func topLeft(_ rect: NSRect) -> [String: Any] {
    return [
      "left": Double(rect.minX), "top": Double(desktopTop - rect.maxY),
      "width": Double(rect.width), "height": Double(rect.height),
    ]
  }

  private func registerWindowChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "halcyon/window", binaryMessenger: messenger)
    windowChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "NO_WINDOW", message: "window released", details: nil))
        return
      }
      let arguments = call.arguments as? [String: Double]
      switch call.method {
      case "frame":
        var frame = self.topLeft(self.frame)
        frame["maximized"] = self.isZoomed
        frame["minimized"] = self.isMiniaturized
        frame["fullScreen"] = self.styleMask.contains(.fullScreen)
        result(frame)
      case "displays":
        result(NSScreen.screens.enumerated().map { index, screen -> [String: Any] in
          var entry = self.topLeft(screen.visibleFrame)
          let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
          entry["id"] = "\(number ?? index)"
          entry["scale"] = 1.0
          entry["primary"] = index == 0
          return entry
        })
      case "setFrame":
        guard let left = arguments?["left"], let top = arguments?["top"],
          let width = arguments?["width"], let height = arguments?["height"]
        else {
          result(FlutterError(code: "INVALID_ARGS", message: "setFrame needs left, top, width, height", details: call.arguments))
          return
        }
        self.setFrame(
          NSRect(x: left, y: Double(self.desktopTop) - top - height, width: width, height: height),
          display: true)
        result(nil)
      case "setMinimumSize":
        guard let width = arguments?["width"], let height = arguments?["height"] else {
          result(FlutterError(code: "INVALID_ARGS", message: "setMinimumSize needs width, height", details: call.arguments))
          return
        }
        self.minSize = NSSize(width: width, height: height)
        result(nil)
      case "maximize":
        if !self.isZoomed { self.zoom(nil) }
        result(nil)
      case "show":
        self.makeKeyAndOrderFront(nil)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    for name in [
      NSWindow.didMoveNotification, NSWindow.didResizeNotification,
      NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
      NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
    ] {
      NotificationCenter.default.addObserver(
        forName: name, object: self, queue: .main
      ) { [weak self] _ in
        self?.windowChannel?.invokeMethod("frameChanged", arguments: nil)
      }
    }
  }
}
