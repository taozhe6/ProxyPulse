import Testing
@testable import ProxyPulseCore

@Suite("Refresh generation gate")
struct RefreshGenerationTests {
    @Test("late values from an older generation are rejected")
    func staleGeneration() async {
        let gate = RefreshGenerationGate()
        let old = await gate.begin()
        let current = await gate.begin()

        #expect(await gate.accept("old", for: old) == nil)
        #expect(await gate.accept("current", for: current) == "current")

        await gate.invalidate()
        #expect(await gate.accept("current", for: current) == nil)
    }
}
