import Foundation
import os
import Testing
@testable import Quick_Access_for_Pass

@Suite("Legacy SSH daemon cleanup")
struct LegacySSHDaemonCleanupTests {
    private final class Fixture {
        let suiteName = "test-legacy-ssh-daemon-\(UUID().uuidString)"
        let stops = OSAllocatedUnfairLock(initialState: 0)
        let defaults: UserDefaults

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suiteName))
        }

        func run() async {
            await LegacySSHDaemonCleanup.runOnce(defaults: defaults) { [stops] in
                stops.withLock { $0 += 1 }
            }
        }

        var stopCount: Int { stops.withLock { $0 } }

        deinit { UserDefaults().removePersistentDomain(forName: suiteName) }
    }

    @Test("stops the daemon once when SSH is enabled with the managed upstream path",
          arguments: [nil, "", "~/.ssh/proton-pass-agent.sock"])
    func stopsManagedDaemon(upstreamPath: String?) async throws {
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: DefaultsKey.sshProxyEnabled)
        if let upstreamPath {
            fixture.defaults.set(upstreamPath, forKey: LegacySSHDaemonCleanup.legacyUpstreamSocketPathKey)
        }

        await fixture.run()

        #expect(fixture.stopCount == 1)
        #expect(fixture.defaults.bool(forKey: LegacySSHDaemonCleanup.doneKey))
        #expect(fixture.defaults.object(forKey: LegacySSHDaemonCleanup.legacyUpstreamSocketPathKey) == nil)
    }

    @Test("does not stop the daemon when SSH is disabled")
    func skipsWhenDisabled() async throws {
        let fixture = try Fixture()
        fixture.defaults.set(false, forKey: DefaultsKey.sshProxyEnabled)

        await fixture.run()

        #expect(fixture.stopCount == 0)
        #expect(fixture.defaults.bool(forKey: LegacySSHDaemonCleanup.doneKey))
    }

    @Test("does not stop a daemon on a custom upstream path, but removes the preference")
    func skipsCustomUpstreamPath() async throws {
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: DefaultsKey.sshProxyEnabled)
        fixture.defaults.set("/tmp/other-agent.sock", forKey: LegacySSHDaemonCleanup.legacyUpstreamSocketPathKey)

        await fixture.run()

        #expect(fixture.stopCount == 0)
        #expect(fixture.defaults.bool(forKey: LegacySSHDaemonCleanup.doneKey))
        #expect(fixture.defaults.object(forKey: LegacySSHDaemonCleanup.legacyUpstreamSocketPathKey) == nil)
    }

    @Test("does not run again on a later launch")
    func runsOnlyOnce() async throws {
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: DefaultsKey.sshProxyEnabled)

        await fixture.run()
        await fixture.run()

        #expect(fixture.stopCount == 1)
    }

    @Test("does not stop when an earlier launch already finished the cleanup")
    func skipsWhenAlreadyDone() async throws {
        let fixture = try Fixture()
        fixture.defaults.set(true, forKey: DefaultsKey.sshProxyEnabled)
        fixture.defaults.set(true, forKey: LegacySSHDaemonCleanup.doneKey)

        await fixture.run()

        #expect(fixture.stopCount == 0)
    }
}
