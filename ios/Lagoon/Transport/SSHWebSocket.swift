import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOWebSocket

extension SSHServiceClient {
    func webSocket(_ path: String, headers: [String: String]) async throws -> any SSHStream {
        try await withSSHDeadline(.seconds(30)) {
            let upgrade = NIOWebSocketClientUpgrader { channel, _ in channel.eventLoop.makeSucceededVoidFuture() }
            let (call, head) = try await begin("GET", path, body: nil, headers: headers, upgrade: upgrade)
            do {
                guard head.status == .switchingProtocols,
                      head.headers[canonicalForm: "connection"].contains(where: { $0.lowercased() == "upgrade" }),
                      head.headers[canonicalForm: "upgrade"].map({ $0.lowercased() }) == ["websocket"],
                      !head.headers.contains(name: "sec-websocket-extensions"),
                      !head.headers.contains(name: "sec-websocket-protocol"),
                      upgrade.shouldAllowUpgrade(upgradeResponse: head),
                      case .end = try await call.next() else { throw SSHTransportError.invalidResponse }
                // Bytes immediately following the 101 response are part of the first WebSocket frame.
                try await call.codec.pipeline.removeHandler(name: "response").get()
                let leftover = try await call.codec.readInbound(as: ByteBuffer.self)
                _ = try await call.codec.finish()
                return try await SSHWebSocket(stream: call.stream, leftover: leftover)
            } catch {
                await call.close()
                throw Self.safe(error)
            }
        }
    }
}

/// One read loop handles fragmentation and control frames for DSH's channel-bound mux.
/// Client writes use a fresh masking key and a single serialized SSH write per frame.
actor SSHWebSocket: SSHStream {
    private static let limit = 16 * 1024 * 1024
    private let stream: any SSHStream
    private let codec: NIOAsyncTestingChannel
    private var closed = false
    private var reading = false

    init(stream: any SSHStream, leftover: ByteBuffer?) async throws {
        self.stream = stream
        let decoder = try await NIOAsyncTestingChannel { channel in
            try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(WebSocketFrameDecoder(maxFrameSize: Self.limit)))
        }
        do {
            if let leftover { try await decoder.writeInbound(leftover) }
        } catch {
            _ = try? await decoder.finish(acceptAlreadyClosed: true)
            throw SSHTransportError.invalidResponse
        }
        codec = decoder
    }

    private static func encode(_ opcode: WebSocketOpcode, _ bytes: Data) throws -> Data {
        let frame = WebSocketFrame(fin: true, opcode: opcode, maskKey: .random(), data: ByteBuffer(bytes: bytes))
        // The synchronous EmbeddedChannel never crosses a suspension point or changes thread.
        let encoder = EmbeddedChannel(handler: WebSocketFrameEncoder())
        defer { _ = try? encoder.finish() }
        try encoder.writeOutbound(frame)
        var packet = Data()
        while let block = try encoder.readOutbound(as: ByteBuffer.self) {
            packet.append(contentsOf: block.readableBytesView)
        }
        return packet
    }

    func write(_ data: Data) async throws {
        guard !closed else { throw SSHTransportError.closed }
        guard data.count <= Self.limit else { throw SSHTransportError.tooLarge }
        guard String(data: data, encoding: .utf8) != nil else { throw SSHTransportError.invalidResponse }
        try await stream.write(Self.encode(.text, data))
    }

    func read() async throws -> Data? {
        guard !closed else { return nil }
        guard !reading else { throw SSHTransportError.busy }
        reading = true
        defer { reading = false }
        do {
            var data = Data()
            var kind: WebSocketOpcode?
            while !closed {
                try Task.checkCancellation()
                guard let frame = try await codec.readInbound(as: WebSocketFrame.self) else {
                    guard let bytes = try await stream.read(), !bytes.isEmpty else { throw SSHTransportError.closed }
                    try await codec.writeInbound(ByteBuffer(bytes: bytes))
                    continue
                }
                guard frame.maskKey == nil, !frame.rsv1, !frame.rsv2, !frame.rsv3 else {
                    throw SSHTransportError.invalidResponse
                }
                let block = frame.data.readableBytesView
                switch frame.opcode {
                case .connectionClose:
                    guard block.count != 1 else { throw SSHTransportError.invalidResponse }
                    await close()
                    return nil
                case .ping:
                    try await stream.write(Self.encode(.pong, Data(block)))
                    continue
                case .pong: continue
                case .binary, .text:
                    guard kind == nil else { throw SSHTransportError.invalidResponse }
                    kind = frame.opcode
                case .continuation:
                    guard kind != nil else { throw SSHTransportError.invalidResponse }
                default: throw SSHTransportError.invalidResponse
                }
                guard block.count <= Self.limit - data.count else { throw SSHTransportError.tooLarge }
                data.append(contentsOf: block)
                if frame.fin {
                    if kind == .text, String(data: data, encoding: .utf8) == nil { throw SSHTransportError.invalidResponse }
                    return data
                }
            }
            return nil
        } catch {
            await close()
            throw SSHServiceClient.safe(error)
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        try? await stream.write(Self.encode(.connectionClose, Data([3, 232])))
        _ = try? await codec.finish(acceptAlreadyClosed: true)
        await stream.close()
    }

    deinit {
        if !closed {
            Task { [codec, stream] in
                _ = try? await codec.finish(acceptAlreadyClosed: true)
                await stream.close()
            }
        }
    }
}
