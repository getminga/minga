import MingaRustCore
import Testing

@Suite("MingaRustCore linkage")
struct MingaRustCoreLinkageTests {
    @Test("links libminga_macos_core and creates a session")
    func sessionSmoke() {
        var session = MingaCoreSession()
        #expect(session.revision == 0)
        #expect(session.quitBegin(waitingForFirstFrame: false).requestToSend == 1)
    }
}
