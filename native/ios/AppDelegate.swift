// 编译时由 GitHub Actions 复制到 ios/Runner/AppDelegate.swift（替换 flutter create 生成的版本）。
//
// 作用：在 iOS 26 及以上用苹果原生的「液态玻璃」（UIGlassEffect）画底部工具栏。
// 工具栏是叠在 Flutter 画面上的原生视图：
// * Flutter 通过 "spider/glass_bar" 通道告诉它位置、按钮、能否点击、角标、是否显示；
// * 按钮被点击时，通过同一通道把按钮 id 发回 Flutter 处理。
// iOS 26 以下 isSupported 返回 false，Flutter 继续用自己画的模拟玻璃工具栏。

import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var glassBridge: GlassBarBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "SpiderGlassBar") {
      glassBridge = GlassBarBridge(registrar: registrar)
    }
  }
}

/// Flutter 与原生玻璃工具栏之间的通道。
final class GlassBarBridge: NSObject {
  private let registrar: FlutterPluginRegistrar
  private let channel: FlutterMethodChannel
  /// 实际类型是 GlassBarView（只在 iOS 26 以上创建）。
  private var bar: UIView?

  init(registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
    channel = FlutterMethodChannel(name: "spider/glass_bar", binaryMessenger: registrar.messenger())
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  /// 显示 Flutter 画面的视图（工具栏加在它上面）。
  private func hostView() -> UIView? {
    if let view = registrar.viewController?.view {
      return view
    }
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      let window = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first
      if let view = window?.rootViewController?.view {
        return view
      }
    }
    return nil
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isSupported":
      if #available(iOS 26.0, *) {
        result(true)
      } else {
        result(false)
      }
    case "update":
      if #available(iOS 26.0, *) {
        guard let args = call.arguments as? [String: Any], let host = hostView() else {
          result(nil)
          return
        }
        let glass: GlassBarView
        if let existing = bar as? GlassBarView {
          glass = existing
        } else {
          glass = GlassBarView { [weak self] id in
            self?.channel.invokeMethod("tap", arguments: id)
          }
          bar = glass
        }
        if glass.superview !== host {
          glass.removeFromSuperview()
          host.addSubview(glass)
        }
        host.bringSubviewToFront(glass)
        glass.apply(args)
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

/// 带角标（剩余次数）的工具栏按钮。
@available(iOS 26.0, *)
final class BadgeButton: UIButton {
  let badge = UILabel()

  func setupBadge() {
    badge.font = UIFont.systemFont(ofSize: 10, weight: .bold)
    badge.textColor = .black
    badge.textAlignment = .center
    badge.backgroundColor = UIColor(red: 0.88, green: 0.65, blue: 0.15, alpha: 1)
    badge.layer.cornerRadius = 8
    badge.layer.masksToBounds = true
    badge.isUserInteractionEnabled = false
    badge.isHidden = true
    addSubview(badge)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let width = max(16, badge.intrinsicContentSize.width + 8)
    badge.frame = CGRect(x: bounds.midX + 5, y: 3, width: width, height: 16)
    bringSubviewToFront(badge)
  }
}

/// 液态玻璃胶囊工具栏。
@available(iOS 26.0, *)
final class GlassBarView: UIView {
  private let effectView: UIVisualEffectView
  private let stack = UIStackView()
  private var buttons: [String: BadgeButton] = [:]
  private var order: [String] = []
  private let onTap: (String) -> Void

  init(onTap: @escaping (String) -> Void) {
    self.onTap = onTap
    let glass = UIGlassEffect(style: .regular)
    glass.isInteractive = true
    effectView = UIVisualEffectView(effect: glass)
    super.init(frame: .zero)
    // 牌桌是深色的：固定用深色外观，图标和文字为白色。
    overrideUserInterfaceStyle = .dark
    backgroundColor = .clear
    effectView.cornerConfiguration = .capsule()
    addSubview(effectView)
    stack.axis = .horizontal
    stack.distribution = .fillEqually
    stack.alignment = .fill
    effectView.contentView.addSubview(stack)
    isHidden = true
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    effectView.frame = bounds
    stack.frame = effectView.contentView.bounds.insetBy(dx: 6, dy: 0)
  }

  /// 应用 Flutter 发来的状态：
  /// frame: [x, y, 宽, 高]（Flutter 逻辑像素 = iOS 点）；
  /// items: [{id, title, symbol, enabled, badge?}]；visible: 是否显示。
  func apply(_ args: [String: Any]) {
    if let f = args["frame"] as? [NSNumber], f.count == 4 {
      let rect = CGRect(
        x: f[0].doubleValue, y: f[1].doubleValue,
        width: f[2].doubleValue, height: f[3].doubleValue)
      if frame != rect {
        frame = rect
      }
    }
    let items = args["items"] as? [[String: Any]] ?? []
    let ids = items.compactMap { $0["id"] as? String }
    if ids != order {
      rebuild(items)
    }
    for item in items {
      guard let id = item["id"] as? String, let button = buttons[id] else { continue }
      let enabled = item["enabled"] as? Bool ?? true
      if button.isEnabled != enabled {
        button.isEnabled = enabled
      }
      button.alpha = enabled ? 1 : 0.4
      if let badge = item["badge"] as? String, !badge.isEmpty {
        button.badge.text = badge
        button.badge.isHidden = false
        button.badge.alpha = enabled ? 1 : 0.6
        button.accessibilityValue = "剩余 \(badge) 次"
      } else {
        button.badge.isHidden = true
        button.accessibilityValue = nil
      }
      button.setNeedsLayout()
    }
    let visible = args["visible"] as? Bool ?? true
    isHidden = !visible
    setNeedsLayout()
  }

  private func rebuild(_ items: [[String: Any]]) {
    for view in stack.arrangedSubviews {
      stack.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
    buttons = [:]
    order = []
    for item in items {
      guard let id = item["id"] as? String else { continue }
      let title = item["title"] as? String ?? ""
      let symbol = item["symbol"] as? String ?? "circle"
      var config = UIButton.Configuration.plain()
      config.image = UIImage(
        systemName: symbol,
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium))
      config.imagePlacement = .top
      config.imagePadding = 3
      config.baseForegroundColor = .white
      var text = AttributedString(title)
      text.font = UIFont.systemFont(ofSize: 11, weight: .medium)
      config.attributedTitle = text
      config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
      let button = BadgeButton(configuration: config)
      button.setupBadge()
      button.addAction(UIAction { [weak self] _ in self?.onTap(id) }, for: .touchUpInside)
      button.accessibilityLabel = title
      stack.addArrangedSubview(button)
      buttons[id] = button
      order.append(id)
    }
  }
}
