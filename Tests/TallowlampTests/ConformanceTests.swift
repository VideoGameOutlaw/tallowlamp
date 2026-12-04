import Testing
@testable import Tallowlamp

/// Every conformance program must print exactly what the reference Lua 5.4.7 printed (checked in as .expected),
/// both normally and with a full garbage collection at every allocation safe point.
@Suite struct ConformanceTests {
    @Test func suiteIsPresent() { #expect(conformanceNames().count >= 10) }

    @Test(arguments: conformanceNames())
    func matchesReference(_ name: String) {
        let expected = readRepoFile("conformance/\(name).expected")
        for stress in [false, true] {
            let r = runConformance(name, stress: stress)
            #expect(r.error == nil, "\(name) stress=\(stress)")
            #expect(r.out == expected, "\(name) stress=\(stress)")
        }
    }
}
