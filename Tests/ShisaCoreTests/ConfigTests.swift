import Foundation
import Testing
@testable import ShisaCore

@Suite struct ConfigTests {
    @Test func emptyObjectGivesDefaults() throws {
        let config = try Config.decode(Data("{}".utf8))
        #expect(config == Config())
        #expect(config.gateMode == .hold)
        #expect(config.windowSeconds == 60)
        #expect(config.holdSeconds == 15)
        #expect(config.openQueueSeconds == 60)
        #expect(config.denyCooloffSeconds == 30)
        #expect(config.maxApproveSeconds == 28_800)
        #expect(config.maxLeaseSeconds == 28_800)
        #expect(config.linkCheckSeconds == 30)
    }

    @Test func readsValuesAndIgnoresUnknownKeys() throws {
        let json = #"{"gate_mode":"retry","window_seconds":120,"hold_seconds":10,"open_queue_seconds":25,"deny_cooloff_seconds":5,"max_approve_seconds":3600,"max_lease_seconds":7200,"future":{"x":1}}"#
        let config = try Config.decode(Data(json.utf8))
        #expect(config == Config(gateMode: .retry, windowSeconds: 120, holdSeconds: 10, openQueueSeconds: 25, denyCooloffSeconds: 5,
                                 maxApproveSeconds: 3600, maxLeaseSeconds: 7200))
    }

    @Test func clampsToHardLimits() throws {
        let high = try Config.decode(Data(#"{"window_seconds":5000,"deny_cooloff_seconds":901,"max_approve_seconds":999999,"max_lease_seconds":100000,"link_check_seconds":99999,"hold_seconds":60,"open_queue_seconds":121}"#.utf8))
        #expect(high.denyCooloffSeconds == 900)
        var changed = Config()
        changed.denyCooloffSeconds = Int.max
        #expect(changed.denyCooloffSeconds == 900)
        #expect(high.holdSeconds == 30)
        #expect(high.openQueueSeconds == 120)
        #expect(high.linkCheckSeconds == 3600)
        #expect(high.windowSeconds == 900)
        #expect(high.maxApproveSeconds == 86_400)
        #expect(high.maxLeaseSeconds == 86_400)

        let low = try Config.decode(Data(#"{"window_seconds":0,"hold_seconds":-3,"open_queue_seconds":0,"deny_cooloff_seconds":0,"max_approve_seconds":-1,"max_lease_seconds":0}"#.utf8))
        #expect(low.windowSeconds == 1)
        #expect(low.holdSeconds == 1)
        #expect(low.openQueueSeconds == 1)
        #expect(low.denyCooloffSeconds == 1)
        #expect(low.maxApproveSeconds == 1)
        #expect(low.maxLeaseSeconds == 1)
    }

    @Test func rejectsUnknownGateMode() {
        #expect(throws: (any Error).self) { try Config.decode(Data(#"{"gate_mode":"maybe"}"#.utf8)) }
    }

    @Test func missingFileGivesDefaultsAndSaveRoundTrips() throws {
        let home = try TempHome()
        #expect(try Config.load(from: home.paths.configFile) == Config())
        let config = Config(gateMode: .retry, windowSeconds: 300, openQueueSeconds: 45)
        try config.save(to: home.paths.configFile)
        #expect(try Config.load(from: home.paths.configFile) == config)
        #expect(try posixMode(home.paths.configFile) == 0o600)
        #expect(try posixMode(home.paths.supportDirectory) == 0o700)
        let text = try String(contentsOf: home.paths.configFile, encoding: .utf8)
        #expect(text.contains("\"gate_mode\" : \"retry\""))
    }
}
