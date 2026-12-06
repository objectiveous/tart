import Cirruslabs_TartGuestAgent_Grpc_Swift
import Foundation
import GRPC
import Virtualization

/// Entry point for the `tart` CLI executable target.
public enum TartCLI {
  public static func main() {
    Root.main()
  }
}

/// Public snapshot of a Tart VM's on-disk configuration.
public struct TartLibraryVMConfig: Sendable, Equatable {
  public let cpuCount: Int
  public let memorySizeBytes: UInt64
  public let displayWidth: Int
  public let displayHeight: Int
  public let displayUnit: String?
  public let macAddress: String
  public let os: String
  public let diskSizeBytes: UInt64?

  public init(
    cpuCount: Int,
    memorySizeBytes: UInt64,
    displayWidth: Int,
    displayHeight: Int,
    displayUnit: String?,
    macAddress: String,
    os: String,
    diskSizeBytes: UInt64?
  ) {
    self.cpuCount = cpuCount
    self.memorySizeBytes = memorySizeBytes
    self.displayWidth = displayWidth
    self.displayHeight = displayHeight
    self.displayUnit = displayUnit
    self.macAddress = macAddress
    self.os = os
    self.diskSizeBytes = diskSizeBytes
  }
}

/// Public runtime state of a local Tart VM.
public enum TartLibraryVMState: String, Sendable, Equatable {
  case running
  case suspended
  case stopped
}

/// Public VirtioFS directory share descriptor for in-process VM launches.
public struct TartLibraryDirectoryShare: Sendable, Equatable {
  public let tag: String
  public let hostPath: URL
  public let readOnly: Bool

  public init(tag: String, hostPath: URL, readOnly: Bool = true) {
    self.tag = tag
    self.hostPath = hostPath
    self.readOnly = readOnly
  }
}

/// Public result from a guest-agent command execution.
public struct TartLibraryExecResult: Sendable, Equatable {
  public let exitCode: Int32
  public let stdout: Data
  public let stderr: Data

  public init(exitCode: Int32, stdout: Data, stderr: Data) {
    self.exitCode = exitCode
    self.stdout = stdout
    self.stderr = stderr
  }
}

/// Narrow in-process library surface over upstream Tart's core storage, VM,
/// control socket, and guest-agent implementations.
public enum TartLibrary {
  public static var version: String {
    CI.version
  }

  public static func homeDirectory() throws -> URL {
    try Config().tartHomeDir
  }

  public static func cacheDirectory() throws -> URL {
    try Config().tartCacheDir
  }

  public static func listLocalVMNames() throws -> [String] {
    try VMStorageLocal().list().map { $0.0 }.sorted()
  }

  public static func vmExists(name: String) throws -> Bool {
    try VMStorageLocal().exists(name)
  }

  public static func vmDirectoryURL(name: String) throws -> URL {
    try VMStorageLocal().open(name).baseURL
  }

  public static func controlSocketURL(name: String) throws -> URL {
    try VMStorageLocal().open(name).controlSocketURL
  }

  public static func isOCICached(reference: String) throws -> Bool {
    let remoteName = try RemoteName(reference)
    return try VMStorageOCI().exists(remoteName)
  }

  public static func vmState(name: String) throws -> TartLibraryVMState {
    let vmDir = try VMStorageLocal().open(name)
    switch try vmDir.state() {
    case .Running:
      return .running
    case .Suspended:
      return .suspended
    case .Stopped:
      return .stopped
    }
  }

  public static func runningVMNames() throws -> [String] {
    try VMStorageLocal().list().compactMap { name, vmDir in
      (try? vmDir.running()) == true ? name : nil
    }.sorted()
  }

  public static func readConfig(name: String) throws -> TartLibraryVMConfig {
    let vmDir = try VMStorageLocal().open(name)
    let config = try InProcessSessionRegistry.shared.config(for: vmDir) ?? VMConfig(fromURL: vmDir.configURL)
    let diskBytes = (try? vmDir.diskURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64($0) }
    return TartLibraryVMConfig(
      cpuCount: config.cpuCount,
      memorySizeBytes: config.memorySize,
      displayWidth: config.display.width,
      displayHeight: config.display.height,
      displayUnit: config.display.unit?.rawValue,
      macAddress: config.macAddress.string,
      os: config.os.rawValue,
      diskSizeBytes: diskBytes
    )
  }

  public static func clone(source: String, destination: String, overwrite: Bool = false) async throws {
    var args = [source, destination]
    if overwrite {
      args.append("--overwrite")
    }
    let command = try Clone.parse(args)
    try await command.run()
  }

  public static func set(
    name: String,
    cpu: UInt16? = nil,
    memoryMB: UInt64? = nil,
    display: String? = nil,
    displayRefit: Bool? = nil
  ) async throws {
    let vmDir = try VMStorageLocal().open(name)
    if InProcessSessionRegistry.shared.contains(vmDir) {
      throw RuntimeError.VMIsRunning(name)
    }

    var args = [name]
    if let cpu {
      args.append(contentsOf: ["--cpu", String(cpu)])
    }
    if let memoryMB {
      args.append(contentsOf: ["--memory", String(memoryMB)])
    }
    if let display {
      args.append(contentsOf: ["--display", display])
    }
    if let displayRefit {
      args.append(displayRefit ? "--display-refit" : "--no-display-refit")
    }
    let command = try Set.parse(args)
    try await command.run()
  }

  public static func delete(name: String) throws {
    try VMStorageLocal().delete(name)
  }

  public static func stop(name: String, timeoutSeconds: UInt64 = 30) async throws {
    if let vmDir = try? VMStorageLocal().open(name),
       let stopHandler = InProcessSessionRegistry.shared.stopHandler(for: vmDir) {
      try await stopHandler()
      return
    }
    let command = try Stop.parse([name, "--timeout", String(timeoutSeconds)])
    try await command.run()
  }

  public static func resolveIP(name: String, waitSeconds: UInt16 = 0) async throws -> String? {
    let vmDir = try VMStorageLocal().open(name)
    let vmConfig = try InProcessSessionRegistry.shared.config(for: vmDir) ?? VMConfig(fromURL: vmDir.configURL)
    guard let macAddress = MACAddress(fromString: vmConfig.macAddress.string) else {
      return nil
    }
    let controlSocketURL = InProcessSessionRegistry.shared.controlSocketURL(for: vmDir) ?? vmDir.controlSocketURL
    return try await IP.resolveIP(
      macAddress,
      resolutionStrategy: .dhcp,
      secondsToWait: waitSeconds,
      controlSocketURL: controlSocketURL
    )?.debugDescription
  }

  public static func exec(
    name: String,
    command: String,
    args: [String] = []
  ) async throws -> TartLibraryExecResult {
    let vmDir = try VMStorageLocal().open(name)
    if try !vmDir.running() {
      throw RuntimeError.VMNotRunning(name)
    }
    let controlSocketURL = InProcessSessionRegistry.shared.controlSocketURL(for: vmDir) ?? vmDir.controlSocketURL
    return try await withShortUnixSocketPath(for: controlSocketURL) { socketPath in
      try await withGuestAgentChannel(unixDomainSocketPath: socketPath) { channel in
        let client = AgentAsyncClient(channel: channel)
        let call = client.makeExecCall()
        try await call.requestStream.send(.with {
          $0.type = .command(.with {
            $0.name = command
            $0.args = args
            $0.interactive = false
            $0.tty = false
          })
        })
        call.requestStream.finish()

        var stdout = Data()
        var stderr = Data()
        var exitCode: Int32 = 0
        for try await response in call.responseStream {
          switch response.type {
          case .standardOutput(let ioChunk):
            stdout.append(ioChunk.data)
          case .standardError(let ioChunk):
            stderr.append(ioChunk.data)
          case .exit(let exit):
            exitCode = exit.code
          default:
            break
          }
        }
        return TartLibraryExecResult(exitCode: exitCode, stdout: stdout, stderr: stderr)
      }
    }
  }
}

/// Thread-safe registry of Tart VMs currently locked and hosted in-process via `TartVMSession`.
///
/// POSIX `fcntl(2)` advisory locks are per-process, not per-file-descriptor:
/// - `fcntl(F_GETLK)` from the same process always reports `l_pid == 0` (unlocked).
/// - Opening and closing ANY file descriptor to `config.json` in the same process
///   silently releases ALL `fcntl` locks held by this process on that inode.
///
/// Checking this registry first lets `VMDirectory.running()`, `VMDirectory.state()`,
/// `TartLibrary.exec`, `TartLibrary.vmState`, `TartLibrary.runningVMNames`,
/// `TartLibrary.readConfig`, `TartLibrary.resolveIP`, `VMDirectory.macAddress()`,
/// and destructive operations (`delete`, `resizeDisk`, `rename`, `replace`, `set`)
/// recognize in-process sessions without opening or closing `config.json`.
final class InProcessSessionRegistry: @unchecked Sendable {
  struct Entry {
    let token: UUID
    let config: VMConfig
    let controlSocketURL: URL
    let stopHandler: (@Sendable () async throws -> Void)?
  }

  static let shared = InProcessSessionRegistry()

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]

  private init() {}

  static func canonicalKey(for vmDir: VMDirectory) -> String {
    vmDir.baseURL.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
  }

  @discardableResult
  func register(
    _ vmDir: VMDirectory,
    config: VMConfig,
    controlSocketURL: URL? = nil,
    stopHandler: (@Sendable () async throws -> Void)? = nil
  ) -> UUID? {
    let key = Self.canonicalKey(for: vmDir)
    let token = UUID()
    return lock.withLock {
      guard entries[key] == nil else {
        return nil
      }
      entries[key] = Entry(
        token: token,
        config: config,
        controlSocketURL: controlSocketURL ?? vmDir.controlSocketURL,
        stopHandler: stopHandler
      )
      return token
    }
  }

  func setStopHandler(
    _ stopHandler: (@Sendable () async throws -> Void)?,
    for vmDir: VMDirectory,
    token: UUID
  ) {
    let key = Self.canonicalKey(for: vmDir)
    lock.withLock {
      guard let existing = entries[key], existing.token == token else {
        return
      }
      entries[key] = Entry(
        token: existing.token,
        config: existing.config,
        controlSocketURL: existing.controlSocketURL,
        stopHandler: stopHandler
      )
    }
  }

  func unregister(_ vmDir: VMDirectory, token: UUID) {
    let key = Self.canonicalKey(for: vmDir)
    lock.withLock {
      if entries[key]?.token == token {
        entries.removeValue(forKey: key)
      }
    }
  }

  func contains(_ vmDir: VMDirectory) -> Bool {
    let key = Self.canonicalKey(for: vmDir)
    return lock.withLock {
      entries[key] != nil
    }
  }

  func config(for vmDir: VMDirectory) -> VMConfig? {
    let key = Self.canonicalKey(for: vmDir)
    return lock.withLock {
      entries[key]?.config
    }
  }

  func controlSocketURL(for vmDir: VMDirectory) -> URL? {
    let key = Self.canonicalKey(for: vmDir)
    return lock.withLock {
      entries[key]?.controlSocketURL
    }
  }

  func stopHandler(for vmDir: VMDirectory) -> (@Sendable () async throws -> Void)? {
    let key = Self.canonicalKey(for: vmDir)
    return lock.withLock {
      entries[key]?.stopHandler
    }
  }
}

/// Resolves a Unix domain socket path guaranteed to fit within macOS's 104-byte `sun_path`
/// limit without mutating the host process's current working directory.
func withShortUnixSocketPath<T>(
  for socketURL: URL,
  _ body: (String) async throws -> T
) async throws -> T {
  let fullPath = socketURL.absoluteURL.path(percentEncoded: false)
  if fullPath.utf8.count < 104 {
    return try await body(fullPath)
  }

  let directoryPath = socketURL.deletingLastPathComponent().absoluteURL.path(percentEncoded: false)
  let shortID = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
  let symlinkPath = "/tmp/ts-\(shortID)"
  try FileManager.default.createSymbolicLink(atPath: symlinkPath, withDestinationPath: directoryPath)
  defer {
    try? FileManager.default.removeItem(atPath: symlinkPath)
  }
  let shortSocketPath = "\(symlinkPath)/\(socketURL.lastPathComponent)"
  return try await body(shortSocketPath)
}

/// In-process running Tart VM session exposing the live `VZVirtualMachine`
/// handle for native `VZVirtualMachineView` embedding alongside Tart's own
/// `PIDLock` and `ControlSocket` lifecycle.
@available(macOS 14, *)
@MainActor
public final class TartVMSession {
  public let name: String
  public let virtualMachine: VZVirtualMachine

  private let vmDir: VMDirectory
  private let registrationToken: UUID
  private let vm: VM
  private let lock: PIDLock
  private let controlSocket: ControlSocket?
  private var controlSocketTask: Task<Void, Never>?
  private var isStopped = false

  public init(
    name: String,
    directoryShares: [TartLibraryDirectoryShare] = [],
    audio: Bool = true,
    clipboard: Bool = true,
    readOnly: Bool = false
  ) async throws {
    let vmDir = try VMStorageLocal().open(name)
    guard !InProcessSessionRegistry.shared.contains(vmDir) else {
      throw RuntimeError.VMAlreadyRunning("VM \"\(name)\" is already running!")
    }

    var sharingDevices: [VZDirectorySharingDeviceConfiguration] = []
    if !directoryShares.isEmpty {
      let grouped = Dictionary(grouping: directoryShares, by: \.tag)
      for (tag, entries) in grouped {
        let device = VZVirtioFileSystemDeviceConfiguration(tag: tag)
        if entries.count == 1, let single = entries.first {
          let shared = VZSharedDirectory(url: single.hostPath, readOnly: single.readOnly)
          device.share = VZSingleDirectoryShare(directory: shared)
        } else {
          var dirs: [String: VZSharedDirectory] = [:]
          for entry in entries {
            dirs[entry.hostPath.lastPathComponent] = VZSharedDirectory(
              url: entry.hostPath,
              readOnly: entry.readOnly
            )
          }
          device.share = VZMultipleDirectoryShare(directories: dirs)
        }
        sharingDevices.append(device)
      }
    }

    // Construct VM BEFORE acquiring the fcntl PIDLock on config.json:
    // VM.init reads config.json, and closing any fd on config.json in this
    // process silently releases POSIX fcntl locks held on that inode.
    let vm = try VM(
      vmDir: vmDir,
      network: NetworkShared(),
      directorySharingDevices: sharingDevices,
      audio: audio,
      clipboard: clipboard,
      readOnly: readOnly
    )

    let lock = try vmDir.lock()
    guard try lock.trylock() else {
      throw RuntimeError.VMAlreadyRunning("VM \"\(name)\" is already running!")
    }

    guard let registrationToken = InProcessSessionRegistry.shared.register(
      vmDir,
      config: vm.config,
      controlSocketURL: vmDir.controlSocketURL
    ) else {
      try? lock.unlock()
      throw RuntimeError.VMAlreadyRunning("VM \"\(name)\" is already running!")
    }

    do {
      let controlSocket = try await ControlSocket(
        vmDir.controlSocketURL,
        vm: vm,
        preserveWorkingDirectory: true
      )
      self.name = name
      self.vmDir = vmDir
      self.registrationToken = registrationToken
      self.vm = vm
      self.virtualMachine = vm.virtualMachine
      self.lock = lock
      self.controlSocket = controlSocket

      InProcessSessionRegistry.shared.setStopHandler(
        { [weak self] in
          guard let self else { return }
          try await self.stop()
        },
        for: vmDir,
        token: registrationToken
      )
    } catch {
      InProcessSessionRegistry.shared.unregister(vmDir, token: registrationToken)
      try? lock.unlock()
      throw error
    }
  }

  deinit {
    InProcessSessionRegistry.shared.unregister(vmDir, token: registrationToken)
    try? lock.unlock()
  }

  public func start(recovery: Bool = false, resume: Bool = false) async throws {
    if let controlSocket, controlSocketTask == nil {
      controlSocketTask = Task.detached {
        try? await controlSocket.run()
      }
    }
    try await vm.start(recovery: recovery, resume: resume)
  }

  public func stop() async throws {
    guard !isStopped else { return }
    isStopped = true

    defer {
      controlSocketTask?.cancel()
      controlSocketTask = nil
      InProcessSessionRegistry.shared.unregister(vmDir, token: registrationToken)
      try? lock.unlock()
    }

    var stopError: Error?
    if virtualMachine.canStop {
      do {
        try await virtualMachine.stop()
      } catch {
        stopError = error
      }
    }

    controlSocketTask?.cancel()
    if let controlSocket {
      await controlSocket.shutdown()
    }
    _ = await controlSocketTask?.value
    controlSocketTask = nil

    if let stopError {
      throw stopError
    }
  }
}
