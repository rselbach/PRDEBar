import Darwin
import Foundation
import ProcessSupport

@MainActor
final class OwnedProcess {
  let pid: pid_t
  let command: Command
  private(set) var exitStatus: Int32?

  private var terminal: FileHandle?
  private var promptBuffer = Data()
  private var approvedSessionAccess = false

  private static let maxDrainBytesPerPoll = 512 * 1024
  private static let maxPromptBufferBytes = 16 * 1024
  private static let sessionAccessResponse = Array("yes\r".utf8)
  private static let sessionAccessPromptFragments = [
    "You are currently missing required Doormat groups necessary for PRDE.",
    "Would you like to automatically request \"session\" access to the pedp_remote_dev AWS account?",
    "(Type 'yes' to confirm)",
  ]

  init(command: Command, environment: [String: String]) throws {
    self.command = command
    let arguments = [command.executable] + command.arguments
    let variables = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    let argv = arguments.map { strdup($0) }
    let envp = variables.map { strdup($0) }
    defer {
      for value in argv + envp { free(value) }
    }
    guard argv.allSatisfy({ $0 != nil }), envp.allSatisfy({ $0 != nil }) else {
      throw ConnectionFailure("Not enough memory to launch hcloud.")
    }
    var child: pid_t = 0
    var master: Int32 = -1
    let error = prde_spawn(command.executable, argv + [nil], envp + [nil], &child, &master)
    guard error == 0 else {
      throw ConnectionFailure(
        "Could not launch hcloud: \(String(cString: strerror(error))). Check that hcloud is installed and executable."
      )
    }
    pid = child
    terminal = FileHandle(fileDescriptor: master, closeOnDealloc: true)
  }

  func pollExit() throws -> Int32? {
    if let exitStatus { return exitStatus }
    try drainTerminal()
    var status: Int32 = 0
    let result = waitpid(pid, &status, WNOHANG)
    if result == pid {
      exitStatus = status
      closeTerminal()
      return status
    }
    if result == -1 && errno != EINTR {
      throw ConnectionFailure(
        "Could not read hcloud process status: \(String(cString: strerror(errno))).")
    }
    return nil
  }

  var groupExists: Bool {
    kill(-pid, 0) == 0 || errno == EPERM
  }

  func signal(_ signal: Int32) throws {
    guard kill(-pid, signal) == 0 || errno == ESRCH else {
      throw ConnectionFailure(
        "Could not stop the owned hcloud process group \(pid): \(String(cString: strerror(errno))). Try Stop PRDE again."
      )
    }
  }

  func ownsListener(port: UInt16) -> Bool {
    prde_group_listens(pid, port) == 1
  }

  func exitFailure(status: Int32) -> ConnectionFailure {
    let signal = status & 0x7f
    let reason = signal == 0 ? "status \((status >> 8) & 0xff)" : "signal \(signal)"
    let invocation = (["hcloud"] + command.arguments).joined(separator: " ")
    return ConnectionFailure(
      "\(invocation) exited with \(reason). Check your hcloud/Doormat login and conflicting local connections in Terminal. Run that command there for diagnostics. PRDEBar does not save or log CLI output."
    )
  }

  private func drainTerminal() throws {
    guard let terminal else { return }
    let fd = terminal.fileDescriptor
    var chunk = [UInt8](repeating: 0, count: 4096)
    var drained = 0
    var receivedPromptBytes = false
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(25))
    while drained < Self.maxDrainBytesPerPoll, ContinuousClock.now < deadline {
      let count = chunk.withUnsafeMutableBytes { raw in
        Darwin.read(fd, raw.baseAddress, raw.count)
      }
      if count > 0 {
        drained += count
        if !approvedSessionAccess {
          appendPromptBytes(chunk.prefix(count))
          receivedPromptBytes = true
        }
        continue
      }
      if count == 0 {
        closeTerminal()
        return
      }
      let error = errno
      if error == EINTR { continue }
      if error == EAGAIN || error == EWOULDBLOCK {
        // Briefly wait for a bursting writer so the small PTY buffer does not throttle output.
        guard drained > 0, ContinuousClock.now < deadline else { break }
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&event, 1, 2)
        if ready > 0 { continue }
        if ready == 0 { break }
        let pollError = errno
        if pollError == EINTR { continue }
        throw ConnectionFailure(
          "Could not poll hcloud terminal output: \(String(cString: strerror(pollError))).")
      }
      if error == EIO {
        closeTerminal()
        return
      }
      throw ConnectionFailure(
        "Could not read hcloud terminal output: \(String(cString: strerror(error))).")
    }
    if receivedPromptBytes, !approvedSessionAccess {
      if Self.matchesSessionAccessPrompt(Self.strippingANSICSI(promptBuffer)) {
        try approveSessionAccess()
      }
    }
  }

  private func appendPromptBytes(_ bytes: ArraySlice<UInt8>) {
    promptBuffer.append(contentsOf: bytes)
    if promptBuffer.count > Self.maxPromptBufferBytes {
      promptBuffer = Data(promptBuffer.suffix(Self.maxPromptBufferBytes))
    }
  }

  private func approveSessionAccess() throws {
    guard let terminal else { return }
    let fd = terminal.fileDescriptor
    let response = Self.sessionAccessResponse
    var written = 0
    while written < response.count {
      let count = response.withUnsafeBytes { raw in
        Darwin.write(fd, raw.baseAddress?.advanced(by: written), response.count - written)
      }
      if count > 0 {
        written += count
        continue
      }
      let error = count == 0 ? EIO : errno
      if error == EINTR { continue }
      if error == EIO {
        closeTerminal()
        return
      }
      if error == EAGAIN || error == EWOULDBLOCK {
        var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&event, 1, 50)
        if ready > 0 { continue }
        let pollError = ready == -1 ? errno : error
        if ready == -1 && pollError == EINTR { continue }
        throw ConnectionFailure(
          "Could not approve the hcloud PRDE session access prompt: \(String(cString: strerror(pollError)))."
        )
      }
      throw ConnectionFailure(
        "Could not approve the hcloud PRDE session access prompt: \(String(cString: strerror(error)))."
      )
    }
    approvedSessionAccess = true
    promptBuffer.removeAll(keepingCapacity: false)
  }

  private func closeTerminal() {
    terminal = nil
    promptBuffer.removeAll(keepingCapacity: false)
  }

  private static func strippingANSICSI(_ data: Data) -> String {
    String(decoding: data, as: UTF8.self).replacingOccurrences(
      of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
  }

  private static func matchesSessionAccessPrompt(_ text: String) -> Bool {
    var searchStart = text.startIndex
    for fragment in sessionAccessPromptFragments {
      guard let range = text.range(of: fragment, range: searchStart..<text.endIndex) else {
        return false
      }
      searchStart = range.upperBound
    }
    return true
  }
}
