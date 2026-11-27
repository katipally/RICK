import Foundation
import Network
import os

/// UPnP Internet Gateway Device, for a router that has no NAT-PMP or PCP: find the router's WAN service, add a mapping with a lease, read its external address. Every message goes to the
/// default router's own address, and a description that names any other host is ignored, so a device on the LAN that answers the search cannot point this Mac somewhere else.
enum UPnP {
    struct Control: Sendable {
        var peer: HostPort
        var path: String
        var service: String
    }

    static func open(port: UInt16, route: PortMap.Route, lease: UInt32) async -> (control: Control, external: HostPort)? {
        let gateway = HostPort(octets: route.router.octets, port: 1900)
        guard let location = await locate(gateway), let page = await http("GET \(location.path) HTTP/1.1\r\nHOST: \(location.peer.host):\(location.peer.port)\r\nConnection: close\r\n\r\n", to: location.peer),
              let control = Self.control(in: page, peer: location.peer), !Task.isCancelled else { return nil }
        var external = port
        var added = await add(control, port: port, external: external, client: route.clientHost, lease: lease)
        if !added, !Task.isCancelled {
            external = UInt16.random(in: 20000...60000)
            added = await add(control, port: port, external: external, client: route.clientHost, lease: lease)
        }
        guard added else { return nil }
        guard let reply = await call(control, "GetExternalIPAddress", []), let address = text(of: "NewExternalIPAddress", in: reply),
              let found = HostPort(host: address, port: external), found.isPublicIPv4 else {
            await delete(control, external: external)
            return nil
        }
        return (control, found)
    }

    /// A lease is always sent: a router that only takes permanent mappings answers an error, and no mapping is left open for that.
    static func add(_ control: Control, port: UInt16, external: UInt16, client: String, lease: UInt32) async -> Bool {
        await call(control, "AddPortMapping", [("NewRemoteHost", ""), ("NewExternalPort", "\(external)"), ("NewProtocol", "UDP"), ("NewInternalPort", "\(port)"), ("NewInternalClient", client),
                                               ("NewEnabled", "1"), ("NewPortMappingDescription", "Rick"), ("NewLeaseDuration", "\(lease)")]) != nil
    }

    static func delete(_ control: Control, external: UInt16) async {
        _ = await call(control, "DeletePortMapping", [("NewRemoteHost", ""), ("NewExternalPort", "\(external)"), ("NewProtocol", "UDP")])
    }

    // MARK: Discovery

    /// A unicast M-SEARCH to the router, asked twice in a second. Returns where its description is, only when that is on the router.
    private static func locate(_ gateway: HostPort) async -> (peer: HostPort, path: String)? {
        guard let socket = UDPSocket(ipv6: false, port: 0) else { return nil }
        defer { socket.close() }
        let search = Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n".utf8)
        let start = ContinuousClock.now
        for until in [0.5, 1.0] {
            socket.send(search, to: gateway)
            let end = start + .seconds(until)
            while ContinuousClock.now < end, !Task.isCancelled {
                guard let (datagram, _) = await awaitDatagram(on: [socket], timeout: end - ContinuousClock.now) else { break }
                if datagram.from.host == gateway.host, let found = location(in: datagram.bytes, host: gateway.host) { return found }
            }
        }
        return nil
    }

    static func location(in reply: Data, host: String) -> (peer: HostPort, path: String)? {
        for line in String(decoding: reply, as: UTF8.self).split(whereSeparator: \.isNewline) where line.lowercased().hasPrefix("location:") {
            guard let url = URL(string: line.dropFirst(9).trimmingCharacters(in: .whitespaces)), url.scheme == "http", url.host == host, let port = UInt16(exactly: url.port ?? 80),
                  let peer = HostPort(host: host, port: port) else { continue }
            return (peer, url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true))
        }
        return nil
    }

    /// The control path of the first WAN IP or PPP connection service in the description, which names it either whole or as a path.
    static func control(in description: String, peer: HostPort) -> Control? {
        for block in description.components(separatedBy: "<service>").dropFirst() {
            guard let service = text(of: "serviceType", in: block), service.contains(":service:WANIPConnection:") || service.contains(":service:WANPPPConnection:"),
                  service.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ":-._".contains($0)) }), var path = text(of: "controlURL", in: block) else { continue }
            if let url = URL(string: path), url.host != nil {
                guard url.host == peer.host, let port = UInt16(exactly: url.port ?? 80), let own = HostPort(host: peer.host, port: port) else { continue }
                return Control(peer: own, path: url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true), service: service)
            }
            if !path.hasPrefix("/") { path = "/" + path }
            guard path.allSatisfy({ $0.isASCII && !$0.isWhitespace && $0 != "\"" }) else { continue }
            return Control(peer: peer, path: path, service: service)
        }
        return nil
    }

    static func text(of tag: String, in xml: String) -> String? {
        guard let open = xml.range(of: "<\(tag)>"), let close = xml.range(of: "</\(tag)>", range: open.upperBound..<xml.endIndex) else { return nil }
        return String(xml[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Calls

    /// The reply of a SOAP action that the router accepted, or nil.
    private static func call(_ control: Control, _ action: String, _ arguments: [(String, String)]) async -> String? {
        let arguments = arguments.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
        let body = "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(control.service)\">\(arguments)</u:\(action)></s:Body></s:Envelope>"
        let head = "POST \(control.path) HTTP/1.1\r\nHOST: \(control.peer.host):\(control.peer.port)\r\nCONTENT-TYPE: text/xml; charset=\"utf-8\"\r\nCONTENT-LENGTH: \(body.utf8.count)\r\nSOAPACTION: \"\(control.service)#\(action)\"\r\nConnection: close\r\n\r\n"
        guard let reply = await http(head + body, to: control.peer), reply.hasPrefix("HTTP/1.1 200") || reply.hasPrefix("HTTP/1.0 200") else { return nil }
        return reply
    }

    /// One request over a new TCP connection, read until the router closes it, `limit` bytes arrive or two seconds pass. Nil unless something HTTP came back.
    private static func http(_ request: String, to peer: HostPort) async -> String? {
        guard let port = NWEndpoint.Port(rawValue: peer.port) else { return nil }
        let connection = NWConnection(host: NWEndpoint.Host(peer.host), port: port, using: .tcp)
        let received = OSAllocatedUnfairLock(initialState: Data())
        _ = try? await withTaskCancellationHandler {
            try await firstResult { (finish: @escaping @Sendable (Result<Void, Error>) -> Void) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                            if error == nil { receiveAll(connection, into: received, finish: finish) } else { finish(.success(())) }
                        })
                    case .waiting, .failed, .cancelled: finish(.success(()))
                    default: break
                    }
                }
                connection.start(queue: DispatchQueue(label: "com.katipally.rick.link.upnp"))
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { finish(.success(())) }
            }
        } onCancel: { connection.cancel() }
        connection.stateUpdateHandler = nil
        connection.cancel()
        let text = received.withLock { String(decoding: $0, as: UTF8.self) }
        return text.hasPrefix("HTTP/1.") ? text : nil
    }

    private static let limit = 65_536

    private static func receiveAll(_ connection: NWConnection, into received: OSAllocatedUnfairLock<Data>, finish: @escaping @Sendable (Result<Void, Error>) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, complete, error in
            let size = received.withLock { buffer -> Int in
                buffer += data ?? Data()
                return buffer.count
            }
            if complete || error != nil || size >= limit { finish(.success(())) } else { receiveAll(connection, into: received, finish: finish) }
        }
    }
}
