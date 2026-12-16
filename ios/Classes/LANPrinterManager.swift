import Foundation

// LANPrinterManager: singleton manager maintaining multiple LANPrinterConnection instances keyed by IP.
// Exposes connect/disconnect/send APIs used by Flutter plugin.

public final class LANPrinterManager {
    public static let shared = LANPrinterManager()

    // map IP -> connection
    private var connections: [String: LANPrinterConnection] = [:]

    // MARK: - Máy in đã ghép nối (registered) vs socket đang mở (connected)
    // Socket được NHẢ sau khi in xong để nhiều thiết bị dùng chung được máy in LAN
    // (máy in nhiệt thường chỉ nhận 1 kết nối trên port 9100). Vì vậy "không có socket"
    // KHÔNG còn nghĩa là "máy in offline" — nếu lấy trạng thái socket làm câu trả lời cho
    // checkConnect thì máy in vừa in xong sẽ hiện offline và Dart sẽ chặn không cho in.
    // Ta ghi nhớ những IP đã connect thành công và coi chúng là còn ghép nối cho tới khi
    // người dùng chủ động disconnect.
    private var registeredPrinters: Set<String> = []

    // serial access queue for manager state
    private let queue = DispatchQueue(label: "lan.printer.manager")

    private init() {}

    /// Tách chuỗi `"192.168.1.50"`, `"192.168.1.50:9101"`, `"LAN:192.168.1.50:9101"`
    /// thành `(host, port, key)`. Khoá chuẩn: `host` khi cổng 9100, ngược lại `host:port`.
    public static func parseEndpoint(_ raw: String, fallbackPort: UInt16 = 9100) -> (host: String, port: UInt16, key: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("LAN:") { s = String(s.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) }
        var host = s
        var port = fallbackPort
        if let idx = s.lastIndex(of: ":") {
            let h = String(s[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let pStr = String(s[s.index(after: idx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !h.isEmpty, let p = UInt16(pStr), p >= 1 {
                host = h
                port = p
            }
        }
        let key = port == 9100 ? host : "\(host):\(port)"
        return (host, port, key)
    }

    // Connect to a printer by ip (hoặc ip:port). If exists, will reuse existing connection.
    // connect() của LANPrinterConnection tự quản lý hàng đợi completion → an toàn khi
    // gọi nhiều lần cho cùng IP; completion luôn fire đúng 1 lần với kết quả thật.
    public func connect(ip: String, port: UInt16 = 9100, completion: ((_ success: Bool) -> Void)? = nil) {
        let ep = LANPrinterManager.parseEndpoint(ip, fallbackPort: port)
        queue.async { [weak self] in
            guard let self = self else { return }
            let conn = self.connectionFor(host: ep.host, port: ep.port, key: ep.key)
            conn.connect { [weak self] success in
                guard let self = self else { return }
                self.queue.async {
                    if success {
                        // Ghép nối thành công → ghi nhớ, kể cả khi socket bị nhả sau đó.
                        self.registeredPrinters.insert(ep.key)
                    } else {
                        // Connect thất bại → bỏ connection để lần sau khởi tạo sạch.
                        self.connections[ep.key]?.disconnect()
                        self.connections.removeValue(forKey: ep.key)
                        self.registeredPrinters.remove(ep.key)
                    }
                    completion?(success)
                }
            }
        }
    }

    /// Lấy connection sẵn có hoặc tạo mới. Phải gọi từ trong queue.
    private func connectionFor(host: String, port: UInt16, key: String) -> LANPrinterConnection {
        if let existing = connections[key] { return existing }
        let conn = LANPrinterConnection(ip: host, port: port)
        // Không tới được máy in -> thôi coi key này là "đã ghép nối", để checkConnect báo
        // đúng và app có cơ hội tìm lại máy (VD máy in đổi IP) thay vì cứ in vào IP cũ.
        conn.onUnreachable = { [weak self] _ in
            self?.queue.async { _ = self?.registeredPrinters.remove(key) }
        }
        connections[key] = conn
        return conn
    }

    public func disconnect(ip: String, completion: ((_ success: Bool) -> Void)? = nil) {
        let key = LANPrinterManager.parseEndpoint(ip).key
        queue.async { [weak self] in
            guard let self = self else { return }
            let wasRegistered = self.registeredPrinters.remove(key) != nil
            if let conn = self.connections[key] {
                conn.disconnect()
                self.connections.removeValue(forKey: key)
                DispatchQueue.main.async { completion?(true) }
            } else {
                DispatchQueue.main.async { completion?(wasRegistered) }
            }
        }
    }

    public func disconnectAll() {
        queue.async { [weak self] in
            guard let self = self else { return }
            for (_, conn) in self.connections {
                conn.disconnect()
            }
            self.connections.removeAll()
            self.registeredPrinters.removeAll()
        }
    }

    public func send(data: Data, to ip: String, port: UInt16 = 9100, checkPaper: Bool = false,
                     completion: ((_ success: Bool, _ error: Error?) -> Void)? = nil) {
        let ep = LANPrinterManager.parseEndpoint(ip, fallbackPort: port)
        queue.async { [weak self] in
            guard let self = self else { return }
            print("[LANPrinterManager] 📤 send() called for \(ep.key), data size: \(data.count)")
            // Socket có thể đã được nhả sau lần in trước — send() của connection tự mở lại
            // khi cần, đồng thời tự retry theo backoff nếu máy in đang bận vì thiết bị khác.
            // Nhờ vậy ở đây chỉ cần xếp job và chờ kết quả THẬT.
            let conn = self.connectionFor(host: ep.host, port: ep.port, key: ep.key)
            self.registeredPrinters.insert(ep.key)
            conn.send(data: data, checkPaper: checkPaper) { success, error in
                if !success {
                    print("[LANPrinterManager] ❌ send tới \(ep.key) thất bại: \(error?.localizedDescription ?? "unknown")")
                }
                DispatchQueue.main.async { completion?(success, error) }
            }
        }
    }

    /// true khi máy in [ip] đang được ghép nối (dù socket có thể đã nhả để nhường thiết
    /// bị khác). Dùng cho checkConnect: phản ánh "có in được không", không phải "socket
    /// có đang mở không".
    public func isConnected(ip: String) -> Bool {
        let key = LANPrinterManager.parseEndpoint(ip).key
        var connected = false
        queue.sync {
            connected = registeredPrinters.contains(key) || connections[key]?.state == .connected
        }
        return connected
    }

    /// true khi socket tới [ip] đang thực sự mở. Dùng để chẩn đoán, không dùng cho
    /// checkConnect (xem `isConnected`).
    public func hasLiveSocket(ip: String) -> Bool {
        let key = LANPrinterManager.parseEndpoint(ip).key
        var live = false
        queue.sync { live = connections[key]?.state == .connected }
        return live
    }

    public func getConnectedPrinters() -> [String] {
        var list: [String] = []
        queue.sync {
            // Gồm cả máy in đã ghép nối nhưng đang nhả socket, để việc in không deviceId
            // vẫn tìm được máy in sau khi socket tự đóng.
            var set = registeredPrinters
            for (ip, conn) in connections where conn.state == .connected {
                set.insert(ip)
            }
            list = Array(set)
        }
        return list
    }
}
