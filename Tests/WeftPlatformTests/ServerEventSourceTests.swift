import Testing
@testable import WeftPlatform

private func bytes(_ body: (inout [UInt8]) -> Void) -> [UInt8] { var b: [UInt8] = []; body(&b); return b }
private func append<T: FixedWidthInteger>(_ v: T, to b: inout [UInt8]) { withUnsafeBytes(of: v.littleEndian) { b += $0 } }

@Test func payloadsDecodeAsRecordedOnThisMacOS() {
    let space = bytes { append(UInt64(7), to: &$0); append(UInt32(40689), to: &$0) }
    let window = bytes { append(UInt32(40689), to: &$0) }
    space.withUnsafeBytes { #expect(ServerEventSource.decode(type: 1325, bytes: $0) == .joined(40689, desktop: 7)) }
    space.withUnsafeBytes { #expect(ServerEventSource.decode(type: 1326, bytes: $0) == .left(40689, desktop: 7)) }
    window.withUnsafeBytes { #expect(ServerEventSource.decode(type: 815, bytes: $0) == .orderedIn(40689)) }
    window.withUnsafeBytes { #expect(ServerEventSource.decode(type: 816, bytes: $0) == .orderedOut(40689)) }
    window.withUnsafeBytes { #expect(ServerEventSource.decode(type: 806, bytes: $0) == .moved(40689)) }
}

@Test func aShortOrUnknownPayloadIsIgnored() {
    let window = bytes { append(UInt32(40689), to: &$0) }
    window.withUnsafeBytes { #expect(ServerEventSource.decode(type: 1325, bytes: $0) == nil) }
    window.withUnsafeBytes { #expect(ServerEventSource.decode(type: 999, bytes: $0) == nil) }
    [UInt8]().withUnsafeBytes { #expect(ServerEventSource.decode(type: 815, bytes: $0) == nil) }
}
