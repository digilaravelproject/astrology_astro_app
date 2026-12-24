import Flutter
import PushKit
import UIKit
import flutter_callkit_incoming
import flutter_local_notifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, PKPushRegistryDelegate {
  private var voipRegistry: PKPushRegistry?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    FlutterLocalNotificationsPlugin.setPluginRegistrantCallback { (registry) in
      GeneratedPluginRegistrant.register(with: registry)
    }

    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().delegate = self as? UNUserNotificationCenterDelegate
    }

    // Phase 5C: Register PushKit VoIP registry on iOS so killed/locked astrologer devices ring instantly.
    let registry = PKPushRegistry(queue: .main)
    registry.delegate = self
    registry.desiredPushTypes = [.voIP]
    self.voipRegistry = registry

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
  }

  // MARK: - PKPushRegistryDelegate (Phase 5C)

  func pushRegistry(
    _ registry: PKPushRegistry,
    didUpdate credentials: PKPushCredentials,
    for type: PKPushType
  ) {
    guard type == .voIP else { return }
    let token = credentials.token.map { String(format: "%02x", $0) }.joined()
    SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP(token)
  }

  func pushRegistry(
    _ registry: PKPushRegistry,
    didInvalidatePushTokenFor type: PKPushType
  ) {
    guard type == .voIP else { return }
    SwiftFlutterCallkitIncomingPlugin.sharedInstance?.setDevicePushTokenVoIP("")
  }

  func pushRegistry(
    _ registry: PKPushRegistry,
    didReceiveIncomingPushWith payload: PKPushPayload,
    for type: PKPushType,
    completion: @escaping () -> Void
  ) {
    guard type == .voIP else {
      completion()
      return
    }

    let dict = payload.dictionaryPayload
    let sessionId = (dict["session_id"] as? String) ?? String(describing: dict["session_id"] ?? UUID().uuidString)
    let callerName = (dict["caller_name"] as? String) ?? "User"
    let callerAvatar = (dict["caller_avatar"] as? String) ?? ""
    let callType = (dict["call_type"] as? String) ?? "audio"
    let transport = (dict["transport"] as? String) ?? "p2p"
    let roomName = (dict["room_name"] as? String) ?? ""

    let data = flutter_callkit_incoming.Data(
      id: sessionId,
      nameCaller: callerName,
      handle: "Surya Path Call",
      type: callType == "video" ? 1 : 0
    )
    data.avatar = callerAvatar
    data.extra = [
      "session_id": sessionId,
      "type": "call",
      "caller_name": callerName,
      "caller_avatar": callerAvatar,
      "call_type": callType,
      "transport": transport,
      "room_name": roomName,
    ]
    data.duration = 45000

    // Apple requirement: MUST synchronously report the incoming CallKit call before invoking completion().
    SwiftFlutterCallkitIncomingPlugin.sharedInstance?.showCallkitIncoming(data, fromPushKit: true)
    completion()
  }
}
