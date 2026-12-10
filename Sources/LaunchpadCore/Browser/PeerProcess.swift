import Foundation
#if canImport(Darwin)
import Darwin

/// Which process is on the other end of a local TCP connection, and a process's parent: what the browser proxy needs to tie a run's
/// token to that run's own process tree (`BrowserBroker.owner(forToken:peerPid:parentOf:)`). Uses libproc, so it only sees processes of
/// the same user, which is all that matters here. Failing to find a process gives nil, and the caller refuses the connection.
public enum PeerProcess {
    /// The parent of `pid`, nil if it's gone or can't be read.
    public static func parent(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(info.pbi_ppid)
    }

    /// The process whose TCP socket has this local port and this remote port (the client end of a connection to our listener).
    /// `clientPort` is the client's port, `serverPort` the listener's.
    public static func pid(clientPort: UInt16, serverPort: UInt16) -> Int32? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard got > 0 else { return nil }
        for pid in pids.prefix(Int(got)) where pid > 0 {
            let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard bytes > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.size + 8)
            let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.size))
            guard used > 0 else { continue }
            for fd in fds.prefix(Int(used) / MemoryLayout<proc_fdinfo>.size) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var sock = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &sock, size) == size,
                      sock.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                let local = UInt16(bigEndian: UInt16(truncatingIfNeeded: sock.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport))
                let remote = UInt16(bigEndian: UInt16(truncatingIfNeeded: sock.psi.soi_proto.pri_tcp.tcpsi_ini.insi_fport))
                if local == clientPort && remote == serverPort { return pid }
            }
        }
        return nil
    }
}
#endif
