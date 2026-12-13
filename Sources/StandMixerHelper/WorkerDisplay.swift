import Darwin
import Foundation

/// A streaming filter inside the host's one tracked shell job. EOF follows the
/// actual worker, so no process lookup, polling or detached viewer is required.
enum WorkerDisplay {
    static func run(_ arguments: [String]) -> Int32 {
        let full = arguments.last == "--full"
        let args = full ? Array(arguments.dropLast()) : arguments
        guard let provider = args.first, (provider == "codex" && args.count == 2) ||
                (provider == "claude" && args.count == 3) else {
            fputs("Usage: standmixer worker-display codex|claude transcript [claude-result] [--full]\n", stderr)
            return 2
        }
        do {
            let transcript = try create(args[1])
            defer { try? transcript.close() }
            let result = provider == "claude" ? try create(args[2]) : nil
            defer { try? result?.close() }
            var display = WorkerEvents(full: full)
            while let line = readLine(strippingNewline: false) {
                let data = Data(line.utf8)
                try transcript.write(contentsOf: data)
                guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    display.invalid = true
                    continue
                }
                if provider == "claude", event["type"] as? String == "result" {
                    try result?.write(contentsOf: data)
                }
                display.receive(event, claude: provider == "claude")
            }
            guard display.completed, !display.failed, !display.invalid else {
                fputs("StandMixer: worker failed or returned an incomplete event stream. Check the private transcript and job diagnostics.\n", stderr)
                return 1
            }
            return 0
        } catch {
            fputs("StandMixer: could not create or write the private job files. Use fresh paths for each run.\n", stderr)
            return 1
        }
    }

    private static func create(_ path: String) throws -> FileHandle {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

private struct WorkerEvents {
    let full: Bool
    var invalid = false
    var failed = false
    var completed = false
    private(set) var commands = 0
    private(set) var lastMessage = ""

    private func emit(_ text: String) {
        let clean = text.unicodeScalars.filter { $0 == "\n" || !CharacterSet.controlCharacters.contains($0) }
        print(String(String.UnicodeScalarView(clean)))
        fflush(stdout)
    }

    private mutating func command(_ value: String) {
        commands += 1
        if full { emit("$ " + value) }
        else if commands.isMultiple(of: 25) { emit("· \(commands) commands so far") }
    }

    private mutating func message(_ value: String) {
        guard !value.isEmpty else { return }
        lastMessage = value
        emit(value)
    }

    mutating func receive(_ event: [String: Any], claude: Bool) {
        let type = event["type"] as? String ?? ""
        let item = event["item"] as? [String: Any] ?? [:]
        let kind = item["type"] as? String ?? ""
        if type == "error" || type == "turn.failed" || kind == "error" {
            let error = event["error"] as? [String: Any]
            let detail = event["message"] ?? item["message"] ?? error?["message"]
            emit("⚠ " + String((detail as? String ?? "Worker error").prefix(500)))
            if type == "turn.failed" { failed = true }
        } else if claude {
            if type == "result" {
                completed = true
                failed = event["is_error"] as? Bool == true || event["subtype"] as? String != "success"
                let text = event["result"] as? String ?? ""
                if text != lastMessage { message(text) }
                if failed { emit("⚠ Claude reported a failed job.") }
            } else if type == "assistant" || type == "user" {
                let body = event["message"] as? [String: Any]
                for block in body?["content"] as? [[String: Any]] ?? [] {
                    if block["is_error"] as? Bool == true { emit("⚠ Tool failed") }
                    guard type == "assistant" else { continue }
                    if block["type"] as? String == "text" { message(block["text"] as? String ?? "") }
                    guard block["type"] as? String == "tool_use", let input = block["input"] as? [String: Any] else { continue }
                    switch block["name"] as? String {
                    case "Bash": command(input["command"] as? String ?? "")
                    case "Edit", "Write", "MultiEdit", "NotebookEdit":
                        if let path = (input["file_path"] ?? input["notebook_path"]) as? String {
                            emit("✎ Editing " + (path as NSString).lastPathComponent)
                        }
                    default: break
                    }
                }
            }
        } else if type == "turn.completed" {
            completed = true
            if let usage = event["usage"] as? [String: Any], let input = usage["input_tokens"] as? Int,
               let output = usage["output_tokens"] as? Int {
                emit("· Turn complete · \(input) input tokens · \(output) output tokens")
            }
        } else if type == "turn.started" {
            completed = false
        } else if type == "item.started", kind == "command_execution" {
            command(item["command"] as? String ?? "")
        } else if type == "item.completed" {
            switch kind {
            case "agent_message", "assistant_message": message(item["text"] as? String ?? "")
            case "file_change", "patch":
                for change in item["changes"] as? [[String: Any]] ?? [] {
                    if let path = change["path"] as? String { emit("✎ " + (path as NSString).lastPathComponent) }
                }
            case "command_execution":
                if let code = item["exit_code"] as? Int, code != 0 { emit("⚠ Command exited \(code)") }
            default: break
            }
        }
    }
}
