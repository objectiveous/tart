import Cirruslabs_TartGuestAgent_Apple_Swift
import Cirruslabs_TartGuestAgent_Grpc_Swift
import Foundation
import GRPC
import NIO
import Virtualization
import XCTest
@testable import TartCore

@available(macOS 14, *)
final class InProcessSessionTests: XCTestCase {
  func testVersionConsoleDeviceAdvertisesSemverTartVersionForGuestAgent() {
    let version = CI.version
    XCTAssertNotEqual(version, "SNAPSHOT")
    XCTAssertFalse(version.contains("${"))
    XCTAssertEqual(TartLibrary.version, version)

    let coreVersion = version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? version
    let parts = coreVersion.split(separator: ".").compactMap { Int($0) }
    XCTAssertEqual(parts.count, 3, "Expected MAJOR.MINOR.PATCH semver, got: \(version)")
    XCTAssertGreaterThanOrEqual(parts.first ?? 0, 2, "tart-guest-agent requires Tart major version >= 2, got: \(version)")

    let consoleDevice = VM.makeVersionConsoleDevice()
    XCTAssertEqual(consoleDevice.ports[0]?.name, "tart-version-\(version)")
  }

  func testInProcessRegistryPreservesPIDLockAndReportsRunning() async throws {
    let tempRoot = try makeTempDirectory(prefix: "inproc-lock")
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let vmName = "oneapp-test"
    let vmDir = try createVMFixture(inTartHome: tempRoot, name: vmName, cpu: 4, memoryMB: 4096)

    try withTartHome(tempRoot.path) {
      let config = try VMConfig(fromURL: vmDir.configURL)
      let lock = try vmDir.lock()
      XCTAssertTrue(try lock.trylock())
      defer { try? lock.unlock() }

      let selfPID = getpid()
      XCTAssertEqual(try probeExternalPIDLockOwner(configPath: vmDir.configURL.path), selfPID)

      let token = try XCTUnwrap(
        InProcessSessionRegistry.shared.register(vmDir, config: config, controlSocketURL: vmDir.controlSocketURL)
      )
      defer { InProcessSessionRegistry.shared.unregister(vmDir, token: token) }

      // Registering the same VM directory twice in-process must be rejected.
      XCTAssertNil(
        InProcessSessionRegistry.shared.register(vmDir, config: config, controlSocketURL: vmDir.controlSocketURL)
      )

      // All running/state/config queries must recognize the in-process VM without opening/closing config.json.
      XCTAssertTrue(try vmDir.running())
      XCTAssertEqual(try vmDir.state(), .Running)
      XCTAssertEqual(try TartLibrary.vmState(name: vmName), .running)
      XCTAssertEqual(try TartLibrary.runningVMNames(), [vmName])
      XCTAssertEqual(try TartLibrary.readConfig(name: vmName).cpuCount, 4)
      XCTAssertEqual(try vmDir.macAddress(), config.macAddress.string)

      // Destructive operations must reject an active in-process VM without dropping PIDLock.
      XCTAssertThrowsError(try vmDir.delete()) { error in
        XCTAssertTrue(error.localizedDescription.contains("is running"), "Got: \(error.localizedDescription)")
      }
      XCTAssertThrowsError(try vmDir.resizeDisk(2)) { error in
        XCTAssertTrue(error.localizedDescription.contains("must be stopped"), "Got: \(error.localizedDescription)")
      }
      XCTAssertThrowsError(try VMStorageLocal().rename(vmName, "renamed-vm")) { error in
        XCTAssertTrue(error.localizedDescription.contains("is running"), "Got: \(error.localizedDescription)")
      }

      // Kernel fcntl write lock must still be owned by this process after every query above.
      XCTAssertEqual(try probeExternalPIDLockOwner(configPath: vmDir.configURL.path), selfPID)

      // Unregistering with a mismatched token must not remove the active entry.
      InProcessSessionRegistry.shared.unregister(vmDir, token: UUID())
      XCTAssertTrue(try vmDir.running())

      // Unregistering with the real token and unlocking restores stopped state.
      InProcessSessionRegistry.shared.unregister(vmDir, token: token)
      try lock.unlock()

      XCTAssertEqual(try probeExternalPIDLockOwner(configPath: vmDir.configURL.path), 0)
      XCTAssertFalse(try vmDir.running())
      XCTAssertEqual(try vmDir.state(), .Stopped)
      XCTAssertEqual(try TartLibrary.vmState(name: vmName), .stopped)
      XCTAssertTrue(try TartLibrary.runningVMNames().isEmpty)
    }
  }

  func testTartLibraryExecSucceedsInProcessOverControlSocketWithoutDroppingPIDLock() async throws {
    let tempRoot = try makeTempDirectory(prefix: "inproc-exec-" + String(repeating: "x", count: 40))
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let vmName = "oneapp-test"
    let vmDir = try createVMFixture(inTartHome: tempRoot, name: vmName)
    let originalCWD = FileManager.default.currentDirectoryPath
    defer { _ = FileManager.default.changeCurrentDirectoryPath(originalCWD) }

    // Ensure the socket path exceeds macOS's 104-byte sun_path limit to verify short-path handling too.
    XCTAssertGreaterThanOrEqual(vmDir.controlSocketURL.absoluteURL.path(percentEncoded: false).utf8.count, 104)

    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let provider = TestGuestAgentProvider()
    let server = try await withShortUnixSocketPath(for: vmDir.controlSocketURL) { bindPath in
      try await Server.insecure(group: group)
        .withServiceProviders([provider])
        .bind(unixDomainSocketPath: bindPath)
        .get()
    }
    defer {
      _ = try? server.close().wait()
      try? group.syncShutdownGracefully()
    }

    try await withTartHomeAsync(tempRoot.path) {
      let config = try VMConfig(fromURL: vmDir.configURL)
      let lock = try vmDir.lock()
      XCTAssertTrue(try lock.trylock())
      defer { try? lock.unlock() }

      let token = try XCTUnwrap(
        InProcessSessionRegistry.shared.register(vmDir, config: config, controlSocketURL: vmDir.controlSocketURL)
      )
      defer { InProcessSessionRegistry.shared.unregister(vmDir, token: token) }

      let selfPID = getpid()
      XCTAssertEqual(try probeExternalPIDLockOwner(configPath: vmDir.configURL.path), selfPID)

      // Execute a real gRPC command through TartLibrary.exec while the VM is locked in-process.
      let result = try await TartLibrary.exec(name: vmName, command: "echo", args: ["hello", "guest"])
      XCTAssertEqual(result.exitCode, 0)
      XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "echo hello guest\n")
      XCTAssertTrue(result.stderr.isEmpty)

      // Non-zero exit code and stderr must also round-trip cleanly.
      let failResult = try await TartLibrary.exec(name: vmName, command: "fail", args: ["boom"])
      XCTAssertEqual(failResult.exitCode, 7)
      XCTAssertEqual(String(decoding: failResult.stderr, as: UTF8.self), "boom")

      // Neither exec nor long socket path resolution may mutate CWD or drop PIDLock.
      XCTAssertEqual(FileManager.default.currentDirectoryPath, originalCWD)
      XCTAssertEqual(try probeExternalPIDLockOwner(configPath: vmDir.configURL.path), selfPID)

      // TartLibrary.set must also reject running in-process VMs without dropping PIDLock.
      do {
        try await TartLibrary.set(name: vmName, cpu: 2)
        XCTFail("Expected TartLibrary.set on a running in-process VM to throw VMIsRunning")
      } catch {
        XCTAssertTrue(error.localizedDescription.contains("is running"), "Got: \(error.localizedDescription)")
      }
      XCTAssertEqual(try probeExternalPIDLockOwner(configPath: vmDir.configURL.path), selfPID)

      // After unregistering and unlocking, TartLibrary.exec must fail with a clean LocalizedError message.
      InProcessSessionRegistry.shared.unregister(vmDir, token: token)
      try lock.unlock()

      do {
        _ = try await TartLibrary.exec(name: vmName, command: "true")
        XCTFail("Expected TartLibrary.exec on a stopped VM to throw VMNotRunning")
      } catch {
        XCTAssertEqual(error.localizedDescription, "VM \"\(vmName)\" is not running")
        XCTAssertFalse(error.localizedDescription.contains("TartCore.RuntimeError error"))
      }
    }
  }

  func testControlSocketPreserveWorkingDirectoryBindsLongPathAndShutsDownCleanly() async throws {
    let tempRoot = try makeTempDirectory(prefix: "inproc-sock-" + String(repeating: "s", count: 60))
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let originalCWD = FileManager.default.currentDirectoryPath
    defer { _ = FileManager.default.changeCurrentDirectoryPath(originalCWD) }

    let socketURL = URL(fileURLWithPath: "control.sock", relativeTo: tempRoot)
    XCTAssertGreaterThanOrEqual(socketURL.absoluteURL.path(percentEncoded: false).utf8.count, 104)

    let controlSocket = try await ControlSocket(socketURL, preserveWorkingDirectory: true)
    XCTAssertEqual(FileManager.default.currentDirectoryPath, originalCWD)
    XCTAssertTrue(FileManager.default.fileExists(atPath: socketURL.path))

    // Idempotent shutdown closes listener, shuts down ELG, and removes socket file.
    await controlSocket.shutdown()
    await controlSocket.shutdown()
    XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
  }

  func testTartLibraryStopInvokesRegisteredInProcessStopHandler() async throws {
    let tempRoot = try makeTempDirectory(prefix: "inproc-stop")
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let vmName = "oneapp-stop-test"
    let vmDir = try createVMFixture(inTartHome: tempRoot, name: vmName)

    try await withTartHomeAsync(tempRoot.path) {
      let config = try VMConfig(fromURL: vmDir.configURL)
      let lock = try vmDir.lock()
      XCTAssertTrue(try lock.trylock())

      final class StopRecorder: @unchecked Sendable {
        var called = false
      }
      let recorder = StopRecorder()
      let token = try XCTUnwrap(
        InProcessSessionRegistry.shared.register(vmDir, config: config, controlSocketURL: vmDir.controlSocketURL)
      )
      InProcessSessionRegistry.shared.setStopHandler(
        {
          recorder.called = true
          InProcessSessionRegistry.shared.unregister(vmDir, token: token)
          try? lock.unlock()
        },
        for: vmDir,
        token: token
      )

      try await TartLibrary.stop(name: vmName)
      XCTAssertTrue(recorder.called)
      XCTAssertFalse(try vmDir.running())
      XCTAssertEqual(try probeExternalPIDLockOwner(configPath: vmDir.configURL.path), 0)
    }
  }

  // MARK: - Helpers

  private func makeTempDirectory(prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("tart-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func createVMFixture(
    inTartHome tartHome: URL,
    name: String,
    cpu: Int = 4,
    memoryMB: Int = 4096
  ) throws -> VMDirectory {
    let dirURL = tartHome
      .appendingPathComponent("vms", isDirectory: true)
      .appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

    let config = VMConfig(
      platform: Linux(),
      cpuCountMin: 1,
      memorySizeMin: 1024 * 1024 * 1024,
      diskFormat: .raw
    )
    var mutableConfig = config
    try mutableConfig.setCPU(cpuCount: cpu)
    try mutableConfig.setMemory(memorySize: UInt64(memoryMB) * 1024 * 1024)
    try mutableConfig.save(toURL: dirURL.appendingPathComponent("config.json"))

    _ = try VZEFIVariableStore(creatingVariableStoreAt: dirURL.appendingPathComponent("nvram.bin"))
    let diskURL = dirURL.appendingPathComponent("disk.img")
    FileManager.default.createFile(atPath: diskURL.path, contents: nil)
    let handle = try FileHandle(forWritingTo: diskURL)
    defer { try? handle.close() }
    try handle.truncate(atOffset: 1024 * 1024)

    return VMDirectory(baseURL: dirURL)
  }

  private func withTartHome<T>(_ path: String, _ body: () throws -> T) throws -> T {
    let previous = getenv("TART_HOME").map { String(cString: $0) }
    setenv("TART_HOME", path, 1)
    defer {
      if let previous {
        setenv("TART_HOME", previous, 1)
      } else {
        unsetenv("TART_HOME")
      }
    }
    return try body()
  }

  private func withTartHomeAsync<T>(_ path: String, _ body: () async throws -> T) async throws -> T {
    let previous = getenv("TART_HOME").map { String(cString: $0) }
    setenv("TART_HOME", path, 1)
    defer {
      if let previous {
        setenv("TART_HOME", previous, 1)
      } else {
        unsetenv("TART_HOME")
      }
    }
    return try await body()
  }

  private func probeExternalPIDLockOwner(configPath: String) throws -> pid_t {
    let script = """
    import fcntl, struct, sys
    fd = open(sys.argv[1], 'r+b')
    flock_in = struct.pack('qqihh', 0, 0, 0, fcntl.F_RDLCK, 0)
    flock_out = fcntl.fcntl(fd.fileno(), fcntl.F_GETLK, flock_in)
    _, _, l_pid, l_type, _ = struct.unpack('qqihh', flock_out)
    print(0 if l_type == fcntl.F_UNLCK else l_pid)
    """
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    proc.arguments = ["-c", script, configPath]
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    proc.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return pid_t(text) ?? -1
  }
}

private final class TestGuestAgentProvider: AgentAsyncProvider {
  var interceptors: AgentServerInterceptorFactoryProtocol? { nil }

  func exec(
    requestStream: GRPCAsyncRequestStream<ExecRequest>,
    responseStream: GRPCAsyncResponseStreamWriter<ExecResponse>,
    context: GRPCAsyncServerCallContext
  ) async throws {
    for try await request in requestStream {
      guard case .command(let cmd) = request.type else { continue }
      if cmd.name == "fail" {
        let errMsg = cmd.args.joined(separator: " ")
        try await responseStream.send(.with {
          $0.type = .standardError(.with { $0.data = Data(errMsg.utf8) })
        })
        try await responseStream.send(.with {
          $0.type = .exit(.with { $0.code = 7 })
        })
      } else {
        let line = ([cmd.name] + cmd.args).joined(separator: " ") + "\n"
        try await responseStream.send(.with {
          $0.type = .standardOutput(.with { $0.data = Data(line.utf8) })
        })
        try await responseStream.send(.with {
          $0.type = .exit(.with { $0.code = 0 })
        })
      }
      return
    }
  }

  func resolveIP(
    request: ResolveIPRequest,
    context: GRPCAsyncServerCallContext
  ) async throws -> ResolveIPResponse {
    ResolveIPResponse.with { $0.ip = "192.168.64.2" }
  }
}
