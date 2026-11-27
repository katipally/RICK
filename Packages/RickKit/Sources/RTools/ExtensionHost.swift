import Darwin
import Foundation
import os
import RChat

/// `rick nm-host`: what the browser starts for native messaging. It speaks the browser's stdio framing (a 4-byte native-endian length, then UTF-8 JSON)
/// and relays each message as a line to the running Rick over the bridge socket.
public enum ExtensionHost {
    /// Chrome closes the host for a message over 1 MiB, so Rick never sends one.
    public static let maxToBrowser = 1 << 20
    /// Chrome allows 64 MiB from the extension; a page snapshot is capped far below that, so a bigger message is refused, not read.
    public static let maxFromBrowser = 8 << 20
    public static let hostName = "com.katipally.rick.browser"

    public static func run(directory: URL, input: Int32 = 0, output: Int32 = 1) -> Int32 {
        guard let token = try? String(contentsOf: directory.appendingPathComponent(ExtensionBridge.tokenName), encoding: .utf8),
              let socket = try? UnixSocket.connect(directory.appendingPathComponent(ExtensionBridge.socketName).path) else {
            FileHandle.standardError.write(Data("Rick is not running.\n".utf8))
            return 1
        }
        guard let hello = try? JSONEncoder().encode(["token": token, "app": parentProgram()]), UnixSocket.write(socket, hello + [0x0A]) else { return 1 }
        return relay(input: input, output: output, socket: socket)
    }

    /// The program that started this host. Arc and Vivaldi tell an extension they are Chrome or Chromium, so the app is the only honest name for the browser.
    private static func parentProgram() -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = Int(proc_pidpath(getppid(), &buffer, UInt32(buffer.count)))
        return String(decoding: buffer.prefix(max(length, 0)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Returns 0 when the browser closes the pipe, 1 when Rick closes the socket, 2 when the browser sends a frame over `maxFromBrowser`.
    static func relay(input: Int32, output: Int32, socket: Int32) -> Int32 {
        let done = DispatchSemaphore(value: 0)
        let code = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        Thread.detachNewThread {
            UnixSocket.lines(socket, limit: ExtensionBridge.maxLine) { line in
                guard line.count <= maxToBrowser else { return true }
                return writeAll(output, frame(line))
            }
            code.withLock { $0 = $0 ?? 1 }
            done.signal()
        }
        Thread.detachNewThread {
            let result: Int32
            loop: while true {
                switch readFrame(input) {
                case .message(let body): if !body.contains(0x0A), !UnixSocket.write(socket, body + [0x0A]) { result = 1; break loop }
                case .closed: result = 0; break loop
                case .tooLarge: result = 2; break loop
                }
            }
            code.withLock { $0 = $0 ?? result }
            done.signal()
        }
        done.wait()
        shutdown(socket, SHUT_RDWR)
        return code.withLock { $0 } ?? 1
    }

    enum Frame: Equatable { case message(Data), closed, tooLarge }

    static func frame(_ body: Data) -> Data {
        var length = UInt32(body.count)
        return Data(bytes: &length, count: 4) + body
    }

    static func readFrame(_ fd: Int32) -> Frame {
        guard let header = readExactly(fd, 4) else { return .closed }
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        guard length <= maxFromBrowser else { return .tooLarge }
        guard length > 0 else { return .message(Data()) }
        return readExactly(fd, Int(length)).map(Frame.message) ?? .closed
    }

    private static func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data(count: count), got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n <= 0 { if n < 0, errno == EINTR { continue }; return nil }
            got += n
        }
        return data
    }

    /// The browser's stdout is a pipe, which `send` rejects.
    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, data.count - sent) }
            if n < 0 { if errno == EINTR { continue }; return false }
            sent += n
        }
        return true
    }
}
