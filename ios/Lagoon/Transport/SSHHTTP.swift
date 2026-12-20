import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOWebSocket

/// One request on an SSH-owned byte stream. SwiftNIO's in-memory channel drives the official
/// HTTP/1 codec without a localhost listener, URLSession proxy, cookie store, or direct HTTP.
struct SSHHTTPCall: Sendable {
    let stream: any SSHStream
    let codec: NIOAsyncTestingChannel

    static func make(stream: any SSHStream) async throws -> Self {
        let codec = try await NIOAsyncTestingChannel { channel in
            var limits = NIOHTTPDecoderLimitConfiguration()
            limits.maxHeaderFieldCount = 256
            limits.maxHeaderFieldSize = 16 * 1024
            limits.maxHeaderListSize = 64 * 1024
            let http = HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes, limitConfiguration: limits)
            try channel.pipeline.syncOperations.addHandler(HTTPRequestEncoder())
            try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(http), name: "response")
            try channel.pipeline.syncOperations.addHandler(NIOHTTPRequestHeadersValidator())
        }
        return Self(stream: stream, codec: codec)
    }

    func send(_ head: HTTPRequestHead, body: Data?) async throws {
        try await codec.writeOutbound(HTTPClientRequestPart.head(head))
        if let body, !body.isEmpty {
            try await codec.writeOutbound(HTTPClientRequestPart.body(.byteBuffer(ByteBuffer(bytes: body))))
        }
        try await codec.writeOutbound(HTTPClientRequestPart.end(nil))
        while let bytes = try await codec.readOutbound(as: IOData.self) {
            guard case .byteBuffer(let block) = bytes else { throw SSHTransportError.invalidResponse }
            try Task.checkCancellation()
            if block.readableBytes > 0 { try await stream.write(Data(block.readableBytesView)) }
        }
    }

    func next() async throws -> HTTPClientResponsePart {
        while true {
            try Task.checkCancellation()
            if let part = try await codec.readInbound(as: HTTPClientResponsePart.self) { return part }
            guard let block = try await stream.read(), !block.isEmpty else { throw SSHTransportError.invalidResponse }
            try await codec.writeInbound(ByteBuffer(bytes: block))
        }
    }

    func readBody() async throws -> Data? {
        switch try await next() {
        case .body(let bytes): return Data(bytes.readableBytesView)
        case .end: return nil
        case .head: throw SSHTransportError.invalidResponse
        }
    }

    func close() async {
        _ = try? await codec.finish(acceptAlreadyClosed: true)
        await stream.close()
    }
}

struct SSHServiceClient: SSHHTTPClient, CustomStringConvertible {
    let lease: any SSHLease
    let target: SSHServiceTarget
    private let authorization: String?
    var description: String { "SSHServiceClient(<private>)" }

    init(lease: any SSHLease, target: SSHServiceTarget, password: String?) {
        self.lease = lease
        self.target = target
        authorization = password.map { "Basic " + Data("opencode:\($0)".utf8).base64EncodedString() }
    }

    private func requestHead(
        _ method: String, _ path: String, body: Data?, headers: [String: String],
        upgrade: NIOWebSocketClientUpgrader?
    ) throws -> HTTPRequestHead {
        guard ["GET", "POST", "PUT", "PATCH", "DELETE"].contains(method), path.hasPrefix("/"),
              !path.hasPrefix("//"), !path.contains("#"), !path.contains("\\"),
              path.utf8.count <= 32 * 1024, path.utf8.allSatisfy({ (33...126).contains($0) }),
              (body?.count ?? 0) <= 32 * 1024 * 1024, method != "GET" || body == nil,
              headers.count <= 32 else { throw SSHTransportError.invalidPath }
        var fields = HTTPHeaders()
        fields.add(name: "Host", value: target.authority)
        fields.add(name: "Connection", value: upgrade == nil ? "close" : "Upgrade")
        fields.add(name: "Accept", value: "application/json")
        fields.add(name: "Accept-Encoding", value: "identity")
        if let authorization { fields.add(name: "Authorization", value: authorization) }
        if target.kind == "dsh" { fields.add(name: "Origin", value: "http://" + target.authority) }
        if let upgrade {
            fields.add(name: "Upgrade", value: "websocket")
            upgrade.addCustom(upgradeRequestHeaders: &fields)
        }
        if let body {
            fields.add(name: "Content-Length", value: String(body.count))
            fields.add(name: "Content-Type", value: "application/json")
        } else if method == "POST" || method == "PUT" || method == "PATCH" {
            fields.add(name: "Content-Length", value: "0")
        }
        for (name, value) in headers {
            let key = name.lowercased()
            guard ["accept", "content-type", "cache-control"].contains(key)
                    || (target.kind == "dsh" && key == "cookie") || key.hasPrefix("x-"),
                  name.utf8.count <= 128, value.utf8.count <= 16384,
                  name.utf8.allSatisfy({ (33...126).contains($0) && $0 != 58 }),
                  value.utf8.allSatisfy({ (32...126).contains($0) }) else { throw SSHTransportError.invalidPath }
            fields.replaceOrAdd(name: name, value: value)
        }
        return HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: method), uri: path, headers: fields)
    }

    func begin(_ method: String, _ path: String, body: Data?, headers: [String: String],
               upgrade: NIOWebSocketClientUpgrader? = nil) async throws -> (SSHHTTPCall, HTTPResponseHead) {
        let head = try requestHead(method, path, body: body, headers: headers, upgrade: upgrade)
        let stream = try await target.verifiedStream(on: lease)
        let call: SSHHTTPCall
        do { call = try await SSHHTTPCall.make(stream: stream) }
        catch { await stream.close(); throw SSHTransportError.invalidResponse }
        do {
            try await call.send(head, body: body)
            guard case .head(let response) = try await call.next(),
                  response.headers.first(name: "Content-Encoding")?.lowercased() ?? "identity" == "identity"
            else { throw SSHTransportError.invalidResponse }
            return (call, response)
        } catch {
            await call.close()
            throw Self.safe(error)
        }
    }

    /// Never surface parser diagnostics containing wire data to higher layers.
    static func safe(_ error: Error) -> Error {
        if error is CancellationError || error is SSHTransportError { return error }
        return SSHTransportError.invalidResponse
    }

    func request(_ method: String, _ path: String, body: Data?, headers: [String: String]) async throws -> SSHHTTPResponse {
        try await withSSHDeadline(.seconds(45)) {
            let (call, response) = try await begin(method, path, body: body, headers: headers)
            do {
                var data = Data()
                while let bytes = try await call.readBody() {
                    guard bytes.count <= 32 * 1024 * 1024 - data.count else { throw SSHTransportError.tooLarge }
                    data.append(bytes)
                }
                var received = [String: String]()
                for field in response.headers {
                    let key = field.name.lowercased()
                    if key == "set-cookie", let previous = received[key] {
                        received[key] = previous + "\n" + field.value
                    } else { received[key] = field.value }
                }
                await call.close()
                return SSHHTTPResponse(status: Int(response.status.code), headers: received, body: data)
            } catch {
                await call.close()
                throw Self.safe(error)
            }
        }
    }

    func events(_ path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let (call, head) = try await withSSHDeadline(.seconds(30)) {
            try await begin("GET", path, body: nil, headers: ["Accept": "text/event-stream", "Cache-Control": "no-cache"])
        }
        let type = head.headers.first(name: "Content-Type")?.split(separator: ";").first?.lowercased()
        guard head.status == .ok, type == "text/event-stream" else {
            await call.close()
            if head.status == .unauthorized || head.status == .forbidden { throw SSHTransportError.serviceAuthentication }
            throw SSHTransportError.invalidResponse
        }
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let reader = Task {
            do {
                var parser = SSHServerEvents()
                while let chunk = try await withSSHDeadline(.seconds(90), operation: { try await call.readBody() }) {
                    try Task.checkCancellation()
                    try parser.feed(chunk) { data in
                        guard case .enqueued = continuation.yield(data) else { throw SSHTransportError.tooLarge }
                    }
                }
                continuation.finish(throwing: SSHTransportError.closed)
            } catch { continuation.finish(throwing: Self.safe(error)) }
            await call.close()
        }
        continuation.onTermination = { _ in reader.cancel() }
        return stream
    }
}

/// An event is delivered only after a blank line. UTF-8 and line terminators may cross any chunk.
struct SSHServerEvents {
    private var line = Data()
    private var data = Data()
    private var carriageReturn = false
    private var first = true
    private let limit = 512 * 1024

    mutating func feed(_ bytes: Data, yield: (Data) throws -> Void) throws {
        for byte in bytes {
            if carriageReturn, byte == 10 { carriageReturn = false; continue }
            carriageReturn = byte == 13
            if byte != 10 && byte != 13 {
                guard line.count < limit else { throw SSHTransportError.tooLarge }
                line.append(byte)
                continue
            }
            if first {
                first = false
                if line.starts(with: [0xef, 0xbb, 0xbf]) { line.removeFirst(3) }
            }
            if line.isEmpty {
                if !data.isEmpty {
                    data.removeLast()
                    guard String(data: data, encoding: .utf8) != nil else { throw SSHTransportError.invalidResponse }
                    try yield(data)
                    data = Data()
                }
            } else if line.starts(with: "data:".utf8) || line.elementsEqual("data".utf8) {
                var value = line.dropFirst(5)
                if value.first == 32 { value = value.dropFirst() }
                guard value.count + data.count < limit else { throw SSHTransportError.tooLarge }
                data.append(contentsOf: value)
                data.append(10)
            }
            line.removeAll(keepingCapacity: line.count < 16384)
        }
    }
}
