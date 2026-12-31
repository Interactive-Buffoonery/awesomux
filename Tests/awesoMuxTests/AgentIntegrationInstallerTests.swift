import AwesoMuxConfig
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

@Suite("Agent integration installer")
struct AgentIntegrationInstallerTests {

    @Test("additional config folders are kept and block an install", arguments: [false, true])
    func additionalConfigHomesBlockInstall(recordNeedsRepair: Bool) async throws {
        try await Self.withTemporaryDirectory { directory in
            if recordNeedsRepair {
                let installer = AgentIntegrationInstaller(resourcesDirectoryURL: packageResourcesURL, supportDirectoryURL: directory)
                try FileManager.default.createDirectory(
                    at: installer.manifestURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let futureVersion = AgentIntegrationInstallManifest.currentVersion + 1
                try Data(#"{"records":[],"version":\#(futureVersion)}"#.utf8).write(to: installer.manifestURL)
            }
            let model = AgentIntegrationSettingsViewModel(homeDirectoryURL: directory)
            let original = AgentIntegrationSetup(enabled: true, additionalConfigHomes: ["/tmp/work-opencode"])
            let setup = model.normalizedSetup(original)
            #expect(setup == original)

            let probe = await AgentIntegrationProbeService(
                homeDirectoryURL: directory,
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory
            ).probe(provider: .openCode, setup: setup)
            #expect(probe.templateExists)
            #expect((probe.manifest != .missing) == recordNeedsRepair)
            #expect(!model.cardState(provider: .openCode, setup: setup, probe: probe).canInstall)
        }
    }

    @Test("re-render leaves an installed record pointing at its installed source")
    func rerenderLeavesInstalledRecordUnchanged() throws {
        try Self.withTemporaryDirectory { supportDirectory in
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: supportDirectory
            )
            let configHome = supportDirectory.appending(path: "opencode", directoryHint: .isDirectory)
            let setup = AgentIntegrationSetup(
                enabled: true,
                configHome: configHome.path
            )

            let home = supportDirectory.appending(path: "home", directoryHint: .isDirectory)
            _ = try installer.install(provider: .openCode, setup: setup, homeDirectory: home)
            let recordBefore = try #require(try installer.loadManifest().records.first)
            _ = try installer.render(
                provider: .openCode,
                setup: AgentIntegrationSetup(
                    enabled: true,
                    configHome: supportDirectory.appending(path: "other-opencode").path
                )
            )

            #expect(try installer.loadManifest().records == [recordBefore])
        }
    }

    @Test("separate profiles share one canonical install manifest")
    func profilesShareCanonicalManifest() throws {
        try Self.withTemporaryDirectory { directory in
            let installState = directory.appending(path: "global", directoryHint: .isDirectory)
            let production = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "production", directoryHint: .isDirectory),
                installStateDirectoryURL: installState
            )
            let development = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "development", directoryHint: .isDirectory),
                installStateDirectoryURL: installState
            )
            let home = directory.appending(path: "home", directoryHint: .isDirectory)

            let installed = try development.install(
                provider: .piAgent,
                setup: AgentIntegrationSetup(enabled: true),
                homeDirectory: home
            )

            #expect(production.manifestURL == development.manifestURL)
            #expect(
                production.renderedFileURL(provider: .piAgent, setup: .init(enabled: true))
                    != development.renderedFileURL(provider: .piAgent, setup: .init(enabled: true)))
            #expect(try production.loadManifest().records.first?.installedPath == installed.installedURL.path)
            #expect(try production.uninstall(provider: .piAgent) == installed.installedURL)
        }
    }

    @Test("a bare-init installer resolves install state beside its own support dir, out of the installed app's")
    func bareInitInstallStateFollowsRuntimeProfile() {
        // INT-882 regression: with no explicit directories the installer used
        // to pin install state to the production canonical path even in dev
        // builds, so a development run rewrote the installed app's manifest.
        let installer = AgentIntegrationInstaller()
        #expect(
            installer.installStateDirectoryURL
                == installer.supportDirectoryURL.appending(path: "AgentIntegrations", directoryHint: .isDirectory))
        #expect(
            installer.manifestURL
                == installer.installStateDirectoryURL.appending(path: "install-manifest.json"))
        #expect(
            installer.supportDirectoryURL
                != AppRuntimeProfile.production.supportDirectoryURL)
    }

    @Test("legacy development manifest imports only when canonical state is absent")
    func importsLegacyManifestWithoutOverwritingCanonicalState() throws {
        try Self.withTemporaryDirectory { directory in
            let canonical = directory.appending(path: "canonical", directoryHint: .isDirectory)
            let legacy = directory.appending(path: "legacy", directoryHint: .isDirectory)
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "rendered", directoryHint: .isDirectory),
                installStateDirectoryURL: canonical,
                legacyInstallStateDirectoryURL: legacy
            )
            try Self.writeManifest(
                .init(version: 1, records: [Self.record(provider: .piAgent, installedPath: "/tmp/legacy")]),
                to: legacy.appending(path: "install-manifest.json")
            )

            #expect(try installer.loadManifest().records.first?.installedPath == "/tmp/legacy")

            try Self.writeManifest(
                .init(version: 1, records: [Self.record(provider: .piAgent, installedPath: "/tmp/canonical")]),
                to: installer.manifestURL
            )
            try Self.writeManifest(
                .init(version: 1, records: [Self.record(provider: .piAgent, installedPath: "/tmp/new-legacy")]),
                to: legacy.appending(path: "install-manifest.json")
            )

            #expect(try installer.loadManifest().records.first?.installedPath == "/tmp/canonical")
        }
    }

    @Test("invalid legacy state does not poison canonical installs")
    func invalidLegacyManifestIsIgnored() throws {
        try Self.withTemporaryDirectory { directory in
            let canonical = directory.appending(path: "canonical", directoryHint: .isDirectory)
            let legacy = directory.appending(path: "legacy", directoryHint: .isDirectory)
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "rendered", directoryHint: .isDirectory),
                installStateDirectoryURL: canonical,
                legacyInstallStateDirectoryURL: legacy
            )
            let legacyManifestURL = legacy.appending(path: "install-manifest.json")
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            try Data(#"{"version":999,"records":[]}"#.utf8).write(to: legacyManifestURL)

            #expect(try installer.loadManifest() == .empty)
            #expect(!FileManager.default.fileExists(atPath: installer.manifestURL.path))

            let installed = try installer.install(
                provider: .openCode,
                setup: .init(enabled: true),
                homeDirectory: directory.appending(path: "home", directoryHint: .isDirectory)
            )
            #expect(FileManager.default.fileExists(atPath: installed.installedURL.path))
            #expect(try installer.loadManifest().records.count == 1)
        }
    }

    @Test("a concurrent global mutation fails without changing files")
    func globalMutationLockFailsClosed() async throws {
        try await Self.withTemporaryDirectory { directory in
            let installState = directory.appending(path: "global", directoryHint: .isDirectory)
            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: packageResourcesURL,
                supportDirectoryURL: directory.appending(path: "rendered", directoryHint: .isDirectory),
                installStateDirectoryURL: installState
            )
            let lockHolder = try await Self.startExternalLockHolder(in: installState)
            defer {
                lockHolder.terminate()
                #expect(throws: Never.self) { try lockHolder.waitUntilExitEventually() }
            }
            let home = directory.appending(path: "home", directoryHint: .isDirectory)

            #expect(throws: AgentIntegrationInstallerError.installStateBusy) {
                try installer.install(
                    provider: .openCode,
                    setup: AgentIntegrationSetup(enabled: true),
                    homeDirectory: home
                )
            }
            #expect(!FileManager.default.fileExists(atPath: installer.manifestURL.path))
            #expect(
                !FileManager.default.fileExists(
                    atPath: try installer.destinationFileURL(
                        provider: .openCode,
                        homeDirectory: home
                    ).path))
        }
    }

    @Test("reinstall to a new config home succeeds after the bundled template changes")
    func reinstallToNewConfigHomeSurvivesTemplateBump() throws {
        try Self.withTemporaryDirectory { directory in
            // A mutable resources mirror lets the test bump the bundled template
            // between installs, mimicking an app update that ships a new template
            // version.
            let (resources, templateURL) = try copyOpenCodeResources(to: directory)

            let installer = AgentIntegrationInstaller(
                resourcesDirectoryURL: resources,
                supportDirectoryURL: directory.appending(path: "support", directoryHint: .isDirectory)
            )
            let home = directory.appending(path: "home", directoryHint: .isDirectory)
            let firstConfigHome =
                directory
                .appending(path: "first", directoryHint: .isDirectory)
                .appending(path: "opencode", directoryHint: .isDirectory)
            let secondConfigHome =
                directory
                .appending(path: "second", directoryHint: .isDirectory)
                .appending(path: "opencode", directoryHint: .isDirectory)

            let first = try installer.install(
                provider: .openCode,
                setup: AgentIntegrationSetup(enabled: true, configHome: firstConfigHome.path),
                homeDirectory: home
            )
            #expect(FileManager.default.fileExists(atPath: first.installedURL.path))

            // Ship a new template version. The prior install's rendered copy still
            // reflects v1, so orphan removal must compare the old installed file
            // against that v1 rendered content, not the freshly rendered v2.
            try Data("// bundled template v2\n".utf8).write(to: templateURL)

            // The first install was unmodified by the user, so reinstalling to a
            // new config home must succeed rather than misreport the stale-template
            // file as user-modified.
            let second = try installer.install(
                provider: .openCode,
                setup: AgentIntegrationSetup(enabled: true, configHome: secondConfigHome.path),
                homeDirectory: home
            )

            #expect(first.installedURL.path != second.installedURL.path)
            #expect(!FileManager.default.fileExists(atPath: first.installedURL.path))
            #expect(FileManager.default.fileExists(atPath: second.installedURL.path))

            let openCodeRecords = try installer.loadManifest().records.filter { $0.provider == .openCode }
            #expect(openCodeRecords.count == 1)
            #expect(openCodeRecords.first?.installedPath == second.installedURL.path)

            // uninstall must also succeed: the recorded rendered copy now reflects
            // v2 and matches the v2 install on disk.
            let removed = try installer.uninstall(provider: .openCode)
            #expect(removed == second.installedURL)
            #expect(!FileManager.default.fileExists(atPath: second.installedURL.path))
        }
    }

    private func copyOpenCodeResources(to directory: URL) throws -> (URL, URL) {
        let resources = directory.appending(path: "resources", directoryHint: .isDirectory)
        let templateRelativePath = AgentIntegrationInstallProvider.openCode.templateRelativePath
        let templateURL = resources.appending(path: templateRelativePath)
        try FileManager.default.createDirectory(
            at: templateURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let bundledTemplate = packageResourcesURL.appending(path: templateRelativePath)
        try FileManager.default.copyItem(at: bundledTemplate, to: templateURL)
        for partTemplateName in ["awesomux-opencode-tui.js.template", "awesomux-opencode-legacy.js.template"] {
            try FileManager.default.copyItem(
                at: bundledTemplate.deletingLastPathComponent().appending(path: partTemplateName),
                to: templateURL.deletingLastPathComponent().appending(path: partTemplateName)
            )
        }
        return (resources, templateURL)
    }
}

extension AgentIntegrationInstallerTests {
    static func withTemporaryDirectory(_ operation: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "awesomux-agent-integration-installer-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try operation(directory)
    }

    static func withTemporaryDirectory(_ operation: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "awesomux-agent-integration-installer-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await operation(directory)
    }

    private static func startExternalLockHolder(in directory: URL) async throws -> Process {
        let readyURL = directory.appending(path: "lock-ready")
        // Perl, not python3: /usr/bin/python3 resolves to Xcode's
        // Python.app bundle, which LaunchServices registers as a regular
        // foreground app — every run flashed an empty window on the desktop.
        // /usr/bin/perl is a plain executable and has flock built in.
        let script = """
            use strict;
            use warnings;
            use Fcntl qw(:flock);
            use File::Path qw(make_path);
            make_path($ARGV[0]);
            open(my $lock, ">>", "$ARGV[0]/.install-state.lock") or die $!;
            flock($lock, LOCK_EX) or die $!;
            open(my $ready, ">", $ARGV[1]) or die $!;
            close($ready);
            sleep 30;
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script, directory.path, readyURL.path]
        try process.run()

        // The sentinel is written only after flock succeeds, so a generous
        // ceiling adds no latency to passing runs but absorbs scheduling
        // stalls under full-suite load (GH #29).
        try #require(
            await waitUntilEventually(deadline: .seconds(30)) {
                FileManager.default.fileExists(atPath: readyURL.path)
            }
        )
        return process
    }

    static func permissions(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let rawPermissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        return rawPermissions & 0o777
    }

    static func record(
        provider: AgentIntegrationInstallProvider,
        installedPath: String
    ) -> AgentIntegrationInstallRecord {
        AgentIntegrationInstallRecord(
            provider: provider,
            binaryPath: nil,
            configHome: nil,
            templatePath: "/tmp/template",
            renderedPath: "/tmp/rendered",
            installedPath: installedPath
        )
    }

    static func writeManifest(_ manifest: AgentIntegrationInstallManifest, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: url, options: .atomic)
    }
}
