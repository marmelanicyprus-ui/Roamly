// Обмен рядом iPhone ↔ iPhone без интернета (Multipeer Connectivity: Wi‑Fi и Bluetooth сами).
// Все телефоны объявляют себя и ищут; соединение просит тот, у кого id телефона меньше; приглашения принимаются сами.
// Данные — те же сообщения, что у Android (hello / ev / loc), байтами. Android ↔ iPhone — через сервер.
import Flutter
import MultipeerConnectivity
import UIKit

public class RoamlyNetPlugin: NSObject, FlutterPlugin, FlutterStreamHandler,
  MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate {

  private static let serviceType = "roamly-sync"
  private var sink: FlutterEventSink?
  private var peer: MCPeerID?
  private var session: MCSession?
  private var advertiser: MCNearbyServiceAdvertiser?
  private var browser: MCNearbyServiceBrowser?
  private var deviceId = ""
  private var peersById: [String: MCPeerID] = [:]   // device id → peer
  private var idsByPeer: [MCPeerID: String] = [:]

  public static func register(with registrar: FlutterPluginRegistrar) {
    let inst = RoamlyNetPlugin()
    let ch = FlutterMethodChannel(name: "roamly_mp", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(inst, channel: ch)
    let ev = FlutterEventChannel(name: "roamly_mp/events", binaryMessenger: registrar.messenger())
    ev.setStreamHandler(inst)
    // состояние сети на iPhone не спрашиваем — канал roamly_net отвечает «неизвестно»
    let net = FlutterMethodChannel(name: "roamly_net", binaryMessenger: registrar.messenger())
    net.setMethodCallHandler { call, result in
      if call.method == "secure" { result(false) } else { result(FlutterMethodNotImplemented) }
    }
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  private func emit(_ m: [String: Any]) {
    DispatchQueue.main.async { self.sink?(m) }
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "start":
      start(device: args["device"] as? String ?? UUID().uuidString)
      result(true)
    case "stop":
      stop()
      result(true)
    case "browse":
      let on = args["on"] as? Bool ?? true
      if on { browser?.startBrowsingForPeers() } else { browser?.stopBrowsingForPeers() }
      result(true)
    case "send":
      guard let to = args["peer"] as? String, let data = args["data"] as? FlutterStandardTypedData,
            let s = session, let p = peersById[to] else { result(false); return }
      do {
        try s.send(data.data, toPeers: [p], with: .reliable)
        result(true)
      } catch {
        result(false)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func start(device: String) {
    stop()
    deviceId = device
    // имя пира — короткое (до 63 байт), сам id телефона передаём в discoveryInfo
    let p = MCPeerID(displayName: String(device.prefix(40)))
    peer = p
    let s = MCSession(peer: p, securityIdentity: nil, encryptionPreference: .required)
    s.delegate = self
    session = s
    let a = MCNearbyServiceAdvertiser(peer: p, discoveryInfo: ["d": device], serviceType: RoamlyNetPlugin.serviceType)
    a.delegate = self
    a.startAdvertisingPeer()
    advertiser = a
    let b = MCNearbyServiceBrowser(peer: p, serviceType: RoamlyNetPlugin.serviceType)
    b.delegate = self
    b.startBrowsingForPeers()
    browser = b
  }

  private func stop() {
    advertiser?.stopAdvertisingPeer()
    browser?.stopBrowsingForPeers()
    session?.disconnect()
    advertiser = nil
    browser = nil
    session = nil
    peersById.removeAll()
    idsByPeer.removeAll()
  }

  // MARK: поиск

  public func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
    let other = info?["d"] ?? peerID.displayName
    guard other != deviceId, let s = session else { return }
    idsByPeer[peerID] = other
    // просит тот, у кого id меньше — без встречных приглашений
    if deviceId < other && !s.connectedPeers.contains(peerID) {
      browser.invitePeer(peerID, to: s, withContext: deviceId.data(using: .utf8), timeout: 20)
    }
  }

  public func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}

  public func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID,
                         withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
    if let c = context, let other = String(data: c, encoding: .utf8) { idsByPeer[peerID] = other }
    // данные поездок всё равно уходят только тем, у кого эта поездка есть
    invitationHandler(true, session)
  }

  // MARK: сессия

  public func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
    let id = idsByPeer[peerID] ?? peerID.displayName
    switch state {
    case .connected:
      peersById[id] = peerID
      emit(["e": "connected", "peer": id])
    case .notConnected:
      peersById.removeValue(forKey: id)
      emit(["e": "lost", "peer": id])
    default:
      break
    }
  }

  public func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
    let id = idsByPeer[peerID] ?? peerID.displayName
    emit(["e": "data", "peer": id, "data": FlutterStandardTypedData(bytes: data)])
  }

  public func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
  public func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
  public func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}
