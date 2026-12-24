import AppKit
import CoreGraphics
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class XcodeBuildFeed {
    private struct Configuration: Codable, Equatable {
        let project: URL
        let scheme: String
        let destination: String

        let testScheme: String?

        var testingScheme: String { testScheme ?? scheme }

        var recentIdentity: [String] {
            [project.standardizedFileURL.path, scheme, destination]
        }

        private var testAction: XMLElement? {
            guard !testingScheme.contains("/") else { return nil }
            let file = project.appendingPathComponent("xcshareddata/xcschemes")
                .appendingPathComponent(testingScheme + ".xcscheme")
            return (try? XMLDocument(contentsOf: file, options: [.nodeLoadExternalEntitiesNever]))?
                .rootElement()?.elements(forName: "TestAction").first
        }

        var testPlans: [String] {
            let references = testAction?.elements(forName: "TestPlans").flatMap {
                $0.elements(forName: "TestPlanReference")
            } ?? []
            return references.compactMap {
                guard let path = $0.attribute(forName: "reference")?.stringValue,
                      path.hasSuffix(".xctestplan") else { return nil }
                return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            }
        }

        var hasTests: Bool? {
            guard let action = testAction else { return nil }
            return !testPlans.isEmpty || action.elements(forName: "Testables").flatMap {
                $0.elements(forName: "TestableReference")
            }.contains { $0.attribute(forName: "skipped")?.stringValue != "YES" }
        }

        var testChoices: [TestChoice] {
            testPlans.map { TestChoice(configuration: self, title: $0, plan: $0, filter: nil) }
        }

        init?() {
            let defaults = UserDefaults.standard
            guard let path = defaults.string(forKey: "xcodeBarProject"), path.hasPrefix("/"),
                  let scheme = defaults.string(forKey: "xcodeBarScheme")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !scheme.isEmpty, !scheme.hasPrefix("-"),
                  let destination = defaults.string(forKey: "xcodeBarDestination")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !destination.isEmpty, !destination.hasPrefix("-") else { return nil }
            let project = URL(fileURLWithPath: path)
            guard ["xcworkspace", "xcodeproj"].contains(project.pathExtension),
                  FileManager.default.fileExists(atPath: path) else { return nil }
            self.project = project
            self.scheme = scheme
            self.destination = destination
            func setting(_ key: String) -> String? {
                guard let value = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty, !value.hasPrefix("-") else { return nil }
                return value
            }
            testScheme = setting("xcodeBarTestScheme")
        }
    }

    private struct TestChoice {
        let title: String
        let plan: String
        let filter: String?
        let command: String

        init(configuration: Configuration, title: String, plan: String, filter: String?) {
            self.title = title
            self.plan = plan
            self.filter = filter
            let identity = [configuration.project.path, configuration.testingScheme, configuration.destination,
                            plan, filter ?? ""].joined(separator: "\u{0}")
            command = "test-" + SHA256.hash(data: Data(identity.utf8)).prefix(12)
                .map { String(format: "%02x", $0) }.joined()
        }
    }

    private struct TestListing: Decodable {
        struct Plan: Decodable {
            struct Test: Decodable { let identifier: String }
            let enabledTests: [Test]
        }
        let values: [Plan]
    }

    private struct TestCatalog {
        let configuration: Configuration
        let plan: TestChoice
        var tests: [TestChoice] = []
        var message = ""
    }

    private var testCatalogs: [String: TestCatalog] = [:]
    private var listingTests = false

    private struct RecentProject: Codable, Equatable {
        let id: UUID
        let configuration: Configuration
    }

    private struct Diagnostic {
        let text: String
        let file: String?
        let line: Int?

        init(_ text: String) {
            self.text = text
            let pattern = #"^(/.*?):([0-9]+)(?::[0-9]+)?:\s+(?:fatal )?error:"#
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let fileRange = Range(match.range(at: 1), in: text),
               let lineRange = Range(match.range(at: 2), in: text) {
                file = String(text[fileRange])
                line = Int(text[lineRange])
            } else {
                file = nil
                line = nil
            }
        }
    }

    private var recent = (UserDefaults.standard.data(forKey: "xcodeBarRecent")
        .flatMap { try? JSONDecoder().decode([RecentProject].self, from: $0) }) ?? []
    private var changingApplication = false
    private var cancelRequested = false
    private var diagnostic: Diagnostic?
    private var capturing = false
    private var resolvedConfiguration: Configuration?
    private var resolvedApplication: URL?
    private var resolutionInFlight = false
    private var nextResolution = Date.distantPast

    private var controlledApp: NSRunningApplication? {
        guard resolvedConfiguration == Configuration(), let resolvedApplication else { return nil }
        let expected = resolvedApplication.resolvingSymlinksInPath().standardizedFileURL
        let matches = NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == expected
        }
        return matches.count == 1 ? matches.first : nil
    }

    private var process: Process?
    private var started: Date?
    private var completed: Date?
    private var elapsed = 0
    private var state = "idle"
    private var action = ""
    private var detail = ""
    private var report: URL?
    private var lastConfiguration: Configuration?
    private var previousDirectory: URL?

    func snapshot() -> [String: Any] {
        let configuration = (process == nil ? Configuration() : lastConfiguration)
        if let configuration, process == nil { resolveApplication(for: configuration) }
        var updated = recent
        if let configuration {
            let identity = configuration.recentIdentity
            let id = recent.first { $0.configuration.recentIdentity == identity }?.id ?? UUID()
            updated.insert(RecentProject(id: id, configuration: configuration), at: 0)
        }
        var seen = Set<[String]>()
        updated = Array(updated.filter { seen.insert($0.configuration.recentIdentity).inserted }.prefix(8))
        if updated != recent {
            recent = updated
            UserDefaults.standard.set(try? JSONEncoder().encode(recent), forKey: "xcodeBarRecent")
        }
        let projects = recent.filter { FileManager.default.fileExists(atPath: $0.configuration.project.path) }
        return [
            "configured": configuration != nil,
            "project": configuration?.project.deletingPathExtension().lastPathComponent ?? "",
            "scheme": configuration?.scheme ?? "",
            "destination": configuration?.destination ?? "",
            "state": state, "action": action, "detail": detail, "hasReport": report != nil,
            "canTest": configuration?.hasTests != false,
            "testChoices": (configuration?.testChoices ?? []).map {
                ["title": $0.title, "plan": $0.plan, "command": $0.command]
            },
            "testCatalogs": testCatalogs.filter { $0.value.configuration == configuration }.mapValues { catalog in
                ["message": catalog.message, "tests": catalog.tests.map {
                    ["title": $0.title, "plan": $0.plan, "command": $0.command,
                     "identifier": $0.filter ?? ""]
                }] as [String: Any]
            },
            "canStop": controlledApp != nil, "canJump": diagnostic?.file != nil,
            "busy": changingApplication || capturing || listingTests,
            "recent": projects.map {
                ["id": $0.id.uuidString.lowercased(),
                 "name": $0.configuration.project.deletingPathExtension().lastPathComponent,
                 "scheme": $0.configuration.scheme, "destination": $0.configuration.destination]
            },
            "completed": completed?.formatted(date: .numeric, time: .shortened) ?? "",
            "elapsed": started.map { max(0, Int(Date().timeIntervalSince($0))) } ?? elapsed
        ]
    }

    func submit(_ request: String) -> Bool {
        if request.hasPrefix("list-test-") {
            guard process == nil, !listingTests, !changingApplication, !capturing,
                  let configuration = Configuration(),
                  let plan = configuration.testChoices.first(where: { $0.command == String(request.dropFirst(5)) })
            else { return false }
            listTests(in: plan, configuration: configuration)
            return true
        }
        let allTests = request == "test-all"
        let command = request.hasPrefix("test-") ? "test" : request
        if command == "result" {
            return report.map { NSWorkspace.shared.open($0) } ?? false
        }
        if command == "cancel" {
            guard let process, ["build", "test"].contains(action), !cancelRequested else { return false }
            cancelRequested = true
            state = "cancelling"
            if process.isRunning { process.interrupt() }
            return true
        }
        if command.hasPrefix("project-"), let id = UUID(uuidString: String(command.dropFirst(8))) {
            guard process == nil, !listingTests, !changingApplication, !capturing,
                  let selection = recent.first(where: { $0.id == id })?.configuration,
                  FileManager.default.fileExists(atPath: selection.project.path) else { return false }
            let defaults = UserDefaults.standard
            defaults.set(selection.project.path, forKey: "xcodeBarProject")
            defaults.set(selection.scheme, forKey: "xcodeBarScheme")
            defaults.set(selection.destination, forKey: "xcodeBarDestination")
            defaults.set(selection.testScheme, forKey: "xcodeBarTestScheme")
            completed = nil
            state = "idle"; action = ""; elapsed = 0; detail = ""; diagnostic = nil
            return true
        }
        if command == "jump" { return jumpToError() }
        if command == "screenshot" { return captureScreenshot() }
        if command == "stop" || command == "relaunch" { return changeApplication(command) }
        guard ["build", "test", "run"].contains(command), process == nil, !listingTests, !changingApplication, !capturing, let configuration = Configuration() else { return false }
        let catalogTests = testCatalogs.values.filter {
            $0.configuration == configuration && configuration.testPlans.contains($0.plan.plan)
        }.flatMap(\.tests)
        let testChoice = (configuration.testChoices + catalogTests).first { $0.command == request }
        if request.hasPrefix("test-") && !allTests && testChoice == nil { return false }
        if command == "test", configuration.hasTests == false {
            completed = nil
            action = "test"
            state = "idle"
            detail = "No tests available for this scheme."
            elapsed = 0
            return true
        }
        var seenPlans = Set<String>()
        let plans = allTests ? configuration.testPlans.filter { seenPlans.insert($0).inserted } : []
        if plans.count > 1 {
            runAllTestPlans(plans, configuration: configuration)
            return true
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Deckhand-Xcode-" + UUID().uuidString, isDirectory: true)
        let log = directory.appendingPathComponent("Build.log")
        let result = directory.appendingPathComponent("Test.xcresult")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try Data().write(to: log)
            let output = try FileHandle(forWritingTo: log)
            let job = Process()
            job.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            job.environment = Self.buildEnvironment()
            job.currentDirectoryURL = configuration.project.deletingLastPathComponent()
            let kind = configuration.project.pathExtension == "xcworkspace" ? "-workspace" : "-project"
            var arguments = ["xcodebuild", kind, configuration.project.path, "-scheme",
                             command == "test" ? configuration.testingScheme : configuration.scheme,
                             "-destination", configuration.destination]
            if command == "test" {
                arguments += ["-resultBundlePath", result.path]
                if let plan = allTests ? plans.first : testChoice?.plan {
                    arguments += ["-testPlan", plan]
                }
                if let filter = testChoice?.filter { arguments.append("-only-testing:" + filter) }
            }
            job.arguments = command == "run" ? arguments + ["-showBuildSettings", "-json"] : arguments + [command]
            let settingsURL = directory.appendingPathComponent("BuildSettings.json")
            let settingsOutput: FileHandle?
            if command == "run" {
                try Data().write(to: settingsURL)
                settingsOutput = try FileHandle(forWritingTo: settingsURL)
            } else {
                settingsOutput = nil
            }
            job.standardOutput = settingsOutput ?? output
            job.standardError = output
            job.standardInput = FileHandle.nullDevice
            job.terminationHandler = { [weak self] finished in
                let succeeded = finished.terminationReason == .exit && finished.terminationStatus == 0
                try? output.close()
                try? settingsOutput?.close()
                Task { @MainActor in
                    guard let self else { return }
                    var passed = succeeded
                    var launchedAt: Date?
                    var detail = ""
                    if succeeded && command == "run" {
                        if let application = await Task.detached(operation: {
                            Self.builtMacApplication(in: settingsURL)
                        }).value, let runningApp = await self.openApplication(application) {
                            launchedAt = runningApp.launchDate ?? Date()
                            self.resolvedConfiguration = configuration
                            self.resolvedApplication = application
                            detail = "Opened \(application.deletingPathExtension().lastPathComponent) on the Mac."
                        } else {
                            passed = false
                            detail = "Could not open a single built macOS app. Select its scheme and tap Build first."
                        }
                    } else if !succeeded {
                        detail = await Task.detached { Self.firstFailure(in: log) }.value
                        if command == "test", detail.localizedCaseInsensitiveContains("not configured for the test action") {
                            detail = "This scheme has no tests. Add a test target in Xcode’s Edit Scheme → Test."
                        }
                    }
                    let finishedAt = Date()
                    self.elapsed = self.started.map { max(0, Int(finishedAt.timeIntervalSince($0))) } ?? 0
                    self.started = nil
                    self.completed = command == "run" ? launchedAt : finishedAt
                    self.process = nil
                    if command == "build" && passed {
                        self.nextResolution = .distantPast
                        self.resolvedApplication = nil
                    }
                    if command != "run" {
                        self.diagnostic = passed || self.cancelRequested ? nil : Diagnostic(detail)
                    }
                    self.state = self.cancelRequested ? "cancelled" : passed ? "passed" : "failed"
                    self.cancelRequested = false
                    if command != "run" || !succeeded {
                        self.report = FileManager.default.fileExists(atPath: result.path) ? result : log
                        if let previous = self.previousDirectory, previous != directory {
                            try? FileManager.default.removeItem(at: previous)
                        }
                        self.previousDirectory = directory
                    } else {
                        try? FileManager.default.removeItem(at: directory)
                    }
                    self.detail = detail
                }
            }
            try job.run()
            process = job
            lastConfiguration = configuration
            completed = nil
            started = Date()
            state = "running"
            action = command
            detail = testChoice.map { "Running " + $0.title } ?? ""
            if command != "run" { report = nil; diagnostic = nil }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            completed = nil
            state = "failed"
            action = command
            detail = "Could not start xcodebuild. Check the active Xcode installation."
        }
        return true
    }

    private func runAllTestPlans(_ plans: [String], configuration: Configuration) {
        completed = nil
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Deckhand-Xcode-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            state = "failed"
            action = "test"
            detail = "Could not create the test results folder."
            return
        }

        started = Date()
        state = "running"
        action = "test"
        lastConfiguration = configuration
        report = nil
        diagnostic = nil

        process = Process()
        Task {
            var failed = 0
            var attempted = 0
            for (index, plan) in plans.enumerated() {
                if cancelRequested { break }
                attempted += 1
                detail = "Running \(plan) (\(index + 1) of \(plans.count))"
                let log = directory.appendingPathComponent("Plan-\(index + 1).log")
                let result = directory.appendingPathComponent("Plan-\(index + 1).xcresult")
                let job = Process()
                process = job
                do {
                    try Data("Test plan: \(plan)\n".utf8).write(to: log)
                    let output = try FileHandle(forWritingTo: log)
                    defer { try? output.close() }
                    try output.seekToEnd()
                    job.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
                    job.environment = Self.buildEnvironment()
                    job.currentDirectoryURL = configuration.project.deletingLastPathComponent()
                    let kind = configuration.project.pathExtension == "xcworkspace" ? "-workspace" : "-project"
                    job.arguments = ["xcodebuild", kind, configuration.project.path, "-scheme", configuration.testingScheme,
                                     "-destination", configuration.destination, "-testPlan", plan,
                                     "-resultBundlePath", result.path, "test"]
                    job.standardOutput = output
                    job.standardError = output
                    job.standardInput = FileHandle.nullDevice
                    let passed = try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Bool, Error>) in
                        job.terminationHandler = { finished in
                            completion.resume(returning: finished.terminationReason == .exit && finished.terminationStatus == 0)
                        }
                        do { try job.run() } catch { completion.resume(throwing: error) }
                    }
                    if !passed && !cancelRequested {
                        failed += 1
                        if diagnostic == nil {
                            let issue = await Task.detached { Self.firstFailure(in: log) }.value
                            diagnostic = Diagnostic(issue)
                        }
                    }
                } catch {
                    failed += 1
                    if let output = try? FileHandle(forWritingTo: log) {
                        _ = try? output.seekToEnd()
                        try? output.write(contentsOf: Data("\nCould not start xcodebuild: \(error.localizedDescription)\n".utf8))
                        try? output.close()
                    }
                }
            }
            let finishedAt = Date()
            elapsed = started.map { max(0, Int(finishedAt.timeIntervalSince($0))) } ?? 0
            started = nil
            completed = finishedAt
            process = nil
            state = cancelRequested ? "cancelled" : failed == 0 ? "passed" : "failed"
            detail = cancelRequested ? "Stopped after starting \(attempted) of \(plans.count) plans."
                : failed == 0 ? "All \(plans.count) test plans passed."
                : "\(failed) of \(plans.count) test plans failed."
            cancelRequested = false
            report = directory
            if let previousDirectory { try? FileManager.default.removeItem(at: previousDirectory) }
            previousDirectory = directory
        }
    }

    private func listTests(in plan: TestChoice, configuration: Configuration) {
        listingTests = true
        let previous = testCatalogs[plan.command]?.tests ?? []
        testCatalogs[plan.command] = TestCatalog(configuration: configuration, plan: plan,
                                                 tests: previous, message: "Finding tests with Xcode…")
        Task {
            let identifiers = await Task.detached {
                Self.enumerateTests(in: plan.plan, configuration: configuration)
            }.value
            defer { listingTests = false }
            guard Configuration() == configuration else {
                testCatalogs.removeValue(forKey: plan.command)
                return
            }
            guard let identifiers else {
                testCatalogs[plan.command]?.message = "Xcode couldn’t list tests. Hold the plan to retry."
                return
            }
            let tests = identifiers.map { identifier in
                TestChoice(configuration: configuration, title: identifier.split(separator: "/").last.map(String.init) ?? identifier,
                           plan: plan.plan, filter: identifier)
            }
            testCatalogs[plan.command] = TestCatalog(configuration: configuration, plan: plan, tests: tests,
                                                     message: tests.isEmpty ? "No enabled tests in this plan." : "")
        }
    }

    private nonisolated static func enumerateTests(in plan: String, configuration: Configuration) -> [String]? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Deckhand-Test-List-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let result = directory.appendingPathComponent("Tests.json")
            let job = Process()
            job.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            job.environment = Self.buildEnvironment()
            job.currentDirectoryURL = configuration.project.deletingLastPathComponent()
            let kind = configuration.project.pathExtension == "xcworkspace" ? "-workspace" : "-project"
            job.arguments = ["xcodebuild", kind, configuration.project.path, "-scheme", configuration.testingScheme,
                             "-destination", configuration.destination, "-testPlan", plan, "test",
                             "-enumerate-tests", "-test-enumeration-style", "flat",
                             "-test-enumeration-format", "json", "-test-enumeration-output-path", result.path]
            job.standardOutput = FileHandle.nullDevice
            job.standardError = FileHandle.nullDevice
            job.standardInput = FileHandle.nullDevice
            try job.run()
            job.waitUntilExit()
            guard job.terminationStatus == 0 else { return nil }
            let listing = try JSONDecoder().decode(TestListing.self, from: Data(contentsOf: result))
            var seen = Set<String>()
            return listing.values.flatMap(\.enabledTests).compactMap { test in
                let identifier = test.identifier.hasSuffix("()") ? String(test.identifier.dropLast(2)) : test.identifier
                return seen.insert(identifier).inserted ? identifier : nil
            }
        } catch { return nil }
    }

    private func resolveApplication(for configuration: Configuration) {
        guard !resolutionInFlight, resolvedConfiguration != configuration
            || (resolvedApplication == nil && Date() >= nextResolution) else { return }
        resolvedConfiguration = configuration
        resolvedApplication = nil
        resolutionInFlight = true
        nextResolution = Date().addingTimeInterval(15)
        Task {
            let url = await Task.detached {
                Self.resolveMacApplication(for: configuration)
            }.value
            resolutionInFlight = false
            guard Configuration() == configuration, resolvedConfiguration == configuration,
                  resolvedApplication == nil else { return }
            resolvedApplication = url
        }
    }

    private nonisolated static func resolveMacApplication(for configuration: Configuration) -> URL? {
        let job = Process()
        let pipe = Pipe()
        job.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        job.environment = Self.buildEnvironment()
        job.currentDirectoryURL = configuration.project.deletingLastPathComponent()
        let kind = configuration.project.pathExtension == "xcworkspace" ? "-workspace" : "-project"
        job.arguments = ["xcodebuild", kind, configuration.project.path, "-scheme", configuration.scheme,
                         "-destination", configuration.destination, "-showBuildSettings", "-json"]
        job.standardOutput = pipe
        job.standardError = FileHandle.nullDevice
        job.standardInput = FileHandle.nullDevice
        guard (try? job.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        job.waitUntilExit()
        return job.terminationStatus == 0 ? Self.builtMacApplication(in: data) : nil
    }

    private func openApplication(_ url: URL) async -> NSRunningApplication? {
        let options = NSWorkspace.OpenConfiguration()
        return try? await NSWorkspace.shared.openApplication(at: url, configuration: options)
    }

    private func changeApplication(_ command: String) -> Bool {
        guard process == nil, !listingTests, !changingApplication, !capturing, let app = controlledApp,
              let url = app.bundleURL else { return false }
        changingApplication = true
        let requestedAt = Date()
        Task {
            defer { changingApplication = false }
            guard app.terminate() else {
                detail = "The app did not accept Quit."
                return
            }
            for _ in 0..<40 where !app.isTerminated {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard app.isTerminated else {
                detail = "The app is still open. Check for a quit prompt on the Mac."
                return
            }
            if command == "relaunch" {
                if let runningApp = await openApplication(url) {
                    action = "run"
                    state = "passed"
                    completed = runningApp.launchDate ?? Date()
                    elapsed = max(0, Int(Date().timeIntervalSince(requestedAt)))
                    detail = "Relaunched on the Mac."
                } else {
                    action = "run"
                    state = "failed"
                    completed = nil
                    elapsed = max(0, Int(Date().timeIntervalSince(requestedAt)))
                    detail = "Could not relaunch the built app."
                }
            } else {
                detail = "Stopped the app on the Mac."
            }
        }
        return true
    }

    private func jumpToError() -> Bool {
        guard let file = diagnostic?.file, let line = diagnostic?.line,
              FileManager.default.fileExists(atPath: file) else { return false }
        let job = Process()
        job.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        job.environment = Self.buildEnvironment()
        job.arguments = ["xed", "--line", String(line), file]
        job.standardOutput = FileHandle.nullDevice
        job.standardError = FileHandle.nullDevice
        do {
            try job.run()
            return true
        } catch { return false }
    }

    private func captureScreenshot() -> Bool {
        guard !capturing, !changingApplication, let application = controlledApp else { return false }
        guard CGPreflightScreenCaptureAccess() else {
            detail = "This Deckhand build needs Screen Recording access. Check its entry in System Settings, then quit and reopen Deckhand."
            return true
        }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] ?? []
        guard let id = windows.first(where: {
            ($0[kCGWindowOwnerPID as String] as? Int32) == application.processIdentifier
                && ($0[kCGWindowLayer as String] as? Int) == 0
        })?[kCGWindowNumber as String] as? Int else {
            detail = "Show the app’s window on the Mac before taking a screenshot."
            return true
        }
        let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Deckhand Screenshots", isDirectory: true)
        let file = folder.appendingPathComponent("Window-" + UUID().uuidString + ".png")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let job = Process()
            job.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            job.arguments = ["-x", "-l" + String(id), file.path]
            job.standardOutput = FileHandle.nullDevice
            job.standardError = FileHandle.nullDevice
            let copyToClipboard = UserDefaults.standard.bool(forKey: "xcodeBarCopyScreenshots")
            job.terminationHandler = { [weak self] finished in
                let succeeded = finished.terminationStatus == 0 && FileManager.default.fileExists(atPath: file.path)
                Task { @MainActor in
                    self?.capturing = false
                    guard succeeded else {
                        self?.detail = "Could not capture the app window. Bring it to the front and try again."
                        return
                    }
                    guard copyToClipboard else {
                        self?.detail = "Screenshot saved in Pictures → Deckhand Screenshots."
                        return
                    }
                    guard let png = try? Data(contentsOf: file) else {
                        self?.detail = "Screenshot saved, but could not be copied."
                        return
                    }
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    let copied = pasteboard.setData(png, forType: .png)
                    self?.detail = copied ? "Screenshot saved and copied to the clipboard."
                        : "Screenshot saved, but could not be copied."
                }
            }
            try job.run()
            capturing = true
        } catch { detail = "Could not save a screenshot in Pictures." }
        return true
    }

    private nonisolated static func buildEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        guard environment["DEVELOPER_DIR"] == nil else { return environment }
        let fallback = "/Applications/Xcode.app/Contents/Developer"
        guard FileManager.default.isExecutableFile(atPath: fallback + "/usr/bin/xcodebuild") else { return environment }
        let select = Process()
        let pipe = Pipe()
        select.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        select.arguments = ["-p"]
        select.standardOutput = pipe
        select.standardError = FileHandle.nullDevice
        if (try? select.run()) != nil {
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            select.waitUntilExit()
            let active = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if select.terminationStatus == 0,
               FileManager.default.isExecutableFile(atPath: active + "/usr/bin/xcodebuild") { return environment }
        }
        environment["DEVELOPER_DIR"] = fallback
        return environment
    }

    private nonisolated static func builtMacApplication(in settingsFile: URL) -> URL? {
        guard let data = try? Data(contentsOf: settingsFile) else { return nil }
        return builtMacApplication(in: data)
    }

    private nonisolated static func builtMacApplication(in data: Data) -> URL? {
        guard let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        let candidates = Set(entries.compactMap { entry -> URL? in
            guard let settings = entry["buildSettings"] as? [String: Any],
                  settings["PLATFORM_NAME"] as? String == "macosx",
                  settings["PRODUCT_TYPE"] as? String == "com.apple.product-type.application",
                  let directory = settings["TARGET_BUILD_DIR"] as? String, directory.hasPrefix("/"),
                  let product = settings["FULL_PRODUCT_NAME"] as? String,
                  product.hasSuffix(".app"), !product.contains("/") else { return nil }
            let url = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(product, isDirectory: true)
            guard Bundle(url: url)?.executableURL.map({ FileManager.default.isExecutableFile(atPath: $0.path) }) == true else { return nil }
            return url
        })
        return candidates.count == 1 ? candidates.first : nil
    }

    private nonisolated static func firstFailure(in url: URL) -> String {
        guard let file = try? FileHandle(forReadingFrom: url) else { return "Open the report for details." }
        defer { try? file.close() }
        var pending = Data()
        while let block = try? file.read(upToCount: 32_768), !block.isEmpty {
            pending.append(block)
            while let newline = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[..<newline], as: UTF8.self)
                pending = Data(pending[pending.index(after: newline)...])
                if line.contains("error:") || line.contains("Assertion Failure") || line.contains("failed (") {
                    return String(line.trimmingCharacters(in: .whitespaces).prefix(250))
                }
            }
            if pending.count > 65_536 { pending.removeAll(keepingCapacity: true) }
        }
        return "Open the report for details."
    }
}

struct XcodeBuildSettings: View {
    @AppStorage("xcodeBarProject") private var project = ""
    @AppStorage("xcodeBarScheme") private var scheme = ""
    @AppStorage("xcodeBarDestination") private var destination = ""
    @AppStorage("xcodeBarTestScheme") private var testScheme = ""
    @AppStorage("xcodeBarCopyScreenshots") private var copyScreenshots = false


    var body: some View {
        Section {
            LabeledContent("Project or workspace") {
                HStack {
                    Text(project.isEmpty ? "Choose an Xcode project" : URL(fileURLWithPath: project).lastPathComponent)
                    Button("Choose…") { chooseProject() }
                }
            }
            TextField("Scheme", text: $scheme)
            TextField("Destination", text: $destination, prompt: Text("platform=macOS"))
            TextField("Test scheme", text: $testScheme, prompt: Text("Use the build scheme"))
            Toggle("Copy screenshots to clipboard", isOn: $copyScreenshots)
        } header: {
            Text("Xcode Build & Test")
        } footer: {
            Footnote("Build and Test run on this Mac using the selected Xcode toolchain. Choose a project you trust. Use an xcodebuild destination, such as platform=macOS or the ID of an installed simulator.")
        }
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [UTType(filenameExtension: "xcworkspace"), UTType(filenameExtension: "xcodeproj")].compactMap { $0 }
        panel.begin { response in
            if response == .OK, let url = panel.url, project != url.path {
                project = url.path
                testScheme = ""
            }
        }
    }
}
