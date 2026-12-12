import RackCore
import Testing

@Suite("CmdRackCLI Bootstrap")
struct CmdRackCLIBootstrapTests {
    @Test("Shared RackCore version is accessible to CLI tests")
    func sharedVersion() {
        #expect(RackCoreInfo.version == "0.1.0")
    }
}
