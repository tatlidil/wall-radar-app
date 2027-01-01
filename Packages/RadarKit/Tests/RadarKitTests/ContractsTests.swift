import Testing
import Foundation
@testable import RadarKit

@Test func evidenceClampsAndRoundTrips() throws {
    let e = Evidence(kind: .radio, time: 1, motion: 3, confidence: -1, detail: "x")
    #expect(e.motion == 1 && e.confidence == 0)
    #expect(try JSONDecoder().decode(Evidence.self, from: JSONEncoder().encode(e)) == e)
}
