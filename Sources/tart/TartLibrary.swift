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
    let config = try VMConfig(fromURL: vmDir.configURL)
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
    var command = try Clone.parse(args)
    try await command.run()
  }

  public static func set(
    name: String,
    cpu: UInt16? = nil,
    memoryMB: UInt64? = nil,
    display: String? = nil,
    displayRefit: Bool? = nil
  ) async throws {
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
    let command = try Stop.parse([name, "--timeout", String(timeoutSeconds)])
    try await command.run()
  }

  public static func resolveIP(name: String, waitSeconds: UInt16 = 0) async throws -> String? {
    let vmDir = try VMStorageLocal().open(name)
    let vmConfig = try VMConfig(fromURL: vmDir.configURL)
    guard let macAddress = MACAddress(fromString: vmConfig.macAddress.string) else {
      return nil
    }
    return try await IP.resolveIP(
      macAddress,
      resolutionStrategy: .dhcp,
      secondsToWait: waitSeconds,
      controlSocketURL: vmDir.controlSocketURL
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
    let socketPath = vmDir.controlSocketURL.path(percentEncoded: false)
    return try await withGuestAgentChannel(unixDomainSocketPath: socketPath) { channel in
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

/// In-process running Tart VM session exposing the live `VZVirtualMachine`
/// handle for native `VZVirtualMachineView` embedding alongside Tart's own
/// `PIDLock` and `ControlSocket` lifecycle.
@available(macOS 14, *)
@MainActor
public final class TartVMSession {
  public let name: String
  public let virtualMachine: VZVirtualMachine

  private let vm: VM
  private let lock: PIDLock
  private let controlSocket: ControlSocket?
  private var controlSocketTask: Task<Void, Never>?

  public init(
    name: String,
    directoryShares: [TartLibraryDirectoryShare] = [],
    audio: Bool = true,
    clipboard: Bool = true,
    readOnly: Bool = false
  ) async throws {
    let vmDir = try VMStorageLocal().open(name)
    let lock = try vmDir.lock()
    guard try lock.trylock() else {
      throw RuntimeError.VMAlreadyRunning(name)
    }

    do {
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

      let vm = try VM(
        vmDir: vmDir,
        network: NetworkShared(),
        directorySharingDevices: sharingDevices,
        audio: audio,
        clipboard: clipboard,
        readOnly: readOnly
      )

      let controlSocket = try await ControlSocket(vmDir.controlSocketURL)
      self.name = name
      self.vm = vm
      self.virtualMachine = vm.virtualMachine
      self.lock = lock
      self.controlSocket = controlSocket
    } catch {
      try? lock.unlock()
      throw error
    }
  }

  public func start(recovery: Bool = false, resume: Bool = false) async throws {
    if let controlSocket {
      controlSocketTask = Task.detached {
        try? await controlSocket.run()
      }
    }
    try await vm.start(recovery: recovery, resume: resume)
  }

  public func stop() async throws {
    defer {
      controlSocketTask?.cancel()
      controlSocketTask = nil
      try? lock.unlock()
    }
    if virtualMachine.canStop {
      try await virtualMachine.stop()
    }
  }
}
