import AppKit
import AwesoMuxBridgeProtocol
import AwesoMuxConfig
import AwesoMuxCore
import AwesoMuxLocalAPI
import Carbon.HIToolbox
import Darwin
import DesignSystem
import Foundation
import GhosttyKit
import Observation
import SwiftUI
import os

extension GhosttyRuntime {
    func createSurface(
        attachedTo view: NSView,
        workingDirectory: String?,
        environment: [String: String],
        command: String? = nil
    ) -> ghostty_surface_t? {
        if let createSurfaceOverride {
            return createSurfaceOverride(view, workingDirectory, environment, command)
        }
        guard let app else {
            return nil
        }

        let validatedWorkingDirectory = workingDirectory.flatMap {
            WorkingDirectoryValidator.validatedStartupDirectory($0)
        }

        var surfaceConfig = ghostty_surface_config_new()
        surfaceConfig.platform_tag = GHOSTTY_PLATFORM_MACOS
        surfaceConfig.platform = ghostty_platform_u(
            macos: ghostty_platform_macos_s(
                nsview: Unmanaged.passUnretained(view).toOpaque()
            )
        )
        guard let surfaceView = view as? GhosttySurfaceNSView else {
            return nil
        }
        let retainedUserdata = Unmanaged.passRetained(surfaceView).toOpaque()
        surfaceConfig.userdata = retainedUserdata
        surfaceConfig.scale_factor = Double(
            view.window?.screen?.backingScaleFactor
                ?? view.window?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor
                ?? 2)
        let terminalAppearance = terminalAppearanceProvider()
        surfaceConfig.font_size = terminalAppearance.ghosttyFontSize
        surfaceConfig.context = GHOSTTY_SURFACE_CONTEXT_WINDOW

        // Pass awesoMux's own process environment as the inherited base so the
        // UTF-8 ctype fallback can tell whether the child shell would otherwise
        // land in the C locale (libghostty spawns the shell from this process'
        // environment, then merges the dict we return on top).
        let surfaceEnvironment = terminalAppearance.environmentForTerminalSpawn(
            merging: environment,
            inheritedEnvironment: ProcessInfo.processInfo.environment
        )
        logTerminalDiagnosticsSurfaceSpawn(
            terminalAppearance: terminalAppearance,
            environment: surfaceEnvironment
        )
        let created = withSurfaceEnvironment(surfaceEnvironment) { environmentVariables in
            Self.makeSurface(
                app: app, configuration: surfaceConfig, command: command,
                validatedWorkingDirectory: validatedWorkingDirectory, environmentVariables: &environmentVariables)
        }
        if created == nil {
            Unmanaged<GhosttySurfaceNSView>.fromOpaque(retainedUserdata).release()
        }
        return created
    }

    private func withSurfaceEnvironment(_ surfaceEnvironment: [String: String], create: (inout [ghostty_env_var_s]) -> ghostty_surface_t?)
        -> ghostty_surface_t?
    {
        var environmentKeys: [UnsafeMutablePointer<CChar>] = []
        var environmentValues: [UnsafeMutablePointer<CChar>] = []
        // Swift randomizes dictionary order per process. Keep the environment
        // passed to libghostty in a reproducible order across launches.
        let sortedEnvironment = surfaceEnvironment.sorted { $0.key < $1.key }
        for variable in sortedEnvironment {
            guard let key = strdup(variable.key) else {
                continue
            }
            guard let value = strdup(variable.value) else {
                free(key)
                continue
            }
            environmentKeys.append(key)
            environmentValues.append(value)
        }
        defer {
            for key in environmentKeys {
                free(key)
            }
            for value in environmentValues {
                free(value)
            }
        }
        var environmentVariables = environmentKeys.indices.map { index in
            ghostty_env_var_s(
                key: UnsafePointer(environmentKeys[index]),
                value: UnsafePointer(environmentValues[index])
            )
        }

        return create(&environmentVariables)
    }

    private static func makeSurface(
        app: ghostty_app_t, configuration: ghostty_surface_config_s, command: String?,
        validatedWorkingDirectory: String?, environmentVariables: inout [ghostty_env_var_s]
    ) -> ghostty_surface_t? {
        var surfaceConfig = configuration
        // libghostty copies `command` synchronously inside `ghostty_surface_new`,
        // matching the working-directory lifetime invariant below.
        var commandCString: UnsafeMutablePointer<CChar>?
        if let command, command.range(of: "\0") == nil {
            commandCString = strdup(command)
            surfaceConfig.command = UnsafePointer(commandCString)
        }
        defer {
            if let commandCString {
                free(commandCString)
            }
        }

        let createConfiguredSurface: () -> ghostty_surface_t? = {
            if let validatedWorkingDirectory,
                validatedWorkingDirectory.range(of: "\0") == nil
            {
                // `withCString` only keeps the C buffer alive for the duration
                // of the closure. That's sufficient because libghostty copies
                // the path into its own storage synchronously inside
                // `ghostty_surface_new` — see `alloc.dupeZ(u8, cwd)` in
                // `vendor/ghostty/src/termio/Exec.zig` (Subprocess.init,
                // around the "We have to copy the cwd..." comment), reached
                // synchronously via Surface.init → termio.Exec.init →
                // Subprocess.init. INT-26 has the full trace.
                //
                // This invariant depends on that whole chain staying
                // synchronous. If upstream ever defers subprocess setup
                // (lazy spawn, async surface init), revisit: we'd need an
                // owned C buffer tied to the surface lifetime, freed in
                // `discardSurface`.
                return validatedWorkingDirectory.withCString { cWorkingDirectory in
                    surfaceConfig.working_directory = cWorkingDirectory
                    return ghostty_surface_new(app, &surfaceConfig)
                }
            }

            return ghostty_surface_new(app, &surfaceConfig)
        }

        guard !environmentVariables.isEmpty else {
            return createConfiguredSurface()
        }

        return environmentVariables.withUnsafeMutableBufferPointer { buffer in
            surfaceConfig.env_vars = buffer.baseAddress
            surfaceConfig.env_var_count = buffer.count
            return createConfiguredSurface()
        }
    }

    func agentRuntimeEnvironment(
        sessionID: TerminalSession.ID,
        paneID: TerminalPane.ID,
        enabledFileDropSources: Set<AgentRuntimeSource>,
        localPermissionsEnabled: Bool = false,
        localPermissionDescriptorEnabled: Bool = false,
        localPermissionContext: @escaping (LocalPermissionTarget) -> LocalPermissionPresentation.Context? = { _ in nil },
        applyEvent: @escaping (AgentRuntimeEvent) -> Void
    ) -> AgentRuntimeEnvironment {
        var environment = agentRuntimeEventBridge.environment(
            sessionID: sessionID,
            paneID: paneID,
            enabledFileDropSources: enabledFileDropSources,
            applyEvent: { [weak self] event in
                self?.localPermissionCoordinator.observe(event, paneID: paneID)
                applyEvent(event)
            }
        )
        environment.localPermissionDescriptorEnabled = localPermissionDescriptorEnabled
        if localPermissionsEnabled && localPermissionDescriptorEnabled {
            _ = localPermissionCoordinator.install(
                workspaceID: sessionID, paneID: paneID, eventFile: environment.eventFileURL,
                presentationContext: localPermissionContext
            )
        } else {
            localPermissionCoordinator.retire(paneID: paneID)
        }
        return environment
    }

    func freeSurface(_ surface: ghostty_surface_t) {
        if scrollbackReadCoordinator.deferFree(
            surfaceID: UInt(bitPattern: surface),
            operation: { [self] in freeSurface(surface) }
        ) {
            return
        }

        #if DEBUG
            let surfaceAddress = UInt(bitPattern: UnsafeRawPointer(surface))
            assert(
                surfacesBeingFreed.insert(surfaceAddress).inserted,
                "native Ghostty surface freed more than once"
            )
            defer { surfacesBeingFreed.remove(surfaceAddress) }
        #endif
        let userdata = ghostty_surface_userdata(surface)
        ghostty_surface_free(surface)
        if let userdata {
            Unmanaged<GhosttySurfaceNSView>
                .fromOpaque(userdata)
                .release()
        }
    }
}
