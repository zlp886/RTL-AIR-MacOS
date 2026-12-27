//
//  PicoCalcServer.swift
//  zlpRTL
//
//  给 PicoCalc 用的小型 TCP 服务器：监听 8600 端口，把主线程排好的整屏文字发给所有客户端，
//  并把客户端按的键（a、p）报回去。客户端发过字节 g 的，说明它会画图，之后给它发带画图指令的那一份。
//
//  所有状态只在自己的串行队列上访问，不占用主线程和 RTL-SDR 的读取线程。
//  用系统的 Network 框架，断开的连接会以错误的形式报上来，不会有 SIGPIPE。
//

import Foundation
import Network

nonisolated final class PicoCalcServer: @unchecked Sendable {
    static let port: UInt16 = 8600
    /// 同时最多接受的客户端数，防止局域网里别的程序把连接占满
    private static let maxClients = 8
    /// 一个客户端积压了这么多屏还没发出去，就认为它卡住了，断开它
    private static let maxPending = 4
    /// 端口打不开时隔多久再试
    private static let retryDelay: TimeInterval = 3

    nonisolated enum Status: Sendable, Equatable {
        case stopped
        case opening
        case listening
        /// 端口打不开（多半是被别的程序占用），会自动重试
        case portUnavailable
    }

    nonisolated enum Event: Sendable {
        case status(Status)
        /// 已连接的客户端数变了
        case clients(Int)
        /// 有新客户端连上了，要立刻给它发一屏
        case connected
        /// 客户端按了键：a 或 p 的 ASCII 码
        case key(UInt8)
    }

    nonisolated private final class Client {
        let connection: NWConnection
        var isReady = false
        /// 发过 g，会画图
        var wantsGraphics = false
        /// 交给系统但还没发完的屏数
        var pending = 0

        init(_ connection: NWConnection) {
            self.connection = connection
        }
    }

    private let queue = DispatchQueue(label: "zlpRTL.picocalc.server")
    private let onEvent: @Sendable (Event) -> Void

    // 以下只在 queue 上访问
    private var wanted = false
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]

    /// - Parameter onEvent: 在服务器自己的队列上调用，接收方要自己转到主线程
    init(onEvent: @escaping @Sendable (Event) -> Void) {
        self.onEvent = onEvent
    }

    func start() {
        queue.async {
            guard !self.wanted else { return }
            self.wanted = true
            self.onEvent(.status(.opening))
            self.open()
        }
    }

    /// 释放端口并断开所有客户端。
    func stop() {
        queue.async {
            self.wanted = false
            self.listener?.cancel()
            self.listener = nil
            for client in self.clients.values {
                client.connection.cancel()
            }
            self.clients = [:]
            self.onEvent(.clients(0))
            self.onEvent(.status(.stopped))
        }
    }

    /// 把一屏发给所有已连接的客户端。
    /// - Parameters:
    ///   - plain: 纯文字的一屏
    ///   - graphic: 给会画图的客户端的一屏（文字加画图指令）
    func broadcast(plain: Data, graphic: Data) {
        queue.async {
            for client in Array(self.clients.values) where client.isReady {
                // 这个客户端一直收不动（卡住或已经断电），不让它拖累别人
                guard client.pending < PicoCalcServer.maxPending else {
                    self.drop(client)
                    continue
                }
                client.pending += 1
                let screen = client.wantsGraphics ? graphic : plain
                client.connection.send(content: screen, completion: .contentProcessed { [weak self, weak client] error in
                    guard let self, let client else { return }
                    client.pending -= 1
                    if error != nil {
                        self.drop(client)
                    }
                })
            }
        }
    }

    // MARK: 监听

    private func open() {
        guard wanted, listener == nil else { return }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // PicoCalc 直接断电时不会发断开通知，靠保活探测在大约 25 秒内发现
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        // 关掉再打开时端口能马上再用
        parameters.allowLocalEndpointReuse = true
        // 只用 IPv4：PicoCalc 走 IPv4，也免得端口的 IPv4 一半被别的程序占着时误以为打开成功
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }

        guard let port = NWEndpoint.Port(rawValue: PicoCalcServer.port),
              let listener = try? NWListener(using: parameters, on: port) else {
            onEvent(.status(.portUnavailable))
            retryLater()
            return
        }
        self.listener = listener

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            // 已经换掉或关掉的监听器发来的状态不管
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                self.onEvent(.status(.listening))
            case .failed, .waiting:
                listener.cancel()
                self.listener = nil
                self.onEvent(.status(.portUnavailable))
                self.retryLater()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    private func retryLater() {
        queue.asyncAfter(deadline: .now() + PicoCalcServer.retryDelay) { [weak self] in
            self?.open()
        }
    }

    // MARK: 客户端

    private func accept(_ connection: NWConnection) {
        guard wanted, clients.count < PicoCalcServer.maxClients else {
            connection.cancel()
            return
        }
        let client = Client(connection)
        clients[ObjectIdentifier(connection)] = client

        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready:
                client.isReady = true
                self.reportClients()
                self.onEvent(.connected)
                self.receive(from: client)
            case .failed, .waiting, .cancelled:
                self.drop(client)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// 客户端每次发来 1 个字节。一次收到好几个时只认最后一个有效的，免得连按时来回切换。
    private func receive(from client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self, weak client] data, _, isComplete, error in
            guard let self, let client else { return }
            if !client.wantsGraphics, data?.contains(UInt8(ascii: "g")) == true {
                client.wantsGraphics = true
                // 马上按新的格式重发一屏
                self.onEvent(.connected)
            }
            if let key = data?.last(where: { $0 == UInt8(ascii: "a") || $0 == UInt8(ascii: "p") }) {
                self.onEvent(.key(key))
            }
            if isComplete || error != nil {
                self.drop(client)
            } else {
                self.receive(from: client)
            }
        }
    }

    private func drop(_ client: Client) {
        let id = ObjectIdentifier(client.connection)
        guard clients[id] != nil else { return }
        clients[id] = nil
        client.connection.cancel()
        reportClients()
    }

    private func reportClients() {
        onEvent(.clients(clients.values.filter(\.isReady).count))
    }
}
