import CryptoKit
import Darwin
import Foundation

private struct Endpoint: Hashable {
    let host: UInt32
    let port: UInt16

    init(_ addr: sockaddr_in) {
        host = addr.sin_addr.s_addr
        port = addr.sin_port
    }

    init(_ value: String) throws {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        var ip = in_addr()
        guard parts.count <= 2, inet_pton(AF_INET, String(parts[0]), &ip) == 1,
              ip.s_addr != 0, (ip.s_addr.bigEndian >> 28) != 14,
              let p = UInt16(parts.count == 2 ? String(parts[1]) : "47812"), p != 0
        else { throw GroupError.badAddress }
        host = ip.s_addr
        port = p.bigEndian
    }

    var address: sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = host
        addr.sin_port = port
        return addr
    }
}

enum GroupError: Error { case badAddress, badKey, socketFailure, bindFailure }

// Keep the packet format and expiry intervals in sync with group.py.
final class Group {
    private let fd: Int32
    private var service: NetService?
    private let key: SymmetricKey
    private let id: String
    private let targets: Set<Endpoint>
    private var peers: [String: (address: Endpoint, seen: Double)] = [:]
    private var seen: [String: Int] = [:]
    private var until: [String: Double] = [:]
    private var nextHello = 0.0
    private var nextTalk = 0.0
    private var lastError = -60.0
    private var talking = false
    private let limits = ["hello": 0, "ping": 1 << 52, "pong": 1 << 52,
                          "talk": 1, "volume": 10000, "mute": 1]

    init(id: String, secret: String, peers: [String], discover: Bool, port: UInt16) throws {
        guard id.range(of: "^[0-9a-f]{12}$", options: .regularExpression) != nil,
              secret.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
        else { throw GroupError.badKey }
        self.id = id
        key = SymmetricKey(data: Data(secret.utf8))
        targets = try Set((peers + (discover ? ["255.255.255.255"] : [])).map { try Endpoint($0) })
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw GroupError.socketFailure }
        var yes: Int32 = 1
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        let rc = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, 4) == 0
        else { throw GroupError.bindFailure }
        if discover {
            let body = Data("os1-discovery|\(id)|\(port)".utf8)
            let tag = HMAC<SHA256>.authenticationCode(for: body, using: key)
                .prefix(12).map { String(format: "%02x", $0) }.joined()
            service = NetService(domain: "local.", type: "_onesound._udp.",
                                 name: "os1-\(id)-\(tag)", port: Int32(port))
            service?.publish()
        }
    }

    deinit { Darwin.close(fd) }

    private func send(_ field: String, _ value: Int = 0, rev: Int? = nil, to: Endpoint? = nil) {
        let sent = wallUS()
        let body = "os1|\(id)|\(field)|\(value)|\(rev ?? sent)|\(sent)"
        let code = HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: key)
        let data = Data((body + "|" + code.map { String(format: "%02x", $0) }.joined()).utf8)
        let destinations = to.map { Set([$0]) } ?? Set(peers.values.map { $0.address })
            .union(targets.filter { field == "hello" || $0.host != INADDR_BROADCAST })
        for destination in destinations {
            var addr = destination.address
            let count = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { dest in
                    data.withUnsafeBytes {
                        sendto(fd, $0.baseAddress, $0.count, 0, dest, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if count < 0 && now() - lastError >= 60 {
                logLine("Network send failed (\(errno)). Check Local Network permission and routes.")
                lastError = now()
            }
        }
    }

    func publish(_ change: Change) {
        send(change.field.rawValue, change.value, rev: change.rev)
    }

    private func receive(_ data: ArraySlice<UInt8>, _ source: Endpoint, output: OutputSync) {
        guard (80...200).contains(data.count), data.dropLast(64).last == 124 else { return }
        let bytes = data.dropLast(65)
        let sig = data.suffix(64)
        var mac = Data()
        for i in stride(from: sig.startIndex, to: sig.endIndex, by: 2) {
            guard let byte = UInt8(String(decoding: sig[i..<i+2], as: UTF8.self), radix: 16) else { return }
            mac.append(byte)
        }
        guard HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data(bytes), using: key) else { return }
        let fields = String(decoding: bytes, as: UTF8.self).components(separatedBy: "|")
        guard fields.count == 6, fields[0] == "os1" else { return }
        let sender = fields[1], kind = fields[2], timestamp = wallUS()
        let tag = sender + "|" + kind
        guard sender != id, sender.range(of: "^[a-f0-9]{12}$", options: .regularExpression) != nil,
              let limit = limits[kind], let value = Int(fields[3]), (0...limit).contains(value),
              let rev = Int(fields[4]), let sent = Int(fields[5]),
              (timestamp - clockWindow...timestamp + clockWindow).contains(sent),
              rev > 0, rev <= sent + clockWindow, sent > seen[tag, default: 0],
              kind != "talk" || abs(sent - timestamp) <= 3_000_000 else { return }
        seen[tag] = sent
        if peers[sender]?.address != source {
            send("hello", to: source)
            if talking { send("talk", 1, to: source) }
            nextHello = 0
        }
        peers[sender] = (source, now())
        if kind == "ping" {
            send("pong", value, to: source)
        } else if kind == "talk" && syncTalk {
            until[sender] = value == 1 ? now() + 3 : 0
        } else if syncVolume, let field = Control(rawValue: kind) {
            output.receive(Change(sender: sender, field: field, value: value, rev: rev))
        }
    }

    func tick(_ local: Bool, output: OutputSync) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 256)
        for _ in 0..<128 {
            var addr = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, 256, 0, $0, &size)
                }
            }
            if n < 0 { break }
            receive(buffer.prefix(n), Endpoint(addr), output: output)
        }
        let t = now()
        if t >= nextHello {
            peers = peers.filter { t - $0.value.seen <= 13 }
            seen = seen.filter { $0.value > wallUS() - clockWindow }
            until = until.filter { $0.value > t }
            send("hello")
            nextHello = t + 4
        }
        let active = local && syncTalk
        if talking != active || (active && t >= nextTalk) {
            talking = active
            send("talk", active ? 1 : 0)
            nextTalk = t + 0.9
        }
        return until.values.contains { $0 > t }
    }

    func stop() {
        service?.stop()
        if talking { send("talk", 0) }
    }
}
