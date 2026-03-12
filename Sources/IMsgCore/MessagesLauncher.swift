import Foundation

/// Manages Messages.app lifecycle for DYLD injection
public final class MessagesLauncher: @unchecked Sendable {
  public static let shared = MessagesLauncher()

  // Unix socket IPC path (must match the path in IMsgInjected.m)
  // The dylib uses NSHomeDirectory() which resolves to the container path
  // But from outside we need to use the real home + container path
  private var socketPath: String {
    let containerPath =
      NSHomeDirectory() + "/Library/Containers/com.apple.MobileSMS/Data"
    return containerPath + "/.imsg-plus.sock"
  }

  private var lockFile: String {
    let containerPath =
      NSHomeDirectory() + "/Library/Containers/com.apple.MobileSMS/Data"
    return containerPath + "/.imsg-plus-ready"
  }

  private let messagesAppPath = "/System/Applications/Messages.app/Contents/MacOS/Messages"
  private let queue = DispatchQueue(label: "imsg.messages.launcher")
  private let lock = NSLock()

  /// Path to the dylib to inject
  public var dylibPath: String = ".build/release/imsg-plus-helper.dylib"

  private init() {
    // Look for dylib in multiple locations
    let possiblePaths = [
      ".build/release/imsg-plus-helper.dylib",
      ".build/debug/imsg-plus-helper.dylib",
      "/usr/local/lib/imsg-plus-helper.dylib",
      Bundle.main.bundlePath + "/../imsg-plus-helper.dylib",
    ]

    for path in possiblePaths {
      if FileManager.default.fileExists(atPath: path) {
        self.dylibPath = path
        break
      }
    }
  }

  /// Check if Messages.app is running with our dylib (lock file exists)
  public func isInjectedAndReady() -> Bool {
    // Check if lock file exists
    guard FileManager.default.fileExists(atPath: lockFile) else {
      return false
    }

    // Try to ping
    do {
      let response = try sendCommandSync(action: "ping", params: [:])
      return response["success"] as? Bool == true
    } catch {
      return false
    }
  }

  /// Ensure Messages.app is running with our dylib injected
  public func ensureRunning() throws {
    if isInjectedAndReady() {
      return
    }

    // Check if dylib exists
    guard FileManager.default.fileExists(atPath: dylibPath) else {
      throw MessagesLauncherError.dylibNotFound(dylibPath)
    }

    // Kill existing Messages.app if running
    killMessages()

    // Wait for Messages to fully terminate and clean up files
    Thread.sleep(forTimeInterval: 1.0)

    // Clean up old IPC socket and lock file
    try? FileManager.default.removeItem(atPath: socketPath)
    try? FileManager.default.removeItem(atPath: lockFile)

    // Launch Messages.app with dylib injection
    try launchWithInjection()

    // Wait for server to become available
    try waitForReady(timeout: 15.0)
  }

  /// Kill Messages.app if running
  public func killMessages() {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
    task.arguments = ["Messages"]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice

    try? task.run()
    task.waitUntilExit()
  }

  /// Launch Messages.app with DYLD_INSERT_LIBRARIES
  private func launchWithInjection() throws {
    let absoluteDylibPath =
      dylibPath.hasPrefix("/")
      ? dylibPath
      : FileManager.default.currentDirectoryPath + "/" + dylibPath

    // Verify dylib exists at absolute path
    guard FileManager.default.fileExists(atPath: absoluteDylibPath) else {
      throw MessagesLauncherError.dylibNotFound(absoluteDylibPath)
    }

    let task = Process()
    task.executableURL = URL(fileURLWithPath: messagesAppPath)

    // Set environment for dylib injection
    var environment = ProcessInfo.processInfo.environment
    environment["DYLD_INSERT_LIBRARIES"] = absoluteDylibPath
    task.environment = environment

    // Don't wait for the process (it runs in background)
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice

    do {
      try task.run()
    } catch {
      throw MessagesLauncherError.launchFailed(error.localizedDescription)
    }
  }

  /// Wait for lock file to appear
  private func waitForReady(timeout: TimeInterval) throws {
    let deadline = Date().addingTimeInterval(timeout)

    while Date() < deadline {
      if FileManager.default.fileExists(atPath: lockFile) {
        // Give it a moment to fully initialize
        Thread.sleep(forTimeInterval: 0.5)
        return
      }
      Thread.sleep(forTimeInterval: 0.5)
    }

    throw MessagesLauncherError.socketTimeout
  }

  /// Send a command synchronously via Unix domain socket
  private func sendCommandSync(action: String, params: [String: Any]) throws -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }

    // Build command
    let command: [String: Any] = [
      "id": Int(Date().timeIntervalSince1970 * 1000),
      "action": action,
      "params": params,
    ]

    let jsonData = try JSONSerialization.data(withJSONObject: command, options: [])

    // Connect to Unix socket
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw MessagesLauncherError.socketError("Failed to create socket: \(String(cString: strerror(errno)))")
    }
    defer { close(fd) }

    // Set timeout
    var tv = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    // Connect
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = socketPath.utf8CString
    guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
      throw MessagesLauncherError.socketError("Socket path too long")
    }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
      pathBytes.withUnsafeBufferPointer { buf in
        memcpy(ptr, buf.baseAddress!, buf.count)
      }
    }

    let connectResult = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard connectResult == 0 else {
      throw MessagesLauncherError.socketError("Failed to connect: \(String(cString: strerror(errno)))")
    }

    // Send command JSON + newline
    var toSend = jsonData
    toSend.append(contentsOf: [0x0a])  // newline
    let written = toSend.withUnsafeBytes { buf in
      send(fd, buf.baseAddress!, buf.count, 0)
    }
    guard written == toSend.count else {
      throw MessagesLauncherError.socketError("Failed to send command")
    }

    // Read response (until newline or connection close)
    var responseData = Data()
    var readBuf = [UInt8](repeating: 0, count: 4096)
    while true {
      let n = recv(fd, &readBuf, readBuf.count, 0)
      if n <= 0 { break }
      responseData.append(contentsOf: readBuf[..<n])
      if readBuf[..<n].contains(0x0a) { break }
    }

    guard !responseData.isEmpty else {
      throw MessagesLauncherError.socketError("Empty response from helper")
    }

    // Parse response JSON
    guard
      let response = try? JSONSerialization.jsonObject(with: responseData, options: [])
        as? [String: Any]
    else {
      throw MessagesLauncherError.invalidResponse
    }

    return response
  }

  /// Send a command asynchronously
  public func sendCommand(action: String, params: [String: Any]) async throws -> [String: Any] {
    // Ensure Messages.app is running with injection
    try ensureRunning()

    // Run synchronous command on the serial queue
    return try await withCheckedThrowingContinuation { continuation in
      // Use nonisolated(unsafe) to cross the sendability boundary for [String: Any]
      nonisolated(unsafe) let capturedParams = params
      queue.async {
        do {
          let response = try self.sendCommandSync(action: action, params: capturedParams)
          continuation.resume(returning: response)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }
}

public enum MessagesLauncherError: Error, CustomStringConvertible {
  case dylibNotFound(String)
  case launchFailed(String)
  case socketTimeout
  case socketError(String)
  case invalidResponse

  public var description: String {
    switch self {
    case .dylibNotFound(let path):
      return
        "imsg-plus-helper.dylib not found at \(path). Build with: make build-dylib"
    case .launchFailed(let reason):
      return "Failed to launch Messages.app: \(reason)"
    case .socketTimeout:
      return
        "Timeout waiting for Messages.app to initialize. Ensure SIP is disabled and Messages.app has necessary permissions."
    case .socketError(let reason):
      return "IPC error: \(reason)"
    case .invalidResponse:
      return "Invalid response from Messages.app helper"
    }
  }
}
