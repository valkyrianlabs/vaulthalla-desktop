import Testing
import VHHome

@Suite struct ServerReturnsTests {
    private func count(_ looks: [Bool?]) -> Int {
        var returns = ServerReturns()
        for look in looks { returns.look(isHere: look) }
        return returns.count
    }

    /// Worth: the gate celebrating every page that opens, or every answer.
    @Test func onlyAReturnCounts() {
        #expect(count([true]) == 0)
        #expect(count([nil, true, true, nil, true]) == 0)
        #expect(count([false]) == 0)
        #expect(count([true, false, nil, nil, true]) == 1)
        #expect(count([false, true]) == 1)
        #expect(count([true, false, true, true, false, true]) == 2)
    }
}
