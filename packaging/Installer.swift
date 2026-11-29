import AppKit
import Foundation

private struct Payload: Sendable {
    let source: URL
    let controller: URL

    init() throws {
        guard let resources = Bundle.main.resourceURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        source = resources.appendingPathComponent("Payload", isDirectory: true)
        controller = source.appendingPathComponent("controller", isDirectory: false)
        guard FileManager.default.isExecutableFile(atPath: controller.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: controller.path])
        }
    }

    func command(_ action: String) -> Process {
        let process = Process()
        process.executableURL = controller
        process.arguments = [action, "--source", source.path]
        process.standardInput = FileHandle.nullDevice
        return process
    }

    func install() -> (status: Int32, output: String) {
        let process = command("install")
        let messages = Pipe()
        process.standardOutput = messages
        process.standardError = messages
        do {
            try process.run()
            let output = messages.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (
                process.terminationStatus,
                String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        } catch {
            return (1, error.localizedDescription)
        }
    }
}

@MainActor
private final class Installer: NSObject, NSApplicationDelegate {
    private var progressWindow: NSWindow?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        progressWindow == nil ? .terminateNow : .terminateCancel
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate()

        let payload: Payload
        do {
            payload = try Payload()
        } catch {
            finish(status: 1, output: error.localizedDescription)
            return
        }

        let prompt = NSAlert()
        prompt.messageText = "Установить AirPlay Volume Bridge?"
        prompt.informativeText =
            "Установщик настроит AirPlay для твоей учётной записи. "
            + "Приёмник будет запускаться при входе, если автозапуск не был отключён ранее."
        prompt.addButton(withTitle: "Установить")
        prompt.addButton(withTitle: "Отмена").keyEquivalent = "\u{1b}"
        guard prompt.runModal() == .alertFirstButtonReturn else {
            NSApp.terminate(nil)
            return
        }

        showProgress()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = payload.install()
            DispatchQueue.main.async {
                self?.finish(status: result.status, output: result.output)
            }
        }
    }

    private func showProgress() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 370, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "AirPlay Volume Bridge"
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.startAnimation(nil)
        let label = NSTextField(labelWithString: "Устанавливаю приёмник AirPlay…")
        let row = NSStackView(views: [indicator, label])
        row.alignment = .centerY
        row.spacing = 14
        row.translatesAutoresizingMaskIntoConstraints = false
        if let content = window.contentView {
            content.addSubview(row)
            NSLayoutConstraint.activate([
                row.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                row.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            ])
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        progressWindow = window
    }

    private func finish(status: Int32, output: String) {
        progressWindow?.orderOut(nil)
        progressWindow = nil

        let result = NSAlert()
        result.alertStyle = status == 0 ? .informational : .critical
        result.messageText = status == 0 ? "Установка завершена" : "Установка не завершилась"
        if status == 0 {
            result.informativeText = output
        } else {
            let prefix = "Код ошибки: \(status)"
            result.informativeText = output.isEmpty ? prefix : prefix + "\n\n" + output
        }
        result.addButton(withTitle: "Закрыть")
        result.runModal()
        NSApp.terminate(nil)
    }
}

if CommandLine.arguments.dropFirst().contains("--verify-payload") {
    do {
        let process = try Payload().command("verify")
        try process.run()
        process.waitUntilExit()
        exit(process.terminationStatus)
    } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit(1)
    }
}

let app = NSApplication.shared
private let installer = Installer()
app.delegate = installer
app.setActivationPolicy(.regular)
app.run()
