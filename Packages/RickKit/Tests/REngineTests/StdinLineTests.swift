import Darwin
import Foundation
import Testing
@testable import RCLI

/// A pipe whose write end is fed from another thread, so a payload bigger than the pipe buffer cannot block the test.
private func pipe(feeding data: Data, close: Bool = true) -> Int32 {
    signal(SIGPIPE, SIG_IGN)
    var fds: [Int32] = [0, 0]
    #expect(Darwin.pipe(&fds) == 0)
    let (reader, writer) = (fds[0], fds[1])
    Thread.detachNewThread {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(writer, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
        if close { Darwin.close(writer) }
    }
    return reader
}

@Test func linesComeBackOneAtATimeAndAnUnfinishedLastLineStillCounts() async {
    let fd = pipe(feeding: Data("one\ntwo\n\nlast".utf8))
    defer { close(fd) }
    var seen: [CLIEnvironment.StdinLine] = []
    for _ in 0..<5 { seen.append(await CLIEnvironment.stdinLine(fd: fd)) }
    #expect(seen == [.line("one"), .line("two"), .line(""), .line("last"), .end])
}

@Test func aLineAtTheLimitPassesAndOneByteOverStops() async {
    let fd = pipe(feeding: Data("12345678\n123456789\nafter\n".utf8))
    defer { close(fd) }
    #expect(await CLIEnvironment.stdinLine(fd: fd, limit: 8) == .line("12345678"))
    #expect(await CLIEnvironment.stdinLine(fd: fd, limit: 8) == .tooLong)
}

@Test func aRunawayLineWithNoNewlineStopsAtTheLimitInsteadOfFillingMemory() async {
    let limit = 256 << 10
    let fd = pipe(feeding: Data(repeating: UInt8(ascii: "x"), count: limit * 8), close: false)
    defer { close(fd) }
    #expect(await CLIEnvironment.stdinLine(fd: fd, limit: limit) == .tooLong)
}

@Test func multibyteTextIsCountedInBytesNotCharacters() async {
    let fd = pipe(feeding: Data("ééé\n".utf8))
    defer { close(fd) }
    #expect(await CLIEnvironment.stdinLine(fd: fd, limit: 5) == .tooLong)
}

@Test func aCancelledReadReturnsEndWithoutInput() async {
    let fd = pipe(feeding: Data(), close: false)
    defer { close(fd) }
    let reading = Task { await CLIEnvironment.stdinLine(fd: fd) }
    try? await Task.sleep(for: .milliseconds(100))
    reading.cancel()
    #expect(await reading.value == .end)
}

@Test func manyShortLinesInOneBlockAreAllReturnedInOrder() async {
    let fd = pipe(feeding: Data((1...500).map { "\($0)\n" }.joined().utf8))
    defer { close(fd) }
    for expected in 1...500 { #expect(await CLIEnvironment.stdinLine(fd: fd) == .line("\(expected)")) }
    #expect(await CLIEnvironment.stdinLine(fd: fd) == .end)
}
