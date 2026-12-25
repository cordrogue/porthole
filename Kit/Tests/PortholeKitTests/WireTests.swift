import Foundation
import Testing
@testable import PortholeKit

/// Both sides read the same files in Linux/testdata, so neither can drift from the other.
private func shared(_ name: String) throws -> [Data] {
    let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../Linux/testdata/\(name)")
    return try Data(contentsOf: file).split(separator: UInt8(ascii: "\n")).map { Data($0) }
}

@Test func commandsMatchTheSharedFile() throws {
    let commands: [HelperCommand] = [
        .screen(ScreenRequest(width: 3840, height: 2160, room: 1440, fps: 60, scale: 2, takeOver: true)),
        .text("héllo/🌍"), .popOut(window: "0x55d0", width: 1600, height: 900), .resize(window: "0x55d0", width: 1601, height: 901),
        .popIn(window: "0x55d0"), .focus(window: "0x55d0"), .close(window: "0x55d0"), .microphone(true), .log("[vision] hello"),
    ]
    let lines = try shared("commands.jsonl")
    #expect(lines.count == commands.count)
    for (command, line) in zip(commands, lines) {
        var bytes = HelperWire.encode(command)
        let message = try #require(try HelperWire.next(&bytes))
        #expect(message.kind == HelperWire.json)
        #expect(String(decoding: message.body, as: UTF8.self) == String(decoding: line, as: UTF8.self))
        #expect(bytes.isEmpty)
    }
}

@Test func eventsMatchTheSharedFile() throws {
    let events = try shared("events.jsonl").map { try HelperWire.decode($0) }
    let window = RemoteWindow(id: "0x55d0", title: "~/code", app: "Alacritty", region: Region(x: 0, y: 2160, width: 1600, height: 900), out: true, focused: false)
    #expect(events == [
        .ready(width: 3840, height: 3600),
        .scene(RemoteScene(desktop: Region(x: 0, y: 0, width: 3840, height: 2160), width: 3840, height: 3600, windows: [window])),
        .problem("No room left for another window."),
        .moved,
    ])
    #expect(try HelperWire.decode(Data(#"{"op":"from-the-future"}"#.utf8)) == nil)
}

@Test func messagesSurviveBeingSplitAnywhere() throws {
    let whole = HelperWire.encode(.text("one")) + HelperWire.encode(sound: Data([1, 2, 3]))
    var buffer = Data(), kinds: [UInt8] = []
    for byte in whole {
        buffer.append(byte)
        while let message = try HelperWire.next(&buffer) { kinds.append(message.kind) }
    }
    #expect(kinds == [HelperWire.json, HelperWire.sound])
    var bad = Data([0xFF, 0, 0, 0, 0, 0])
    #expect(throws: LinkError.self) { try HelperWire.next(&bad) }
}
