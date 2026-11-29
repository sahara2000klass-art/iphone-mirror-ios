import Foundation
import Network

/// Accepts iPhone Mirror on the PC. Apple Devices forwards the PC's
/// connection over the USB cable and delivers it on the loopback interface.
/// A newer connection replaces the previous one.
final class StreamServer {
    final class Client {
        let connection: NWConnection
        private let lock = NSLock()
        private var queued = 0

        init(_ connection: NWConnection) {
            self.connection = connection
        }

        /// Bytes handed to the connection that the network has not taken yet.
        var backlog: Int {
            lock.lock()
            defer { lock.unlock() }
            return queued
        }

        func send(_ data: Data) {
            let size = data.count
            lock.lock()
            queued += size
            lock.unlock()
            connection.send(content: data, completion: .contentProcessed { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.queued -= size
                self.lock.unlock()
            })
        }
    }

    var onReady: (() -> Void)?
    var onMessage: ((UInt8, Data) -> Void)?
    var onClosed: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "mirror.server", qos: .userInteractive)
    private let lock = NSLock()
    private var listener: NWListener?
    private var client: Client?

    var connected: Client? {
        lock.lock()
        defer { lock.unlock() }
        return client
    }

    func start() throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: Wire.port) else { return }
        let listener = try NWListener(using: parameters, on: port)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case let .failed(error) = state {
                self?.onFailure?(error)
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
        lock.lock()
        let current = client
        client = nil
        lock.unlock()
        current?.connection.cancel()
    }

    private func accept(_ connection: NWConnection) {
        let candidate = Client(connection)
        // The handler keeps the client alive until the connection ends.
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.lock()
                let previous = self.client
                self.client = candidate
                self.lock.unlock()
                previous?.connection.cancel()
                self.onReady?()
                self.read(candidate)
            case .failed, .cancelled:
                connection.stateUpdateHandler = nil
                self.lock.lock()
                let current = self.client === candidate
                if current {
                    self.client = nil
                }
                self.lock.unlock()
                if current {
                    self.onClosed?()
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func read(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] header, _, _, error in
            guard let self, error == nil, let header, header.count == 5 else {
                client.connection.cancel()
                return
            }
            let bytes = [UInt8](header)
            let length = Int(bytes[1]) << 24 | Int(bytes[2]) << 16 | Int(bytes[3]) << 8 | Int(bytes[4])
            guard length <= 1 << 20 else {
                client.connection.cancel()
                return
            }
            guard length > 0 else {
                self.deliver(client, bytes[0], Data())
                return
            }
            client.connection.receive(minimumIncompleteLength: length, maximumLength: length) { payload, _, _, error in
                guard error == nil, let payload, payload.count == length else {
                    client.connection.cancel()
                    return
                }
                self.deliver(client, bytes[0], payload)
            }
        }
    }

    private func deliver(_ client: Client, _ type: UInt8, _ payload: Data) {
        guard connected === client else { return }
        onMessage?(type, payload)
        read(client)
    }
}
