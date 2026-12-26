#if canImport(Darwin)
    import Darwin
    import Foundation
    import XCTest

    /// Throwaway: does a multicast packet to oneself arrive, and how does that change with the age of the process?
    final class DiagMulticastTests: XCTestCase {
        private func enAddress() -> in_addr {
            var list: UnsafeMutablePointer<ifaddrs>?
            getifaddrs(&list)
            defer { freeifaddrs(list) }
            var p = list
            while let i = p {
                if let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), String(cString: i.pointee.ifa_name) == "en0" {
                    return a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                }
                p = i.pointee.ifa_next
            }
            return in_addr(s_addr: INADDR_ANY)
        }

        private func address(_ a: in_addr, _ port: UInt16) -> sockaddr_in {
            var s = sockaddr_in()
            s.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            s.sin_family = sa_family_t(AF_INET)
            s.sin_port = port.bigEndian
            s.sin_addr = a
            return s
        }

        private func receiver(_ port: UInt16, _ group: in_addr?, _ me: in_addr) -> Int32 {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, 4)
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, 4)
            var s = address(in_addr(s_addr: INADDR_ANY), port)
            _ = withUnsafePointer(to: &s) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if let group {
                var m = ip_mreq(imr_multiaddr: group, imr_interface: me)
                let rc = setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &m, socklen_t(MemoryLayout<ip_mreq>.size))
                print("### join rc \(rc) errno \(rc == 0 ? 0 : errno)")
            }
            var tv = timeval(tv_sec: 0, tv_usec: 100_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            return fd
        }

        func testMulticastToOneself() {
            let me = enAddress()
            let group = in_addr(s_addr: inet_addr("239.255.0.1"))
            let mc = receiver(27401, group, me), uc = receiver(27411, nil, me)
            let out = socket(AF_INET, SOCK_DGRAM, 0)
            var iface = me
            var loop: UInt8 = 1
            setsockopt(out, IPPROTO_IP, IP_MULTICAST_IF, &iface, 4)
            setsockopt(out, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, 1)
            let start = Date()
            func send(_ a: in_addr, _ port: UInt16, _ fd: Int32) -> String {
                var s = address(a, port)
                var byte: UInt8 = 7
                let rc = withUnsafePointer(to: &s) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(out, &byte, 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                let e = rc < 0 ? errno : 0
                var got: UInt8 = 0
                let n = recv(fd, &got, 1, 0)
                return "send \(rc) errno \(e) received \(n)"
            }
            for i in 0..<24 {
                let t = String(format: "%.3f", Date().timeIntervalSince(start))
                print("### probe \(t) s: multicast \(send(group, 27401, mc)); unicast \(send(me, 27411, uc))")
                usleep(i < 8 ? 10_000 : 400_000)
            }
            fflush(nil)
            close(mc)
            close(uc)
            close(out)
        }
    }
#endif
