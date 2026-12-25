import Network
import CMoonlight
import Foundation
import Security
import Testing
@testable import PortholeKit

@Test func makesACertificateOthersCanRead() throws {
    let identity = try Identity()
    let certificate = try #require(SecCertificateCreateWithData(nil, identity.certificate as CFData))
    #expect(SecCertificateCopySubjectSummary(certificate) as String? == "Porthole")
    let open = try #require(SecCertificateCopyKey(certificate))
    let message = Data("hello".utf8)
    #expect(SecKeyVerifySignature(open, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, try identity.sign(message) as CFData, nil))
    #expect(DER.signature(ofCertificate: identity.certificate)?.count == 256)
    #expect(PEM.decode(PEM.encode(identity.certificate)) == identity.certificate)
    _ = try identity.forTLS()
}

@Test func pairingKeyMatchesTheProtocol() {
    // SHA-256 of sixteen zero bytes then "1234", cut to 16 bytes.
    #expect(Pairing.key(salt: Data(count: 16), pin: "1234").count == 16)
    let key = Data((0..<16).map { UInt8($0) })
    // FIPS 197 appendix C.1.
    let plain = Data(hex: "00112233445566778899aabbccddeeff")!
    #expect(Pairing.aes(plain, key: key, 0).hex == "69c4e0d86a7b0430d8cdb78070b4c55a")
    #expect(Pairing.aes(Pairing.aes(plain, key: key, 0), key: key, 1) == plain)
    #expect(Data(hex: "0g") == nil && Data(hex: "abc") == nil)
}

/// The C core's two ciphers, through the same calls it makes.
@Test func coreCiphersRoundTripAndRejectReplays() throws {
    GCM.install()
    let sender = try #require(PltCreateCryptoContext(0)), receiver = try #require(PltCreateCryptoContext(1))
    defer { PltDestroyCryptoContext(sender); PltDestroyCryptoContext(receiver) }
    var key = [UInt8](repeating: 7, count: 16)

    func seal(_ sequence: UInt8) -> (text: [UInt8], tag: [UInt8]) {
        var iv = [UInt8](repeating: sequence, count: 12), tag = [UInt8](repeating: 0, count: 16), input = Array("payload".utf8)
        var out = [UInt8](repeating: 0, count: 32), length: Int32 = 0
        #expect(PltEncryptMessage(sender, ALGORITHM_AES_GCM, 0, &key, 16, &iv, 12, &tag, 16, &input, 7, &out, &length))
        return (Array(out.prefix(Int(length))), tag)
    }
    func open(_ sequence: UInt8, _ message: (text: [UInt8], tag: [UInt8])) -> String? {
        var iv = [UInt8](repeating: sequence, count: 12), tag = message.tag, input = message.text
        var out = [UInt8](repeating: 0, count: 32), length: Int32 = 0
        guard PltDecryptMessage(receiver, ALGORITHM_AES_GCM, 0, 0, UInt32(sequence), &key, 16, &iv, 12, &tag, 16, &input, Int32(input.count), &out, &length) else { return nil }
        return String(decoding: out.prefix(Int(length)), as: UTF8.self)
    }
    let one = seal(1), two = seal(2), nine = seal(9)
    #expect(open(1, one) == "payload")
    #expect(open(9, nine) == "payload")
    #expect(open(2, two) == "payload", "late but new")
    #expect(open(2, two) == nil && open(9, nine) == nil && open(1, one) == nil, "replayed")
    var forged = seal(10); forged.text[0] ^= 1
    #expect(open(10, forged) == nil)
    #expect(open(10, seal(10)) == "payload", "a forgery must not use up its number")

    // Sound uses CBC, finished and restarted for every packet.
    let flags = CIPHER_FLAG_RESET_IV | CIPHER_FLAG_FINISH
    let cbcOut = try #require(PltCreateCryptoContext(0)), cbcIn = try #require(PltCreateCryptoContext(0))
    defer { PltDestroyCryptoContext(cbcOut); PltDestroyCryptoContext(cbcIn) }
    for text in ["first packet, longer than a block", "second"] {
        var iv = [UInt8](repeating: 3, count: 16), input = Array(text.utf8), sealed = [UInt8](repeating: 0, count: 64), plain = sealed
        var length: Int32 = 0, back: Int32 = 0
        #expect(PltEncryptMessage(cbcOut, ALGORITHM_AES_CBC, flags, &key, 16, &iv, 16, nil, 0, &input, Int32(input.count), &sealed, &length))
        #expect(PltDecryptMessage(cbcIn, ALGORITHM_AES_CBC, flags, 0, 0, &key, 16, &iv, 16, nil, 0, &sealed, length, &plain, &back))
        #expect(String(decoding: plain.prefix(Int(back)), as: UTF8.self) == text)
    }
}

@Test func readsHostReplies() throws {
    let info = HostInfo(try Reply(Data(#"<?xml version="1.0"?><root status_code="200"><hostname>workstation</hostname><HttpsPort>47984</HttpsPort><ServerCodecModeSupport>2032385</ServerCodecModeSupport><PairStatus>0</PairStatus><currentgame>0</currentgame></root>"#.utf8)).checked())
    #expect(info.name == "workstation" && info.encodes444 && info.encodesHEVC && !info.paired && !info.busy)
    let apps = try Reply(Data(#"<root status_code="200"><App><AppTitle>Desktop</AppTitle><ID>42</ID></App><App><ID>7</ID></App></root>"#.utf8))
    #expect(apps.apps.map(\.id) == ["42", "7"] && apps.apps[0].name == "Desktop")
    #expect(throws: LinkError.refused(401, "Not paired")) { try Reply(Data(#"<root status_code="401" status_message="Not paired"/>"#.utf8)).checked() }
    #expect(try HTTP.body(of: Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n".utf8)) == Data("abcde".utf8))
}

@Test func recognizesRoutes() {
    #expect(Route(address: "100.101.102.103") == .tailscale && Route(address: "fd7a:115c:a1e0::1") == .tailscale)
    #expect(Route(address: "100.128.0.1") == .internet && Route(address: "8.8.8.8") == .internet)
    #expect(Route(address: "192.168.1.5") == .local && Route(address: "172.20.0.1") == .local && Route(address: "fe80::1%en0") == .local)
    for route in [Route.local, .internet, .tailscale] {
        #expect(route.encryption == UInt32.max)
    }
    // Packets must fit Tailscale's 1280 with IP, UDP and RTP headers added, and divide by 16.
    #expect(Route.tailscale.packetSize + 28 + 16 <= 1280 && Route.tailscale.packetSize % 16 == 0)
}

@Test func suggestsSensibleBitrates() {
    func rate(_ w: Int, _ h: Int, _ fps: Int, _ sharp: Bool) -> Int { StreamSettings.suggestedMegabits(width: w, height: h, fps: fps, sharpText: sharp) }
    #expect(rate(3840, 2160, 60, false) == 65)
    #expect(rate(1920, 1080, 60, false) < rate(3840, 2160, 60, false))
    #expect(rate(3840, 2160, 60, true) > rate(3840, 2160, 60, false))
    #expect(rate(7680, 4320, 120, true) <= 300)
}

@Test func mapsPlacesInACroppedWindow() {
    let placement = Placement(region: Region(x: 1000, y: 2160, width: 1600, height: 900), viewWidth: 800, viewHeight: 600)
    #expect(placement.scale == 0.5)
    #expect(placement.picture == Region(x: 0, y: 75, width: 800, height: 450))
    #expect(placement.video(Point(400, 300)) == Point(1800, 2610))
    #expect(placement.video(Point(-50, 0)) == Point(1000, 2160), "stays inside its own window")
    #expect(placement.video(Point(900, 700)) == Point(2599, 3059))
}

@Test func zoomsAroundTheFingers() {
    let desktop = Region(x: 0, y: 0, width: 2000, height: 1000)
    var view = Viewport()
    func shown(_ least: Double = 1) -> Region { view.visible(desktop, viewWidth: 1000, viewHeight: 500, least: least) }
    func under(_ point: Point) -> Point { Placement(region: shown(), viewWidth: 1000, viewHeight: 500).video(point) }
    #expect(shown() == desktop)

    let fingers = Point(250, 125), held = under(fingers)
    view.pinch(by: 2, from: fingers, to: fingers, in: desktop, viewWidth: 1000, viewHeight: 500)
    #expect(shown() == Region(x: 250, y: 125, width: 1000, height: 500))
    #expect(under(fingers) == held, "what's between the fingers stays there")
    view.pinch(by: 1, from: fingers, to: Point(150, 125), in: desktop, viewWidth: 1000, viewHeight: 500)
    #expect(shown().x == 350, "two fingers also move it")
    view.pinch(by: 1, from: Point(900, 0), to: Point(-5000, 0), in: desktop, viewWidth: 1000, viewHeight: 500)
    #expect(shown().x == 1000, "stops at the edge")
    view.reveal(Point(1500, 300), in: desktop, viewWidth: 1000, viewHeight: 500)
    #expect(shown().x == 1000, "already in view, so nothing moves")
    view.reveal(Point(100, 300), in: desktop, viewWidth: 1000, viewHeight: 500)
    #expect(shown().x == 0)
    view.pinch(by: 0.01, from: fingers, to: fingers, in: desktop, viewWidth: 1000, viewHeight: 500)
    #expect(shown() == desktop, "never smaller than the whole")

    // With the keyboard up, a tall desktop keeps its width and shows the part being used.
    let tall = Region(x: 0, y: 0, width: 1000, height: 1500)
    let least = Viewport.filling(tall, viewWidth: 500, viewHeight: 300)
    view.reset()
    view.reveal(Point(500, 1400), in: tall, viewWidth: 500, viewHeight: 300, least: least)
    let part = view.visible(tall, viewWidth: 500, viewHeight: 300, least: least)
    #expect(part.width == 1000 && part.height == 600 && part.y == 860)
}

@Test func fitsTheScreenItsOn() {
    // iPhone Duo closed, open, and half folded.
    #expect(ScreenSize.fitting(width: 466, height: 678, pixelsPerPoint: 3) == ScreenSize(1396, 2032, 2))
    #expect(ScreenSize.fitting(width: 951, height: 669, pixelsPerPoint: 3) == ScreenSize(2852, 2004, 2))
    #expect(ScreenSize.fitting(width: 951, height: 300, pixelsPerPoint: 3) == ScreenSize(2852, 900, 2))
    let sliver = ScreenSize.fitting(width: 600, height: 40, pixelsPerPoint: 3)
    #expect(sliver.height >= 480 && sliver.width % 4 == 0 && sliver.width <= 4096)
    for size in [ScreenSize(3840, 2160, 2), ScreenSize(5120, 2880, 2), ScreenSize(1396, 2032, 2), ScreenSize(2004, 2852, 2)] {
        #expect(size.room > 0 && size.room % 4 == 0 && size.height + size.room <= 4096)
    }
}

@Test func pinchesClickScrollDragAndRightClick() {
    var pinch = PinchPointer()
    let home = Point(100, 100)
    #expect(pinch.began(home, at: 0) == [.move(home)])
    #expect(pinch.moved(Point(104, 100), at: 0.05).isEmpty, "a small wobble is still a click")
    #expect(pinch.ended(at: 0.1) == [.button(.left, down: true), .button(.left, down: false)])
    #expect(pinch.began(Point(115, 95), at: 0.3) == [.move(home)], "the second half of a double click lands on the first")
    _ = pinch.ended(at: 0.35)

    _ = pinch.began(home, at: 2)
    #expect(pinch.moved(Point(100, 140), at: 2.1) == [.scroll(dx: 0, dy: 40)])
    #expect(pinch.moved(Point(100, 150), at: 2.6) == [.scroll(dx: 0, dy: 10)], "a scroll stays a scroll")
    #expect(pinch.ended(at: 2.7).isEmpty)

    _ = pinch.began(home, at: 4)
    #expect(pinch.moved(Point(150, 100), at: 4.5) == [.button(.left, down: true), .move(Point(150, 100))])
    #expect(pinch.cancelled() == [.button(.left, down: false)])

    _ = pinch.began(home, at: 6)
    #expect(pinch.ended(at: 6.5) == [.button(.right, down: true), .button(.right, down: false)])
}

@Test func mapsKeys() {
    #expect(Key.virtual(usage: 0x04) == 0x41 && Key.virtual(usage: 0x27) == 0x30 && Key.virtual(usage: 0x3A) == 0x70 && Key.virtual(usage: 0xE3) == 0x5B)
    #expect(Key.stroke(for: "a")! == (0x41, false) && Key.stroke(for: "A")! == (0x41, true))
    #expect(Key.stroke(for: "@")! == (0x32, true) && Key.stroke(for: ")")! == (0x30, true) && Key.stroke(for: "?")! == (0xBF, true) && Key.stroke(for: "'")! == (0xDE, false))
    #expect(Key.stroke(for: "é") == nil)
    #expect(Modifiers([.super, .shift]).keys == [0x5B, 0xA0])
}

/// Sunshine sends its answer and closes at once, so the end of the connection can arrive with the last bytes.
@Test(.timeLimit(.minutes(1))) func readsAnAnswerThatEndsWithTheConnection() async throws {
    let listener = try NWListener(using: .tcp, on: .any)
    listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
            connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        }
    }
    let port: UInt16 = await withCheckedContinuation { ready in
        listener.stateUpdateHandler = { if case .ready = $0 { ready.resume(returning: listener.port!.rawValue) } }
        listener.start(queue: .global())
    }
    defer { listener.cancel() }
    let body = try await HTTP.get("127.0.0.1", port: port, path: "/x", query: [])
    #expect(String(decoding: body, as: UTF8.self) == "hello")

    let connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
    try await connection.open()
    try await connection.sendAll(Data("GET".utf8))
    while try await connection.receiveSome() != nil {}
    // Whichever way the end arrived, asking again must still mean "finished".
    #expect(try await connection.receiveSome() == nil)
    connection.cancel()
}

@Test func freeHourSurvivesReconnects() {
    let start = ContinuousClock.now
    var limit = SessionLimit()
    #expect(limit.remaining(at: start, unlimited: false, sample: false) == nil)
    limit.started(at: start)
    limit.started(at: start + .seconds(3500))
    #expect(limit.remaining(at: start + .seconds(3599), unlimited: false, sample: false) == .seconds(1))
    let later = start + .seconds(3601)
    #expect(limit.remaining(at: later, unlimited: false, sample: false) == .zero)
    #expect(limit.remaining(at: later, unlimited: true, sample: false) == nil)
    #expect(limit.remaining(at: later, unlimited: false, sample: true) == nil)
}
