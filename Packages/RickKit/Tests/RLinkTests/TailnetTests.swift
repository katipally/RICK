import Foundation
import Testing
@testable import RLink

@Test func tailnetRangeIsTheSharedAddressSpaceAndTheTailscaleULA() {
    #expect(Tailnet.contains([100, 64, 0, 1]) && Tailnet.contains([100, 127, 255, 254]) && Tailnet.contains([100, 100, 1, 2]))
    #expect(!Tailnet.contains([100, 63, 255, 255]) && !Tailnet.contains([100, 128, 0, 0]) && !Tailnet.contains([10, 0, 0, 1]) && !Tailnet.contains([192, 168, 1, 5]))
    let ula: [UInt8] = [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0] + [UInt8](repeating: 0, count: 9) + [1]
    #expect(Tailnet.contains(ula))
    #expect(!Tailnet.contains([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE1] + [UInt8](repeating: 0, count: 10)) && !Tailnet.contains([]) && !Tailnet.contains([100, 64, 0]))
}
