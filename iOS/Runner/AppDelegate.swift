import UIKit
import CoreMIDI
import Flutter
import integration_test

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var badgeMidi: BadgeMidiBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    badgeMidi = BadgeMidiBridge(messenger: engineBridge.applicationRegistrar.messenger())
    let clipboard = FlutterMethodChannel(
      name: "org.fossasia.badgemagic/image_clipboard",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    clipboard.setMethodCallHandler { call, result in
      guard call.method == "readImage" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let pasteboard = UIPasteboard.general
      guard pasteboard.hasImages, let image = pasteboard.image else {
        result(nil)
        return
      }

      let scale = min(1, 1024 / max(image.size.width, image.size.height))
      let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      let png = UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
        image.draw(in: CGRect(origin: .zero, size: size))
      }
      result(FlutterStandardTypedData(bytes: png))
    }
  }
}

/// Core MIDI owns USB enumeration. Flutter sends one request at a time.
private final class BadgeMidiBridge {
  static let header: [UInt8] = [0xf0, 0x7d, 0x42, 0x4d, 1]
  private var client = MIDIClientRef()
  private var input = MIDIPortRef()
  private var output = MIDIPortRef()
  private var channel: FlutterMethodChannel
  private var sources: Set<MIDIEndpointRef> = []
  private var buffers: [MIDIEndpointRef: [UInt8]] = [:]
  private var pending: (source: MIDIEndpointRef, token: [UInt8], result: FlutterResult)?
  private var token: UInt32 = 0
  private var status: OSStatus = 0

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "org.fossasia.badgemagic/usb_midi", binaryMessenger: messenger)
    status = MIDIClientCreateWithBlock("Badge Magic" as CFString, &client) { [weak self] _ in
      DispatchQueue.main.async { self?.refresh() }
    }
    if status == noErr {
      status = MIDIOutputPortCreate(client, "Badge USB output" as CFString, &output)
    }
    if status == noErr {
      status = MIDIInputPortCreateWithBlock(client, "Badge USB" as CFString, &input) { [weak self] list, context in
        guard let context else { return }
        let source = MIDIEndpointRef(UInt(bitPattern: context))
        // The packet memory belongs to Core MIDI and is valid only in this callback.
        var bytes: [UInt8] = []
        let offset = MemoryLayout<MIDIPacketList>.offset(of: \MIDIPacketList.packet)!
        var packet = UnsafeRawPointer(list).advanced(by: offset).assumingMemoryBound(to: MIDIPacket.self)
        for _ in 0..<list.pointee.numPackets {
          let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!
          let data = UnsafeRawPointer(packet).advanced(by: dataOffset).assumingMemoryBound(to: UInt8.self)
          bytes.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(packet.pointee.length)))
          packet = UnsafePointer(MIDIPacketNext(packet))
        }
        let received = bytes
        DispatchQueue.main.async { self?.receive(received, source: source) }
      }
    }
    refresh()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return }
      switch call.method {
      case "devices":
        if self.status == noErr {
          result(self.endpoints().map { ["source": Int($0.source), "destination": Int($0.destination)] })
        } else {
          result(FlutterError(code: "midi", message: "Core MIDI could not start (\(self.status)).", details: nil))
        }
      case "request":
        guard let args = call.arguments as? [String: Any],
              let identifier = args["source"] as? Int,
              let source = MIDIEndpointRef(exactly: identifier),
              let bytes = args["bytes"] as? FlutterStandardTypedData else {
          result(FlutterError(code: "arguments", message: "Invalid MIDI request.", details: nil))
          return
        }
        self.request(source: source, bytes: Array(bytes.data), result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func endpoints() -> [(source: MIDIEndpointRef, destination: MIDIEndpointRef)] {
    var endpoints: [(MIDIEndpointRef, MIDIEndpointRef)] = []
    for index in 0..<MIDIGetNumberOfDevices() {
      let device = MIDIGetDevice(index)
      var driver: Unmanaged<CFString>?
      MIDIObjectGetStringProperty(device, kMIDIPropertyDriverOwner, &driver)
      let owner = (driver?.takeRetainedValue() as String?) ?? ""
      for entityIndex in 0..<MIDIDeviceGetNumberOfEntities(device) {
        let entity = MIDIDeviceGetEntity(device, entityIndex)
        guard MIDIEntityGetNumberOfSources(entity) == 1,
              MIDIEntityGetNumberOfDestinations(entity) == 1 else { continue }
        let source = MIDIEntityGetSource(entity, 0)
        var name: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &name)
        let label = (name?.takeRetainedValue() as String?) ?? ""
        var product: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(device, kMIDIPropertyName, &product)
        let productName = (product?.takeRetainedValue() as String?) ?? ""
        var offline: Int32 = 0
        MIDIObjectGetIntegerProperty(device, kMIDIPropertyOffline, &offline)
        guard offline == 0, !owner.localizedCaseInsensitiveContains("bluetooth"),
              (label + " " + productName).localizedCaseInsensitiveContains("LED Badge Magic") else { continue }
        endpoints.append((source, MIDIEntityGetDestination(entity, 0)))
      }
    }
    return endpoints
  }

  private func refresh() {
    guard status == noErr else { return }
    let available = Set(endpoints().map(\.source))
    for source in sources.subtracting(available) {
      MIDIPortDisconnectSource(input, source)
      buffers.removeValue(forKey: source)
      if pending?.source == source {
        finish(FlutterError(code: "unplugged", message: "Badge disconnected during the USB transfer.", details: nil))
      }
    }
    sources.formIntersection(available)
    for source in available.subtracting(sources) {
      if MIDIPortConnectSource(input, source, UnsafeMutableRawPointer(bitPattern: UInt(source))) == noErr {
        sources.insert(source)
      }
    }
  }

  private static func checksum(_ bytes: [UInt8]) -> UInt8 {
    bytes.reduce(0) { crc, byte in
      var value = crc ^ byte
      for _ in 0..<8 { value = (value << 1) ^ ((value & 0x80) == 0 ? 0 : 7) }
      return value
    }
  }

  private func request(source: MIDIEndpointRef, bytes: [UInt8], result: @escaping FlutterResult) {
    refresh()
    guard pending == nil, sources.contains(source),
          let pair = endpoints().first(where: { $0.source == source }),
          !bytes.isEmpty, bytes.count <= 1033 else {
      result(FlutterError(code: "unavailable", message: "USB badge unavailable or busy.", details: nil))
      return
    }
    token &+= 1
    let tag = (0..<4).map { UInt8(truncatingIfNeeded: token >> (8 * $0)) }
    var body = tag + bytes
    body.append(Self.checksum(body))
    var message = Self.header
    for start in stride(from: 0, to: body.count, by: 7) {
      let group = body[start..<min(start + 7, body.count)]
      message.append(group.enumerated().reduce(0) {
        $0 | (($1.element >> 7) << $1.offset)
      })
      message.append(contentsOf: group.map { $0 & 0x7f })
    }
    message.append(0xf7)
    pending = (source, tag, result)
    // Send the bounded SysEx as one packet list on the USB endpoint.
    let capacity = MemoryLayout<MIDIPacketList>.size + message.count
    let memory = UnsafeMutableRawPointer.allocate(
      byteCount: capacity, alignment: MemoryLayout<MIDIPacketList>.alignment)
    defer { memory.deallocate() }
    let list = memory.bindMemory(to: MIDIPacketList.self, capacity: 1)
    let first = MIDIPacketListInit(list)
    let appended = message.withUnsafeBufferPointer {
      MIDIPacketListAdd(list, capacity, first, 0, $0.count, $0.baseAddress!)
    }
    guard appended != nil else {
      finish(FlutterError(code: "send", message: "The USB MIDI packet could not be queued.", details: nil))
      return
    }
    let sent = MIDISend(output, pair.destination, list)
    if sent != noErr {
      finish(FlutterError(code: "send", message: "Core MIDI send failed (\(sent)).", details: nil))
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + (bytes[0] == 4 ? 20 : 8)) { [weak self] in
      guard let self, self.pending?.token == tag else { return }
      self.finish(FlutterError(code: "timeout", message: "The USB badge did not acknowledge the request.", details: nil))
    }
  }

  private func receive(_ bytes: [UInt8], source: MIDIEndpointRef) {
    for byte in bytes {
      if byte == 0xf0 {
        buffers[source] = [byte]
      } else if byte == 0xf7, let packet = buffers.removeValue(forKey: source) {
        decode(packet, source: source)
      } else if byte < 0x80, let count = buffers[source]?.count, count < 64 {
        buffers[source]?.append(byte)
      }
    }
  }

  private func decode(_ packet: [UInt8], source: MIDIEndpointRef) {
    guard let pending, pending.source == source, packet.starts(with: Self.header) else { return }
    var body: [UInt8] = []
    for start in stride(from: Self.header.count, to: packet.count, by: 8) {
      for index in (start + 1)..<min(start + 8, packet.count) {
        body.append(packet[index] | (((packet[start] >> (index - start - 1)) & 1) << 7))
      }
    }
    guard body.count >= 7, Array(body.prefix(4)) == pending.token,
          Self.checksum(Array(body.dropLast())) == body.last else { return }
    finish(FlutterStandardTypedData(bytes: Data(body.dropFirst(4).dropLast())))
  }

  private func finish(_ value: Any) {
    let result = pending?.result
    pending = nil
    result?(value)
  }
}
