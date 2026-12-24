import AppKit
import Darwin
import ShisaAppKit
import ShisaCore
import ShisaClient

let arguments = AppArguments(Array(CommandLine.arguments.dropFirst()))
if arguments == .register {
    signal(SIGALRM, SIG_DFL)
    alarm(15)
}

let agents = BackgroundAgents.bundled()

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data("shisa-app: \(text)\n".utf8))
    exit(1)
}

let appPath = Bundle.main.bundlePath

func runTool(_ executable: String, _ arguments: [String]) {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    let command = ([executable] + arguments).joined(separator: " ")
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        fail("\(command) failed: \(error)")
    }
    guard process.terminationStatus == 0 else { fail("\(command) exited with \(process.terminationStatus)") }
}

func pingDaemon() -> Never {
    do {
        let report = try DaemonClient.installedReport(timeout: 10)
        print("hello and status from the installed daemon: mounted \(report.mounted), gate mode \(report.gateMode.rawValue)")
    } catch let error as ClientError {
        fail("status failed: \(error.message)")
    } catch {
        fail("status failed: \(error)")
    }
    exit(0)
}

@MainActor func runApp(_ target: OpenTarget) -> Never {
    let origin = LaunchOrigin.current
    if origin != .agent && target != .wake { report(agents.registerMissing()) }
    let plan = CopyPlan(origin: origin, agentEnabled: agents.app.state == .enabled, target: target)
    let delegate = AppDelegate(plan: plan, agents: agents)
    NSApplication.shared.delegate = delegate
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.run()
    exit(0)
}

if let target = arguments.flatMap(OpenTarget.init) { runApp(target) }

switch arguments {
case .register:
    let outcomes = agents.register { outcome in
        report(outcome)
        let state = outcome.state == .requiresApproval ? "requiresApproval" : (outcome.succeeded ? "enabled" : "failed")
        FileHandle.standardOutput.write(Data("register-result\t\(outcome.label)\t\(state)\n".utf8))
    }
    exit(outcomes.succeeded ? 0 : 1)
case .unregister:
    let outcomes = agents.unregister(startedByApp: startedByApp())
    report(outcomes)
    guard outcomes.daemon.succeeded else { exit(1) }
    runTool(ModuleRegistration.pluginkit, ["-r", ModuleRegistration.modulePath(app: appPath)])
    exit(outcomes.succeeded ? 0 : 1)
case .unregisterAgents:
    let outcomes = agents.unregister(startedByApp: false)
    report(outcomes)
    exit(outcomes.succeeded ? 0 : 1)
case .unregisterApp:
    let outcome = agents.unregisterApp()
    report(outcome)
    exit(outcome.succeeded ? 0 : 1)
case .status:
    print(agents.daemon.state.name)
    exit(agents.daemon.state == .enabled ? 0 : 1)
case .ping:
    pingDaemon()
case .uninstallRoot:
    RootPart.askAndRun()
case .probeUpdates:
    runUpdateProbe()
case .updateStatus:
    printUpdateStatus()
case .menuBar, .window, .setup, .checkUpdates, nil:
    FileHandle.standardError.write(Data("\(AppArguments.usage)\n".utf8))
    exit(64)
}
