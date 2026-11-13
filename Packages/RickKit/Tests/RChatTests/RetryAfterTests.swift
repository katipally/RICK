import Foundation
import Testing
@testable import RChat

private func reply(retryAfter: String?) -> HTTPURLResponse {
    HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 429, httpVersion: nil, headerFields: retryAfter.map { ["Retry-After": $0] })!
}

@Test func retryAfterReadsSecondsFractionsAndClampsNegatives() {
    #expect(HTTPFailure.retryAfter(in: reply(retryAfter: "7")) == .seconds(7))
    #expect(HTTPFailure.retryAfter(in: reply(retryAfter: " 1.5 ")) == .seconds(1.5))
    #expect(HTTPFailure.retryAfter(in: reply(retryAfter: "-3")) == .zero)
}

@Test func retryAfterReadsHTTPDatesAndIgnoresJunk() {
    let future = Date.now.addingTimeInterval(30).formatted(.http)
    let wait = HTTPFailure.retryAfter(in: reply(retryAfter: future))
    #expect(wait != nil && wait! > .seconds(20) && wait! <= .seconds(30))
    #expect(HTTPFailure.retryAfter(in: reply(retryAfter: "soon")) == nil)
    #expect(HTTPFailure.retryAfter(in: reply(retryAfter: nil)) == nil)
    #expect(HTTPFailure.retryAfter(in: nil) == nil)
}
