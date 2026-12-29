import Flutter
import UIKit
import CryptoKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var links: FlutterMethodChannel?
  private var pendingLink: String?
  private var push: FlutterMethodChannel?
  private var apnsToken: String?
  private var pendingPushOpen: [String: String]?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if let notification = launchOptions?[.remoteNotification] as? [AnyHashable: Any] {
      pendingPushOpen = Self.pushData(notification)
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DshRemoteE2EE") else {
      return
    }
    links = FlutterMethodChannel(
      name: "com.dshremote/links",
      binaryMessenger: registrar.messenger()
    )
    links?.setMethodCallHandler { [weak self] call, result in
      if call.method == "initialLink" {
        result(self?.pendingLink)
        self?.pendingLink = nil
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    push = FlutterMethodChannel(
      name: "com.dshremote/push",
      binaryMessenger: registrar.messenger()
    )
    push?.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "configure":
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in
          DispatchQueue.main.async {
            UIApplication.shared.registerForRemoteNotifications()
          }
        }
        result(self.apnsToken)
      case "initialNotification":
        result(self.pendingPushOpen)
        self.pendingPushOpen = nil
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    let channel = FlutterMethodChannel(
      name: "com.dshremote/e2ee",
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      do {
        let arguments = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "generateKeyPair":
          let key = P256.KeyAgreement.PrivateKey()
          result([
            "privateKey": key.rawRepresentation.base64URL,
            "publicKey": key.publicKey.x963Representation.base64URL
          ])
        case "deriveSessionKey":
          result(try Self.deriveSessionKey(arguments))
        case "seal":
          result(try Self.seal(arguments))
        case "open":
          result(try Self.open(arguments))
        default:
          result(FlutterMethodNotImplemented)
        }
      } catch {
        result(FlutterError(code: "e2ee-failed", message: error.localizedDescription, details: nil))
      }
    }
  }

  func handlePairingLink(_ url: URL) {
    guard url.scheme == "dsh-remote", (url.host == "pair" || url.host == "lan") else { return }
    if let links {
      links.invokeMethod("link", arguments: url.absoluteString)
    } else {
      pendingLink = url.absoluteString
    }
  }

  func handlePushOpen(_ raw: [AnyHashable: Any]) {
    let data = Self.pushData(raw)
    guard !data.isEmpty else { return }
    if let push {
      push.invokeMethod("opened", arguments: data)
    } else {
      pendingPushOpen = data
    }
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    apnsToken = token
    push?.invokeMethod("token", arguments: token)
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    handlePushOpen(response.notification.request.content.userInfo)
    super.userNotificationCenter(
      center,
      didReceive: response,
      withCompletionHandler: completionHandler
    )
  }

  private static func pushData(_ raw: [AnyHashable: Any]) -> [String: String] {
    var data: [String: String] = [:]
    for key in ["deviceId", "sessionId", "eventId", "kind"] {
      if let value = raw[key] as? String, !value.isEmpty {
        data[key] = value
      }
    }
    return data
  }

  private static func deriveSessionKey(_ arguments: [String: Any]) throws -> String {
    let privateKey = try P256.KeyAgreement.PrivateKey(
      rawRepresentation: try Data(base64URL: arguments["privateKey"] as? String ?? ""))
    let peer = try P256.KeyAgreement.PublicKey(
      x963Representation: try Data(base64URL: arguments["peerPublicKey"] as? String ?? ""))
    let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
    let key = shared.hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: Data(),
      sharedInfo: Data((arguments["context"] as? String ?? "").utf8),
      outputByteCount: 32)
    return key.withUnsafeBytes { Data($0).base64URL }
  }

  private static func seal(_ arguments: [String: Any]) throws -> [String: Any] {
    let key = SymmetricKey(data: try Data(base64URL: arguments["key"] as? String ?? ""))
    let context = arguments["context"] as? String ?? ""
    let sequence = (arguments["sequence"] as? NSNumber)?.int64Value ?? 0
    guard sequence > 0 else { throw E2eeError.invalidSequence }
    let nonce = AES.GCM.Nonce()
    let aad = Data("\(context):\(sequence)".utf8)
    let box = try AES.GCM.seal(
      Data((arguments["plaintext"] as? String ?? "{}").utf8),
      using: key,
      nonce: nonce,
      authenticating: aad)
    let nonceData = nonce.withUnsafeBytes { Data($0) }
    return [
      "version": 1,
      "sequence": sequence,
      "nonce": nonceData.base64URL,
      "ciphertext": box.ciphertext.base64URL,
      "tag": box.tag.base64URL
    ]
  }

  private static func open(_ arguments: [String: Any]) throws -> String {
    let envelope = arguments["envelope"] as? [String: Any] ?? [:]
    guard (envelope["version"] as? NSNumber)?.intValue == 1 else {
      throw E2eeError.unsupportedVersion
    }
    let sequence = (envelope["sequence"] as? NSNumber)?.int64Value ?? 0
    guard sequence > 0 else { throw E2eeError.invalidSequence }
    let key = SymmetricKey(data: try Data(base64URL: arguments["key"] as? String ?? ""))
    let context = arguments["context"] as? String ?? ""
    let nonce = try AES.GCM.Nonce(data: try Data(base64URL: envelope["nonce"] as? String ?? ""))
    let box = try AES.GCM.SealedBox(
      nonce: nonce,
      ciphertext: try Data(base64URL: envelope["ciphertext"] as? String ?? ""),
      tag: try Data(base64URL: envelope["tag"] as? String ?? ""))
    let aad = Data("\(context):\(sequence)".utf8)
    let plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
    guard let text = String(data: plaintext, encoding: .utf8) else {
      throw E2eeError.invalidPlaintext
    }
    return text
  }
}

private enum E2eeError: LocalizedError {
  case invalidBase64, invalidSequence, unsupportedVersion, invalidPlaintext
  var errorDescription: String? {
    switch self {
    case .invalidBase64: return "Invalid base64url value"
    case .invalidSequence: return "Invalid E2EE sequence"
    case .unsupportedVersion: return "Unsupported E2EE version"
    case .invalidPlaintext: return "Invalid E2EE plaintext"
    }
  }
}

private extension Data {
  init(base64URL value: String) throws {
    var text = value.replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    text += String(repeating: "=", count: (4 - text.count % 4) % 4)
    guard let data = Data(base64Encoded: text) else { throw E2eeError.invalidBase64 }
    self = data
  }

  var base64URL: String {
    base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}
