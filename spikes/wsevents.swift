// S13 — which WindowServer notifications reach an ordinary connection, for
// another app's windows, and how much sooner than Accessibility.
//
//   swiftc -O spikes/wsevents.swift -o /tmp/wsevents -F /System/Library/PrivateFrameworks -framework SkyLight
//   /tmp/wsevents
//
// The parent listens; a child process makes one invisible window and creates,
// moves, resizes, hides, shows and closes it, printing the time of each step.
// Both clocks are mach uptime, so the difference is the delivery delay.
import AppKit

@_silgen_name("SLSMainConnectionID") func SLSMainConnectionID() -> Int32
typealias Proc = @convention(c) (UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?, Int32) -> Void
@_silgen_name("SLSRegisterConnectionNotifyProc") func Register(_ c: Int32, _ p: Proc, _ e: UInt32, _ x: UnsafeMutableRawPointer?) -> Int32
@_silgen_name("SLSRequestNotificationsForWindows") func Request(_ c: Int32, _ w: UnsafePointer<UInt32>, _ n: Int32) -> Int32

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
setvbuf(stdout, nil, _IOLBF, 0)

if CommandLine.arguments.contains("child") {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    var w: NSWindow!
    let settled = CommandLine.arguments.contains("big") ? 300.0 : 80.0
    let steps: [(String, () -> Void)] = [
        ("create", {
            w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: settled, height: settled), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.alphaValue = 0
            w.ignoresMouseEvents = true
            w.orderFrontRegardless()
        }),
        ("move", { w.setFrameOrigin(NSPoint(x: 260, y: 240)) }),
        ("resize", { w.setContentSize(NSSize(width: settled + 12, height: settled + 9)) }),
        ("orderOut", { w.orderOut(nil) }),
        ("orderIn", { w.orderFrontRegardless() }),
        ("close", { w.close(); w = nil }),
        ("exit", { exit(0) }),
    ]
    for (i, s) in steps.enumerated() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 + 0.5 * Double(i)) {
            print("STEP \(s.0) \(now()) wid=\(w?.windowNumber ?? 0)")
            s.1()
            if s.0 == "create" { print("WID \(w.windowNumber)") }
        }
    }
    app.run()
}

let cid = SLSMainConnectionID()
nonisolated(unsafe) var childWid: UInt32 = 0
let proc: Proc = { type, data, len, _, _ in
    let bytes = data.map { Data(bytes: $0, count: min(len, 24)) } ?? Data()
    let u32 = { (o: Int) -> UInt32 in o + 4 <= bytes.count ? bytes.subdata(in: o..<o+4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } : 0 }
    let wid = (type == 1325 || type == 1326) ? u32(8) : u32(0)
    let sid = (type == 1325 || type == 1326) ? " sid=\(u32(0))" : ""
    print("EVENT \(type) \(now()) len=\(len) wid=\(wid)\(sid) main=\(Thread.isMainThread)")
}
for e: UInt32 in [804, 806, 807, 808, 815, 816, 1325, 1326] {
    let rc = Register(cid, proc, e, nil)
    if rc != 0 { print("register \(e) -> \(rc)") }
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let p = Process()
p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
p.arguments = ["child"] + CommandLine.arguments.dropFirst()
let pipe = Pipe()
p.standardOutput = pipe
var buf = ""
pipe.fileHandleForReading.readabilityHandler = { h in
    let s = String(decoding: h.availableData, as: UTF8.self)
    guard !s.isEmpty else { return }
    for line in s.split(separator: "\n") {
        print(line)
        if line.hasPrefix("WID "), let wid = UInt32(line.dropFirst(4)), !CommandLine.arguments.contains("norequest") {
            DispatchQueue.main.async { var w = wid; print("REQUEST rc=\(Request(cid, &w, 1))") }
        }
    }
}
p.terminationHandler = { _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) } }
try! p.run()
app.run()
