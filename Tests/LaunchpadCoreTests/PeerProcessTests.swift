#if os(macOS)
import XCTest
import Darwin
@testable import LaunchpadCore

final class PeerProcessTests: XCTestCase {
    func testFindsTheProcessOnTheOtherEndOfALocalConnectionAndItsParent() throws {
        // A listener on a free port, and a child process (python) that connects to it and holds the connection open.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        guard withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0,
              listen(listener, 4) == 0 else { throw XCTSkip("can't listen") }
        var bound = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &len) } }
        let serverPort = UInt16(bigEndian: bound.sin_port)

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", "import socket,time;s=socket.create_connection(('127.0.0.1',\(serverPort)));time.sleep(20)"]
        child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        try child.run()
        defer { child.terminate() }

        var peer = sockaddr_in(); var plen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let accepted = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listener, $0, &plen) } }
        guard accepted >= 0 else { throw XCTSkip("no connection") }
        defer { close(accepted) }
        let clientPort = UInt16(bigEndian: peer.sin_port)

        guard let found = PeerProcess.pid(clientPort: clientPort, serverPort: serverPort) else {
            throw XCTSkip("libproc can't see other processes here (a sandbox is in the way); run from Terminal")
        }
        // /usr/bin/python3 may exec a real interpreter; the connection is held by the process we started or its child.
        var chain: [Int32] = [found]
        while let p = PeerProcess.parent(of: chain.last!), p > 1, chain.count < 8 { chain.append(p) }
        XCTAssertTrue(chain.contains(child.processIdentifier), "peer \(found) should descend from the child \(child.processIdentifier): \(chain)")
        XCTAssertTrue(chain.contains(getpid()), "and from this test process")
        XCTAssertNil(PeerProcess.pid(clientPort: 1, serverPort: 2))
    }
}
#endif
