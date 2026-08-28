import Foundation
import Testing
@testable import Ghostty

@Suite
struct PersistedScrollbackRootResolverTests {
    private let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    private let group = URL(fileURLWithPath: "/Users/tester/Library/Group Containers/snapshots", isDirectory: true)
    private let groupIdentifier = "H93YRR23HH.com.mitchellh.ghostty.snapshots"

    @Test func explicitXDGPrecedesAppGroup() {
        var groupRequested = false
        let result = Ghostty.PersistedScrollbackRoot.resolve(
            environment: ["XDG_STATE_HOME": "/tmp/xdg-state"],
            homeDirectory: home,
            appGroupIdentifier: groupIdentifier,
            groupContainer: { _ in
                groupRequested = true
                return group
            },
            operatingSystemVersion: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        )

        #expect(result.source == .explicitXDG)
        #expect(result.url.path == "/tmp/xdg-state/ghostty/session")
        #expect(result.runtimeURL?.path == result.url.path)
        #expect(!groupRequested)
        #expect(result.invalidXDGStateHome == nil)
    }

    @Test(arguments: ["", "relative/state"])
    func invalidXDGContinuesToAppGroup(value: String) {
        let result = Ghostty.PersistedScrollbackRoot.resolve(
            environment: ["XDG_STATE_HOME": value],
            homeDirectory: home,
            appGroupIdentifier: groupIdentifier,
            groupContainer: { _ in group },
            operatingSystemVersion: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        )

        #expect(result.source == .appGroup)
        #expect(result.runtimeURL?.path == result.url.path)
        #expect(result.invalidXDGStateHome == value)
        #expect(result.url.path.hasSuffix("Library/Application Support/com.mitchellh.ghostty/session"))
    }

    @Test func groupFailureUsesLoudLegacyFallback() {
        let result = Ghostty.PersistedScrollbackRoot.resolve(
            environment: [:],
            homeDirectory: home,
            appGroupIdentifier: groupIdentifier,
            groupContainer: { _ in nil },
            operatingSystemVersion: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        )

        #expect(result.source == .groupUnavailableFallback)
        #expect(result.url.path == "/Users/tester/.local/state/ghostty/session")
        #expect(result.runtimeURL?.path == result.url.path)
        #expect(result.diagnosticLevel == .warning)
    }

    @Test func buildWithoutGroupIdentifierKeepsLegacyDefault() {
        let result = Ghostty.PersistedScrollbackRoot.resolve(
            environment: [:],
            homeDirectory: home,
            appGroupIdentifier: nil,
            groupContainer: { _ in group },
            operatingSystemVersion: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        )

        #expect(result.source == .legacyDefault)
        #expect(result.url.path == "/Users/tester/.local/state/ghostty/session")
        #expect(result.runtimeURL == nil)
        #expect(result.diagnosticLevel == .info)
    }

    @Test func ambientLegacySelectionUsesProcessHomeAndPassesNullRoot() {
        let environment = ["HOME": "/tmp/redirected-home"]
        let selectedHome = Ghostty.PersistedScrollbackRoot.legacyHomeDirectory(
            environment: environment,
            fallback: home
        )
        let result = Ghostty.PersistedScrollbackRoot.resolve(
            environment: environment,
            homeDirectory: selectedHome,
            appGroupIdentifier: nil,
            groupContainer: { _ in group },
            operatingSystemVersion: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        )

        #expect(result.url.path == "/tmp/redirected-home/.local/state/ghostty/session")
        #expect(result.runtimeURL == nil)
    }

    @Test func preMacOS15AppGroupReportsMissingProtectionGuarantee() {
        let result = Ghostty.PersistedScrollbackRoot.resolve(
            environment: [:],
            homeDirectory: home,
            appGroupIdentifier: groupIdentifier,
            groupContainer: { _ in group },
            operatingSystemVersion: .init(majorVersion: 14, minorVersion: 7, patchVersion: 0)
        )

        #expect(result.source == .appGroup)
        #expect(!result.appGroupProtectionGuaranteed)
        #expect(result.diagnosticLevel == .warning)
    }

    @Test func unnotarizedAppGroupReportsMissingProtectionGuarantee() {
        let result = Ghostty.PersistedScrollbackRoot.resolve(
            environment: [:],
            homeDirectory: home,
            appGroupIdentifier: groupIdentifier,
            groupContainer: { _ in group },
            operatingSystemVersion: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0),
            appIsNotarized: false
        )

        #expect(result.source == .appGroup)
        #expect(!result.appGroupProtectionGuaranteed)
        #expect(result.diagnosticLevel == .warning)
    }
}
