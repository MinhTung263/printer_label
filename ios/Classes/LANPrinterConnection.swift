import Foundation
import Network

// LANPrinterConnection: manages a single TCP connection to a LAN printer using NWConnection.
// Responsibilities:
// - open/close NWConnection
// - maintain per-connection serial queue for writes
// - keep a write queue and avoid concurrent writes
// - support chunked sending, retry with backoff, timeouts
// - nhả socket sau khi in xong để máy in dùng chung được nhiều thiết bị
// - expose state and callbacks for connect/disconnect/send completion

public final class LANPrinterConnection {
    public enum State: String {
        case idle, connecting, connected, failed, disconnected
    }

    /// Lý do một lần gửi thất bại — để tầng trên phân biệt "máy in đang bận" với
    /// "máy in tắt/sai IP" và báo đúng cho người dùng.
    public enum FailureKind: String {
        /// Máy in từ chối hoặc không nhận thêm kết nối — hầu như luôn là do THIẾT BỊ
        /// KHÁC đang giữ socket 9100. Máy in nhiệt phổ biến chỉ cho 1 kết nối một lúc.
        case busy
        /// Không thấy máy in: sai IP, khác mạng, hoặc đã tắt nguồn.
        case unreachable
        /// Không nhận được phản hồi trong `connectionTimeout`: mạng tới máy in quá yếu/mất,
        /// hoặc máy in tắt. Mỗi lượt NWConnection đã tự gửi SYN nhiều lần nên chỉ thử lại 1 lần.
        case timeout
        /// Đã gửi được một phần dữ liệu rồi mới lỗi — KHÔNG được gửi lại (xem `send`).
        case partiallySent
        /// Máy in báo hết giấy (hỏi bằng `DLE EOT` trước khi gửi) — job CHƯA được gửi.
        case paperEnd
        /// Máy in báo đang mở nắp — job CHƯA được gửi.
        case coverOpen
        /// Máy in nhận kết nối nhưng KHÔNG nhận dữ liệu quá hạn (hết giấy / mở nắp / máy đang
        /// lỗi / bộ đệm đầy): đã huỷ kết nối để lệnh sau không xếp hàng chờ mãi.
        case stalled
    }

    public struct SendError: LocalizedError {
        public let kind: FailureKind
        public let underlying: Error?
        public var errorDescription: String? {
            switch kind {
            case .busy:
                return "Máy in đang in đơn của thiết bị khác. Vui lòng thử lại sau vài giây."
            case .unreachable:
                return "Không kết nối được máy in. Kiểm tra máy in đã bật và cùng mạng Wi-Fi."
            case .timeout:
                return "Không tới được máy in (mạng yếu/mất hoặc máy in đang tắt). Kiểm tra Wi-Fi rồi thử lại."
            case .partiallySent:
                return "Gửi dữ liệu tới máy in bị ngắt giữa lúc in. Kiểm tra bản in trước khi in lại."
            case .paperEnd:
                return "Máy in hết giấy"
            case .coverOpen:
                return "Máy in đang mở nắp"
            case .stalled:
                return "Máy in không nhận dữ liệu (hết giấy, mở nắp, máy in đang lỗi hoặc mạng quá yếu)"
            }
        }
    }

    public let ip: String
    public let port: UInt16

    private var connection: NWConnection?
    private(set) public var state: State = .idle

    // Serial queue to ensure thread-safety for this connection
    private let queue: DispatchQueue

    /// Một job đang chờ gửi. Giữ kèm completion để trả kết quả THẬT về Dart thay vì
    /// báo thành công lạc quan rồi im lặng khi lỗi.
    private struct Job {
        let data: Data
        let completion: ((Bool, Error?) -> Void)?
        /// Số lần đã thử gửi lại job này.
        var attempts: Int = 0
        /// Hỏi cảm biến giấy/nắp trước khi gửi (chỉ bật cho bill / phiếu bếp).
        var checkPaper: Bool = false
        var paperChecked: Bool = false
        /// Số thứ tự lúc đẩy xuống TCP, để hẹn xác nhận RIÊNG từng job (xem `pendingConfirmJobs`).
        var ticket: Int = 0
    }

    /// Trạng thái cảm biến giấy/nắp đọc được bằng `DLE EOT 2` + `DLE EOT 4`.
    enum PaperStatus { case ok, nearEnd, paperEnd, coverOpen, unknown }

    /// Đang chờ trả lời `DLE EOT`: nhận byte đọc được từ máy in. nil = không hỏi gì,
    /// byte tới lúc đó bị bỏ qua.
    private var probeHandler: ((Data) -> Void)?
    /// Đã có một lệnh `receive` đang chờ trên `connection` hiện tại.
    private var receiveOutstanding = false
    /// LAN tính thêm thời gian khứ hồi trên Wi-Fi đông. Máy không trả lời -> vẫn in.
    private let paperProbeTimeout: TimeInterval = 0.8

    /// Gửi job theo từng gói [sendChunkBytes]; MỘT GÓI không xuống được TCP trong [chunkStallSeconds]
    /// (máy in ngừng đọc hẳn: hết giấy, mở nắp, máy lỗi) mới coi là kẹt — giống Android
    /// (`LanSocketConnection.writeFully`: gói nhỏ, 10s/gói).
    ///
    /// Trước đây canh giờ CẢ JOB theo dung lượng (10s + 64KB/s). Máy in nhiệt chỉ đọc nhanh bằng tốc
    /// độ in ra giấy, nên bill dài (đơn 67 món ≈ 500KB lệnh ảnh, ~84cm giấy) chưa gửi xong đã bị coi
    /// là kẹt: app huỷ socket giữa lệnh ảnh `GS v 0` -> máy in ra RÁC rồi treo ~2 phút (đo trên
    /// Xprinter, 01/12). Canh theo gói thì máy còn nhận đều là gửi tiếp, bill dài bao nhiêu cũng được.
    ///
    /// 45s chứ không 10s như Android: `contentProcessed` của NWConnection chỉ báo khi bộ đệm gửi của
    /// hệ thống (cỡ trăm KB) đã rút bớt nhiều, không phải ngay khi có chỗ cho gói sau. Máy in đọc
    /// 12KB/s đo được ~10s mỗi gói, 6KB/s tới ~33s -> hạn ngắn cắt nhầm máy in chậm mà vẫn đang in.
    private static let chunkStallSeconds: Double = 45
    private static let sendChunkBytes = 16 * 1024
    /// Đánh số từng lần gửi để canh giờ và completion của NWConnection không cùng xử lý
    /// một lần gửi hai lần. Chỉ đọc / ghi trong `queue`.
    private var sendSeq = 0
    private var activeSendId: Int?
    /// Số thứ tự gói đang chờ của lần gửi hiện tại: canh giờ của gói đã xong thì bỏ qua.
    private var activeChunkSeq = 0

    // write queue
    private var writeQueue: [Job] = []
    private var isWriting: Bool = false

    /// true khi chưa gửi job nào trên socket hiện tại — dùng để chèn `ESC @` xóa bộ đệm
    /// còn sót của lần in trước (xem `flushQueue`).
    private var isFirstJobOnSocket: Bool = true

    /// Các job đã đẩy xuống TCP và đang chờ xác nhận máy in không đóng kết nối (theo thứ tự gửi).
    /// Gửi dồn nhiều job thì NHIỀU job cùng chờ. Trước đây chỉ có MỘT ô (`pendingConfirmJob`) nên job
    /// sau ghi đè job trước: completion của job trước không bao giờ được gọi (4 bill gửi dồn chỉ 1 bill
    /// được báo xong, ba bill kia treo "đang in" tới khi hết hạn dù giấy đã ra) và nếu máy in reset thì
    /// các job bị ghi đè cũng không được thử lại.
    /// Nếu máy in reset trong lúc chờ thì TẤT CẢ được coi là CHƯA in và đem retry đúng thứ tự.
    private var pendingConfirmJobs: [Job] = []
    private var confirmSeq = 0

    /// Thời gian chờ sau khi đẩy xong dữ liệu để phát hiện máy in reset kết nối (do thiết
    /// bị khác đang giữ kênh in). Máy in từ chối gần như tức thì nên 400ms là đủ.
    private let acceptConfirmDelay: TimeInterval = 0.4

    // connection timeout — 6s (trước là 4s): Wi-Fi đông hay trễ vọt 1–2s, đủ để NWConnection
    // gửi lại SYN vài lần trong một lượt thử.
    private let connectionTimeout: TimeInterval = 6
    /// Một lượt bắt tay tối đa ngần này rồi mở socket mới (xem `startConnectAttempt`).
    private let connectAttemptTimeout: TimeInterval = 1.2
    private var connectDeadline: DispatchTime = .now()

    // MARK: - Retry có giới hạn + backoff
    // TRƯỚC ĐÂY: send lỗi → đẩy data về đầu queue → connect() → lỗi nữa → lặp VÔ HẠN,
    // không giới hạn số lần, không giãn nhịp. Khi 2 điện thoại tranh socket 9100 thì cả
    // hai cùng rơi vào vòng này và liên tục đập vào máy in, càng làm nhau khó kết nối.
    private let maxAttempts = 4
    /// Máy in BẬN (đang in cho điện thoại khác, từ chối socket này): thử nhiều lần hơn. Một bill chỉ in vài
    /// giây, nên chờ thêm gần như chắc chắn tới lượt; bỏ cuộc sau ~3s khiến bill thứ 3-4 của cửa hàng đông
    /// nhân viên báo lỗi dù máy in chỉ đang bận (đo trên bộ giả lập: ~9% bill lỗi dù mạng tốt). Khoảng
    /// cách giữa các lần thử bị chặn trên (`maxBusyRetryDelay`) để không chờ thừa khi máy in đã rảnh.
    /// Tổng thời gian tối đa ~15-20s, vẫn dưới hạn 60s của tầng Dart.
    private let maxBusyAttempts = 12
    private let maxBusyRetryDelay: TimeInterval = 1.5
    /// Hết giờ / không có đường tới máy in: tối đa 1 lần thử lại (mỗi lượt đã chờ cả
    /// `connectionTimeout`). Thử đủ `maxAttempts` như "máy in bận" làm bill bị treo ~30s.
    private let maxTimeoutRetries = 1
    /// Giãn dần: 0.4s, 0.8s, 1.6s. Cho thiết bị đang giữ socket kịp in xong và nhả ra.
    private let retryBaseDelay: TimeInterval = 0.4

    // MARK: - Nhả socket sau khi in
    // Máy in nhiệt LAN hầu hết chỉ nhận 1 kết nối TCP trên port 9100. Giữ socket thường
    // trực làm mọi thiết bị khác không kết nối được. Nhả ngay khi hàng đợi rỗng biến
    // "tranh socket" thành "xếp hàng ngắn" — mô hình các POS nhiều thiết bị vẫn dùng.
    /// Chờ một nhịp ngắn trước khi đóng: nếu có job kế tiếp (in liên tiếp nhiều đơn)
    /// thì tái dùng socket đang mở thay vì đóng/mở lại liên tục.
    private let idleCloseDelay: TimeInterval = 0.25
    /// Socket vừa mở mà CHƯA có job nào: giữ lâu hơn để job đang chuẩn bị đi luôn trên socket này.
    /// Dart nối trước (`connectLan`) rồi mới dựng/nhị phân hoá ảnh bill (bill dài mất vài trăm ms);
    /// nhả sau 0,25s thì job tới phải mở socket MỚI ngay sau khi vừa đóng (đo 01/12: Xprinter, mở–
    /// đóng–mở trong ~0,5s rồi lần gửi đó hỏng giữa chừng). Giữ thêm chỉ chặn thiết bị khác ≤ 3s.
    private let firstJobGraceDelay: TimeInterval = 3
    private var idleCloseWork: DispatchWorkItem?
    /// Số byte đã gửi trên socket hiện tại — để ước lượng thời gian máy in cần đọc hết
    /// trước khi đóng hẳn socket (xem `scheduleIdleCloseIfNeeded`).
    private var bytesOnSocket = 0

    /// Máy in có lần gửi bị đứt giữa chừng (bộ đệm máy có thể còn dở lệnh ảnh): dùng sổ LƯU BỀN
    /// [PrintDirtyStore] (sống sót cả khi app bị kill) dùng chung mọi kết nối (manager có thể tạo
    /// kết nối mới cho cùng IP).
    /// Khoá trong sổ [PrintDirtyStore]: IP máy in (cổng 9100 như thực tế); cổng khác thì kèm cổng.
    private var dirtyKey: String { port == 9100 ? ip : "\(ip):\(port)" }

    private static func markDirty(_ key: String) {
        PrintDirtyStore.mark(key)
    }
    /// Chờ máy in đọc hết dữ liệu và tự đóng phía nó sau FIN: tối thiểu / tốc độ đọc tối
    /// thiểu giả định / tối đa.
    private static let drainBaseSeconds: TimeInterval = 3
    private static let drainMinBytesPerSecond: Double = 16_000
    private static let drainMaxSeconds: TimeInterval = 30
    /// true = tự đóng socket khi in xong. Tắt đi nếu muốn giữ kết nối độc quyền.
    public var releaseSocketWhenIdle: Bool = true

    // Callbacks
    public var onConnected: (() -> Void)?
    public var onDisconnected: ((_ error: Error?) -> Void)?
    /// Bỏ cuộc vì không tới được máy in (timeout / unreachable) — máy có thể đã tắt hoặc
    /// đổi IP. Gọi trên queue của connection.
    public var onUnreachable: ((_ kind: FailureKind) -> Void)?

    // Hàng đợi completion cho connect(). Mọi caller gọi connect() trong khi đang
    // .connecting đều được thêm vào đây và fire CHÍNH XÁC 1 lần khi connected/failed/timeout.
    // Tránh lỗi: gọi connect() nhiều lần làm callback bị ghi đè và caller treo vô hạn.
    private var connectCompletions: [(Bool) -> Void] = []

    /// Lỗi của lần connect gần nhất, dùng để phân loại busy vs unreachable.
    private var lastConnectError: Error?

    // MARK: - Initialization
    public init(ip: String, port: UInt16 = 9100, queueLabel: String? = nil) {
        self.ip = ip
        self.port = port
        let label = queueLabel ?? "lan.printer." + ip
        self.queue = DispatchQueue(label: label)
    }

    deinit {
        idleCloseWork?.cancel()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        // Manager bỏ connection khỏi map ngay sau disconnect() -> object có thể bị giải
        // phóng trước khi khối async (weak self) chạy. Caller đang chờ vẫn phải nhận kết quả.
        let pendingConnects = connectCompletions
        var pendingJobs = writeQueue
        pendingJobs.insert(contentsOf: pendingConfirmJobs, at: 0)
        if !pendingConnects.isEmpty || !pendingJobs.isEmpty {
            DispatchQueue.main.async {
                for c in pendingConnects { c(false) }
                for job in pendingJobs {
                    job.completion?(false, SendError(kind: .unreachable, underlying: nil))
                }
            }
        }
    }

    // MARK: - Connect / Disconnect
    /// TCP tới máy in trong mạng nội bộ: IP nội bộ (10.x, 172.16-31.x, 192.168.x,
    /// 169.254.x) thì cấm đi qua 4G. Khi Wi-Fi của quán không có internet, iOS có
    /// thể ưu tiên 4G và gửi nhầm lệnh in ra mạng di động (không bao giờ tới máy
    /// in). Không ép hẳn `.wifi` để iPad cắm mạng dây (Ethernet) vẫn in được.
    static func lanTcpParameters(for ip: String) -> NWParameters {
        let params = NWParameters.tcp
        if isPrivateIPv4(ip) {
            params.prohibitedInterfaceTypes = [.cellular]
        }
        return params
    }

    static func isPrivateIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (192, 168), (169, 254): return true
        case (172, let b) where (16...31).contains(b): return true
        default: return false
        }
    }

    public func connect() {
        connect(completion: nil)
    }

    // connect với completion: gọi đúng 1 lần với kết quả thành công/thất bại.
    // An toàn khi gọi nhiều lần: nếu đang .connecting, completion mới được xếp
    // vào hàng đợi và fire cùng các caller khác. Nếu đã .connected, fire ngay true.
    public func connect(completion: ((Bool) -> Void)?) {
        queue.async { [weak self] in
            guard let self = self else { return }
            // Sắp mở lại socket → hủy lệnh đóng do rảnh đang chờ.
            self.cancelIdleClose()

            if self.state == .connected {
                if let c = completion { DispatchQueue.main.async { c(true) } }
                return
            }
            if let c = completion { self.connectCompletions.append(c) }
            // Đang connect dở → chỉ xếp hàng completion, không khởi tạo lại.
            if self.state == .connecting { return }
            self.state = .connecting
            self.lastConnectError = nil
            print("[LANPrinterConnection] 🔗 Connecting to \(self.ip):\(self.port)...")

            self.connectDeadline = .now() + self.connectionTimeout
            self.startConnectAttempt()
        }
    }

    /// Một lượt bắt tay TCP. Máy in vừa khởi động lại mạng (VD vừa đặt IP mới) hay bỏ qua
    /// gói SYN đầu; TCP tự gửi lại SYN theo nhịp giãn dần (1s, 2s, 4s...) nên một kết nối
    /// có thể chờ hết cả [connectionTimeout] dù máy đã sẵn sàng từ giây thứ 3 (đo được:
    /// Gprinter vừa đổi IP mất 6s, lần nối kế tiếp được ngay). Chia thành các lượt ngắn
    /// [connectAttemptTimeout], mỗi lượt một socket mới (SYN đi ngay), trong tổng hạn cũ.
    /// Socket chưa bắt tay xong thì chưa có byte nào tới máy in nên bỏ đi không ảnh hưởng.
    /// Phải gọi từ trong self.queue.
    private func startConnectAttempt() {
        let host = NWEndpoint.Host(self.ip)
        let nwPort = NWEndpoint.Port(rawValue: self.port) ?? .init(integerLiteral: 9100)
        let params = LANPrinterConnection.lanTcpParameters(for: self.ip)
        params.allowLocalEndpointReuse = true

        let connection = NWConnection(host: host, port: nwPort, using: params)
        self.connection = connection

        connection.stateUpdateHandler = { [weak self] newState in
            guard let self = self else { return }
            // Bỏ qua callback của socket đã bị thay thế — tránh một socket cũ
            // đang tắt ghi đè state của socket mới vừa mở.
            guard connection === self.connection else { return }
            switch newState {
            case .ready:
                self.state = .connected
                // Socket mới → job kế tiếp phải chèn `ESC @` để xóa bộ đệm còn sót.
                self.isFirstJobOnSocket = true
                self.bytesOnSocket = 0
                print("[LANPrinterConnection] ✅ Connected to \(self.ip)")
                self.onConnected?()
                self.fireConnectCompletions(true)
                self.flushQueue()
            case .failed(let error):
                self.handleConnectFailure(error)
            case .waiting(let error):
                // NWConnection "chờ" = không kết nối được ngay (bị từ chối vì thiết bị khác
                // đang giữ máy in, hoặc không có đường mạng) và sẽ tự đợi mạng đổi. Trước
                // đây bỏ qua trạng thái này nên lần nào cũng chờ hết connectionTimeout mới
                // retry. Xử lý như lỗi để retry/backoff của ta quyết định ngay.
                guard self.state == .connecting else { break }
                print("[LANPrinterConnection] ⏳ \(self.ip) chưa kết nối được (\(error)), xử lý như lỗi")
                self.handleConnectFailure(error)
            case .cancelled:
                self.state = .disconnected
                print("[LANPrinterConnection] ⏹️ Disconnected from \(self.ip)")
                self.onDisconnected?(nil)
                self.connection = nil
                self.fireConnectCompletions(false)
                // Socket đóng do rảnh là bình thường; chỉ báo lỗi khi còn job dở.
                self.scheduleRetryOrFail(error: nil)
            default:
                break
            }
        }

        connection.start(queue: self.queue)

        let remaining = max(0.1, connectDeadline.uptimeNanoseconds > DispatchTime.now().uptimeNanoseconds
            ? Double(connectDeadline.uptimeNanoseconds - DispatchTime.now().uptimeNanoseconds) / 1e9
            : 0)
        let wait = min(connectAttemptTimeout, remaining)
        self.queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self = self else { return }
            guard connection === self.connection, self.state == .connecting else { return }
            // Còn thời gian: bỏ socket đang chờ SYN, mở socket mới.
            if DispatchTime.now() + 0.3 < self.connectDeadline {
                print("[LANPrinterConnection] 🔁 \(self.ip) chưa trả lời bắt tay, mở lại kết nối")
                connection.stateUpdateHandler = nil
                connection.cancel()
                self.connection = nil
                self.startConnectAttempt()
                return
            }
            print("[LANPrinterConnection] ⏱️ Connection timeout to \(self.ip)")
            let timeoutError = NSError(
                domain: "LANPrinterConnection", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Connection timeout"]
            )
            self.state = .failed
            self.lastConnectError = timeoutError
            self.onDisconnected?(timeoutError)
            self.teardownConnection()
            self.fireConnectCompletions(false)
            self.scheduleRetryOrFail(error: timeoutError)
        }
    }

    /// Kết nối (hoặc socket đang dùng) lỗi. Phải gọi từ trong self.queue.
    private func handleConnectFailure(_ error: NWError) {
        self.state = .failed
        self.lastConnectError = error
        // Không còn job nào chờ → đây là socket của một job ĐÃ GỬI XONG đang
        // được máy in đóng lại (RAW/JetDirect thường reset thay vì FIN sạch sau
        // khi nhận hết job). Đó là hành vi BÌNH THƯỜNG, không phải lỗi in; log
        // "❌ Connection failed" ở đây làm tưởng lần in vừa rồi thất bại.
        // Job vừa đẩy xuống TCP nhưng máy in ĐÓNG NGAY → nó chưa được in (thiết
        // bị khác đang giữ kênh in). Đưa lại đầu hàng đợi để retry theo backoff,
        // thay vì báo thành công giả và mất job im lặng.
        // Kết nối chết khi đang gửi / vừa gửi xong: máy in có thể còn dở một lệnh ảnh.
        if !self.pendingConfirmJobs.isEmpty || self.isWriting { Self.markDirty(self.dirtyKey) }
        if !self.pendingConfirmJobs.isEmpty {
            self.writeQueue.insert(contentsOf: self.pendingConfirmJobs, at: 0)
            print("[LANPrinterConnection] ↩️ Máy in \(self.ip) đóng ngay sau khi nhận — \(self.pendingConfirmJobs.count) job chưa in, sẽ thử lại")
            self.pendingConfirmJobs.removeAll()
        }
        let hasPendingWork = !self.writeQueue.isEmpty || self.isWriting
        if hasPendingWork {
            print("[LANPrinterConnection] ❌ Connection failed to \(self.ip): \(error)")
            self.onDisconnected?(error)
        } else {
            print("[LANPrinterConnection] ⏹️ Máy in \(self.ip) đã đóng kết nối sau khi nhận xong job")
        }
        self.teardownConnection()
        self.fireConnectCompletions(false)
        // Máy in bận/tắt → thử lại theo backoff thay vì bỏ job im lặng.
        // (scheduleRetryOrFail tự return ngay nếu hàng đợi rỗng.)
        self.scheduleRetryOrFail(error: error)
    }

    /// Đóng socket hiện tại và bỏ tham chiếu. Phải gọi từ trong self.queue.
    private func teardownConnection() {
        receiveOutstanding = false
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    // Fire toàn bộ completion đang chờ đúng 1 lần (trên main thread), rồi xóa hàng đợi.
    // Phải được gọi từ trong self.queue.
    private func fireConnectCompletions(_ success: Bool) {
        guard !connectCompletions.isEmpty else { return }
        let pending = connectCompletions
        connectCompletions.removeAll()
        DispatchQueue.main.async {
            for c in pending { c(success) }
        }
    }

    public func disconnect() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelIdleClose()
            if !self.pendingConfirmJobs.isEmpty || self.isWriting { Self.markDirty(self.dirtyKey) }
            self.teardownConnection()
            self.state = .disconnected
            // Đang connect dở mà bị ngắt -> timeout không còn fire (connection đã nil),
            // phải trả kết quả cho caller đang chờ, nếu không connectLan treo vĩnh viễn.
            self.fireConnectCompletions(false)
            // Job chưa gửi bị hủy theo yêu cầu người dùng → trả lỗi cho caller đang chờ.
            if !self.pendingConfirmJobs.isEmpty {
                self.writeQueue.insert(contentsOf: self.pendingConfirmJobs, at: 0)
                self.pendingConfirmJobs.removeAll()
            }
            let dropped = self.writeQueue
            self.writeQueue.removeAll()
            self.isWriting = false
            if !dropped.isEmpty {
                DispatchQueue.main.async {
                    for job in dropped {
                        job.completion?(false, SendError(kind: .unreachable, underlying: nil))
                    }
                }
            }
        }
    }

    // MARK: - Sending Data
    public func send(data: Data, checkPaper: Bool = false,
                     completion: ((_ success: Bool, _ error: Error?) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self = self else { return }
            print("[LANPrinterConnection] 📤 Queueing \(data.count) bytes to \(self.ip)")
            self.cancelIdleClose()
            self.writeQueue.append(Job(data: data, completion: completion, checkPaper: checkPaper))
            if self.state == .connected {
                self.flushQueue()
            } else if self.state != .connecting {
                // Socket đã nhả sau lần in trước (hoặc chưa từng mở) → mở lại để gửi.
                self.connect()
            }
        }
    }

    // Flush sends queued data sequentially, handling chunking and avoiding concurrent writes
    private func flushQueue() {
        guard !isWriting else { return }
        guard state == .connected else {
            if !writeQueue.isEmpty {
                print("[LANPrinterConnection] ⚠️ Queue not empty but connection not ready. State: \(state)")
            }
            return
        }
        guard !writeQueue.isEmpty else {
            // In xong hết → nhả socket cho thiết bị khác dùng.
            scheduleIdleCloseIfNeeded()
            return
        }

        isWriting = true
        var job = writeQueue.removeFirst()
        job.attempts += 1

        // Hết giấy / mở nắp: KHÔNG gửi job. Nhiều máy vẫn nhận dữ liệu vào bộ nhớ rồi in
        // khi thay giấy xong -> phiếu ra trễ, nhân viên đã in lại thì ra 2 phiếu.
        if job.checkPaper && !job.paperChecked {
            job.paperChecked = true
            let probing = job
            probePaperStatus { [weak self] status in
                guard let self = self else { return }
                self.isWriting = false
                if status == .paperEnd || status == .coverOpen {
                    let kind: FailureKind = status == .paperEnd ? .paperEnd : .coverOpen
                    print("[LANPrinterConnection] 🧻 Máy in \(self.ip): \(kind.rawValue), không gửi job")
                    DispatchQueue.main.async {
                        probing.completion?(false, SendError(kind: kind, underlying: nil))
                    }
                    self.flushQueue()
                    return
                }
                // Gửi tiếp: đưa job về đầu hàng đợi (lần thử này chưa tính).
                var again = probing
                again.attempts -= 1
                self.writeQueue.insert(again, at: 0)
                if self.state == .connected {
                    self.flushQueue()
                } else if self.state != .connecting {
                    self.connect()
                }
            }
            return
        }

        // Job ĐẦU TIÊN trên một socket vừa mở phải bắt đầu bằng `ESC @` (initialize).
        //
        // Lần in trước có thể đã bị cắt giữa dòng (máy in reset kết nối, hoặc thiết bị khác
        // ngắt), để lại BYTE DỞ trong bộ đệm máy in — thường là phần đuôi của một lệnh
        // `GS v 0` chưa đủ số byte đã khai báo. Máy in vẫn đang đợi cho đủ, nên nó ăn luôn
        // phần đầu của bill mới và in ra ký tự rác; các bill sau đó lại bình thường vì bộ
        // đệm đã sạch. Đúng triệu chứng "lần đầu kết nối lại in linh tinh, sau đó in bình
        // thường". `ESC @` hủy mọi lệnh dở và đưa máy in về trạng thái mặc định.
        let data: Data
        //
        // NHƯNG máy đang dở lệnh ảnh thì `ESC @` cũng bị nuốt làm dữ liệu ảnh (đã gặp: máy
        // đóng kết nối giữa bill, native gửi lại cả bill -> nửa bill + rác). Lần gửi trước tới
        // máy này đứt giữa chừng ([markDirty]) thì lấp trước bằng 0x00 đủ cho mọi dải ảnh
        // còn thiếu (128 dòng × 80 byte) rồi mới `ESC @`; 0x00 thừa là lệnh rỗng, máy bỏ qua.
        // Xả theo SỔ BỀN (sống sót cả khi app bị kill), nhưng CHỈ ở job đầu trên một socket mới: cùng một
        // luồng TCP thì byte của job trước luôn tới máy in trước byte của job sau, nên job sau không cần xả
        // (xả thừa mỗi job gửi dồn tốn thêm 16KB và chen một `ESC @` giữa các bill).
        //
        // Với lệnh ESC/POS (bắt đầu bằng `ESC @` như plugin dựng) thì xả LUÔN ở job đầu trên socket mới,
        // không phụ thuộc điện thoại này có biết máy in còn dở hay không: sổ "in dở" nằm trên TỪNG điện
        // thoại, mà cửa hàng đông nhân viên thì điện thoại khác có thể vừa để máy in dở dang một lệnh ảnh
        // (rớt Wi-Fi, bị kill...). Chỉ điện thoại bị đứt biết cờ; điện thoại in kế tiếp không biết thì
        // bill ra rác (đo trên bộ giả lập nhiều thiết bị). 0x00 là lệnh rỗng nên máy sạch bỏ qua. Lệnh
        // khác (tem TSPL) vẫn chỉ xả khi chính điện thoại này biết là dở.
        let isEscPos = job.data.starts(with: [0x1B, 0x40])
        let needFlush = isFirstJobOnSocket && (isEscPos || PrintDirtyStore.isDirty(dirtyKey))
        if isFirstJobOnSocket {
            isFirstJobOnSocket = false
            var prefixed = Data()
            if needFlush {
                prefixed.append(Data(count: PrintDirtyStore.flushZeros))
                print("[LANPrinterConnection] 🧽 Xả bộ đệm máy in \(ip) trước job đầu trên socket mới")
            }
            prefixed.append(contentsOf: [0x1B, 0x40]) // ESC @
            prefixed.append(job.data)
            data = prefixed
            print("[LANPrinterConnection] 🧹 Thêm ESC @ đầu job để xóa bộ đệm còn sót của \(ip)")
        } else {
            data = job.data
        }
        // Ghi sổ "đang in dở" TRƯỚC byte đầu (một lần cho cả job, ghi đĩa ngay): app bị kill /
        // crash giữa chừng thì lần in sau vẫn biết mà xả. Chỉ xoá khi máy in đã nhận job
        // (xem xác nhận bên dưới); mọi lỗi / gián đoạn ở giữa đều để lại cờ.
        if job.data.count >= PrintDirtyStore.armThresholdBytes { Self.markDirty(dirtyKey) }
        bytesOnSocket += data.count
        print("[LANPrinterConnection] 📨 Sending \(data.count) bytes to \(ip) (lần \(job.attempts))...")

        // Gửi theo gói, canh giờ TỪNG GÓI (xem [chunkStallSeconds]): máy in nhận kết nối mà ngừng
        // nhận dữ liệu thì không treo mãi (trước kia `isWriting` giữ nguyên nên MỌI lệnh in sau tới
        // máy này xếp hàng chờ mãi), mà máy in chậm vẫn nhận đều thì không bị cắt ngang bill dài.
        sendSeq += 1
        let sendId = sendSeq
        activeSendId = sendId
        sendChunks(data, from: 0, on: connection, sendId: sendId, job: job) { [weak self] error in
            guard let self = self else { return }
            self.activeSendId = nil
            self.isWriting = false
            if let err = error {
                print("[LANPrinterConnection] ❌ Send error: \(err)")
                Self.markDirty(self.dirtyKey)
                self.teardownConnection()
                self.state = .failed
                self.onDisconnected?(err)

                // KHÔNG gửi lại job đã bắt đầu truyền. `contentProcessed` báo lỗi sau khi
                // dữ liệu đã được đẩy xuống tầng TCP, nên máy in CÓ THỂ đã nhận và in một
                // phần. Gửi lại toàn bộ sẽ nối nửa hóa đơn cũ với hóa đơn mới → in ra rác,
                // đúng họ lỗi với bug BLE. An toàn hơn là báo lỗi để người dùng tự quyết.
                DispatchQueue.main.async {
                    job.completion?(false, SendError(kind: .partiallySent, underlying: err))
                }
                // Các job CHƯA gửi byte nào vẫn thử lại được sau khi kết nối lại.
                if !self.writeQueue.isEmpty { self.connect() }
            } else {
                // `contentProcessed` KHÔNG có lỗi chỉ nghĩa là dữ liệu đã xuống tầng TCP của
                // iOS — KHÔNG phải máy in đã nhận và in.
                //
                // Máy in này ACCEPT nhiều socket cùng lúc nhưng chỉ MỘT socket được in; các
                // socket còn lại bị nó đóng ngay khi có byte tới (đã kiểm chứng: accept 3/3
                // socket, gửi thì "Broken pipe"). Khi thiết bị khác đang giữ kênh in, iOS vẫn
                // thấy ✅ Connected + ✅ Finished sending nhưng GIẤY KHÔNG RA GÌ. Báo
                // success ở đây là BÁO THÀNH CÔNG GIẢ và job bị mất im lặng.
                //
                // Vì vậy chờ một nhịp ngắn: nếu máy in reset kết nối trong khoảng này thì
                // coi như job CHƯA vào được máy in và cho retry (backoff sẽ đợi thiết bị kia
                // in xong). Còn kết nối vẫn sống thì mới coi là gửi thành công.
                print("[LANPrinterConnection] 📦 Đã đẩy xong xuống TCP, chờ xác nhận máy in nhận...")
                var waiting = job
                self.confirmSeq += 1
                waiting.ticket = self.confirmSeq
                self.pendingConfirmJobs.append(waiting)
                let ticket = waiting.ticket
                self.queue.asyncAfter(deadline: .now() + self.acceptConfirmDelay) { [weak self] in
                    guard let self = self else { return }
                    // Đã bị `.failed` / disconnect xử lý (đưa lại hàng đợi) thì không còn trong danh sách.
                    guard let idx = self.pendingConfirmJobs.firstIndex(where: { $0.ticket == ticket }) else { return }
                    let confirming = self.pendingConfirmJobs.remove(at: idx)
                    guard self.state == .connected else {
                        // Job còn trong danh sách mà socket không còn `connected` thì socket đã được NHẢ CÓ CHỦ ĐÍCH
                        // (đóng êm sau khi gửi hết). Mất kết nối thật đã đi qua `.failed` / `disconnect()`, các
                        // job chờ đã được đưa lại hàng đợi nên không còn ở đây. Báo xong, KHÔNG gửi lại (in trùng).
                        DispatchQueue.main.async { confirming.completion?(true, nil) }
                        return
                    }
                    // KHÔNG xoá sổ "in dở" ở đây: `contentProcessed` + 0.4s chỉ nghĩa là dữ liệu đã xuống
                    // TCP của iOS và kết nối chưa bị reset, chưa phải máy in đã nhận HẾT (đơn dài còn hàng
                    // chục KB trong bộ đệm gửi; máy in ngừng đọc vì hết giấy thì phần đuôi nằm đó mãi).
                    // Sổ chỉ được xoá khi máy in tự đóng kết nối sau FIN, tức đã đọc hết (xem
                    // `scheduleIdleCloseIfNeeded`).
                    print("[LANPrinterConnection] ✅ Máy in \(self.ip) đã nhận job")
                    DispatchQueue.main.async { confirming.completion?(true, nil) }
                    self.flushQueue()
                }
            }
        }
    }

    /// Gửi [data] từ [offset] theo từng gói [sendChunkBytes] trên CÙNG socket [conn] (socket đổi giữa
    /// chừng thì phần còn lại không được đi sang socket mới — máy in sẽ nhận nửa sau lệnh ảnh). Gói sau
    /// chỉ gửi khi gói trước đã xuống TCP (`contentProcessed`), tức máy in vẫn đang đọc. Mỗi gói có
    /// canh giờ riêng [chunkStallSeconds]: hết hạn thì huỷ socket, báo `.stalled` và KHÔNG gọi [done].
    /// Còn lại gọi [done] đúng một lần: `nil` = đã đẩy hết xuống TCP, có lỗi = đứt giữa chừng.
    /// Phải gọi từ trong self.queue (completion của NWConnection cũng chạy trên queue này).
    private func sendChunks(_ data: Data, from offset: Int, on conn: NWConnection?, sendId: Int,
                            job: Job, done: @escaping (Error?) -> Void) {
        guard activeSendId == sendId else { return }
        let end = min(offset + Self.sendChunkBytes, data.count)
        activeChunkSeq += 1
        let chunkSeq = activeChunkSeq
        queue.asyncAfter(deadline: .now() + Self.chunkStallSeconds) { [weak self] in
            guard let self = self, self.activeSendId == sendId, self.activeChunkSeq == chunkSeq else { return }
            self.activeSendId = nil
            print("[LANPrinterConnection] ⏱️ Máy in \(self.ip) không nhận thêm dữ liệu trong " +
                  "\(Int(Self.chunkStallSeconds))s (đã gửi \(offset)/\(data.count) bytes), huỷ kết nối")
            self.isWriting = false
            Self.markDirty(self.dirtyKey)
            self.teardownConnection()
            self.state = .failed
            DispatchQueue.main.async {
                job.completion?(false, SendError(kind: .stalled, underlying: nil))
            }
            if !self.writeQueue.isEmpty { self.connect() }
        }
        // Socket chưa có (không lẽ xảy ra khi state == .connected): không gửi gì, canh giờ trên tự báo kẹt.
        guard let conn = conn else { return }
        conn.send(content: data.subdata(in: offset..<end), completion: .contentProcessed({ [weak self] error in
            // Đã bị canh giờ xử lý (huỷ kết nối làm lần gửi kết thúc kèm lỗi): bỏ qua.
            guard let self = self, self.activeSendId == sendId else { return }
            if error == nil && end < data.count {
                self.sendChunks(data, from: end, on: conn, sendId: sendId, job: job, done: done)
            } else {
                done(error)
            }
        }))
    }

    // MARK: - Hỏi trạng thái giấy

    /// Hỏi cảm biến giấy/nắp trên CHÍNH socket sắp dùng để in, bằng lệnh thời gian thực
    /// `DLE EOT 2` (nguyên nhân offline) + `DLE EOT 4` (cuộn giấy). Máy in trả lời cả khi
    /// đang dừng vì hết giấy / mở nắp. Không trả lời trong [paperProbeTimeout] ->
    /// `.unknown` (vẫn in như cũ). Phải gọi từ trong self.queue; [done] chạy trên self.queue.
    private func probePaperStatus(_ done: @escaping (PaperStatus) -> Void) {
        guard let conn = connection else { done(.unknown); return }
        // Hỏi TỪNG câu và chấp nhận trả lời lẻ: nhiều máy giá rẻ chỉ hiểu DLE EOT 4.
        // Cuộn giấy hỏi trước — không trả lời thì máy không hỗ trợ, khỏi hỏi tiếp.
        askRealtimeStatus(4, on: conn) { [weak self] roll in
            guard let self = self else { return }
            guard let roll = roll else { done(.unknown); return }
            self.askRealtimeStatus(2, on: conn) { offline in
                let status: PaperStatus
                if let o = offline, o & 0x04 != 0 { status = .coverOpen }
                else if roll & 0x60 != 0 || (offline ?? 0) & 0x20 != 0 { status = .paperEnd }
                else if roll & 0x0C != 0 { status = .nearEnd }
                else { status = .ok }
                done(status)
            }
        }
    }

    /// Gửi `DLE EOT n` và chờ MỘT byte trạng thái hợp lệ (bit 1, bit 4 = 1; bit 0, bit 7 = 0).
    /// nil nếu hết [paperProbeTimeout]. Gọi và trả kết quả trên self.queue.
    private func askRealtimeStatus(_ n: UInt8, on conn: NWConnection, _ done: @escaping (UInt8?) -> Void) {
        var finished = false
        let finish: (UInt8?) -> Void = { [weak self] value in
            guard !finished else { return }
            finished = true
            self?.probeHandler = nil
            done(value)
        }
        probeHandler = { data in
            if let b = data.first(where: { $0 & 0x93 == 0x12 }) { finish(b) }
        }
        conn.send(content: Data([0x10, 0x04, n]), completion: .contentProcessed({ error in
            if error != nil { finish(nil) }
        }))
        ensureReceive(on: conn)
        queue.asyncAfter(deadline: .now() + paperProbeTimeout) { finish(nil) }
    }

    /// Giữ đúng MỘT lệnh `receive` chờ trên [conn] trong lúc đang hỏi trạng thái.
    private func ensureReceive(on conn: NWConnection) {
        guard !receiveOutstanding else { return }
        receiveOutstanding = true
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] data, _, isComplete, error in
            guard let self = self, conn === self.connection else { return }
            self.receiveOutstanding = false
            if let data = data, !data.isEmpty { self.probeHandler?(data) }
            if self.probeHandler != nil, error == nil, !isComplete { self.ensureReceive(on: conn) }
        }
    }

    // MARK: - Retry
    /// Kết nối thất bại: thử lại job đầu hàng đợi theo backoff, hoặc bỏ và báo lỗi
    /// khi đã quá số lần. Phải gọi từ trong self.queue.
    private func scheduleRetryOrFail(error: Error?) {
        guard !writeQueue.isEmpty else { return }
        let kind = Self.classify(error ?? lastConnectError)
        let attempts = writeQueue[0].attempts

        let noMoreRetries = (kind == .timeout || kind == .unreachable) && attempts >= maxTimeoutRetries
        let attemptLimit = kind == .busy ? maxBusyAttempts : maxAttempts
        guard attempts < attemptLimit, !noMoreRetries else {
            // Không tới được máy in (timeout / unreachable) -> các job còn lại cùng IP chắc
            // chắn cũng hỏng: báo lỗi CẢ hàng đợi ngay. Trước đây mỗi job tự chờ timeout
            // lại từ đầu (~12s/job), in N tem tới IP đã chết thì treo N x 12s không báo gì.
            let giveUpAll = kind == .timeout || kind == .unreachable
            let failed = giveUpAll ? writeQueue : [writeQueue[0]]
            writeQueue.removeFirst(failed.count)
            print("[LANPrinterConnection] 🚫 Bỏ \(failed.count) job tới \(ip) sau \(attempts) lần thử: \(kind.rawValue)")
            DispatchQueue.main.async {
                for job in failed {
                    job.completion?(false, SendError(kind: kind, underlying: error))
                }
            }
            if giveUpAll { onUnreachable?(kind) }
            // Còn job khác thì tiếp tục thử.
            if !writeQueue.isEmpty { connect() }
            return
        }

        // Backoff tăng dần theo số lần đã thử — nhường socket cho thiết bị đang in.
        // Cộng ngẫu nhiên 0–35%: nhiều thiết bị cùng thấy máy in bận không thử lại ĐÚNG cùng lúc.
        // Máy in bận: giãn dần nhưng chặn trên, và ngẫu nhiên rộng hơn (0.7-1.4) để nhiều điện thoại cùng bị
        // từ chối không thử lại đồng loạt rồi lại va nhau. Lỗi khác giữ cách cũ.
        let raw = retryBaseDelay * pow(2.0, Double(max(0, attempts - 1)))
        let delay = kind == .busy
            ? min(raw, maxBusyRetryDelay) * Double.random(in: 0.7...1.4)
            : raw * Double.random(in: 1.0...1.35)
        writeQueue[0].attempts = attempts + 1
        print("[LANPrinterConnection] 🔄 Thử lại \(ip) sau \(String(format: "%.1f", delay))s (lần \(attempts + 1)/\(attemptLimit), \(kind.rawValue))")
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, !self.writeQueue.isEmpty else { return }
            guard self.state != .connected, self.state != .connecting else { return }
            self.connect()
        }
    }

    /// Phân loại lỗi kết nối. `.refused`/timeout trên port 9100 gần như luôn là do thiết
    /// bị khác đang giữ socket, chứ không phải máy in offline — báo sai làm người dùng
    /// tưởng mất mạng hoặc máy in hỏng.
    private static func classify(_ error: Error?) -> FailureKind {
        guard let error = error else { return .busy }
        if let nwError = error as? NWError {
            switch nwError {
            case .posix(let code):
                switch code {
                case .ETIMEDOUT:
                    return .timeout
                case .ECONNREFUSED, .ECONNRESET, .EBUSY, .EADDRINUSE:
                    return .busy
                case .EHOSTDOWN, .EHOSTUNREACH, .ENETDOWN, .ENETUNREACH:
                    return .unreachable
                default:
                    return .unreachable
                }
            case .dns:
                return .unreachable
            default:
                return .unreachable
            }
        }
        // Timeout tự đặt (code -1): không có phản hồi nào trong connectionTimeout. Máy in bận
        // thường TỪ CHỐI ngay (ECONNREFUSED/RST, giờ bắt được qua .waiting), nên im lặng tới
        // hết giờ là dấu hiệu mạng yếu/mất hoặc máy in tắt.
        let ns = error as NSError
        if ns.domain == "LANPrinterConnection" && ns.code == -1 { return .timeout }
        return .unreachable
    }

    // MARK: - Idle close
    /// Hẹn đóng socket khi không còn job. Phải gọi từ trong self.queue.
    private func scheduleIdleCloseIfNeeded() {
        guard releaseSocketWhenIdle, state == .connected else { return }
        idleCloseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            // Còn job đang chờ xác nhận thì CHƯA nhả: nhả lúc này làm socket đóng trước khi job được xác nhận
            // (xác nhận xong sẽ gọi `flushQueue` -> hẹn nhả lại). Thiếu điều kiện này thì `idleCloseDelay`
            // phải luôn lớn hơn `acceptConfirmDelay`, nếu không job bị gửi lại và in trùng.
            guard self.writeQueue.isEmpty, !self.isWriting, self.pendingConfirmJobs.isEmpty,
                  self.state == .connected, let closing = self.connection else { return }
            print("[LANPrinterConnection] 💤 Nhả socket \(self.ip) để thiết bị khác dùng")
            // Đóng NHẸ NHÀNG, KHÔNG dùng cancel(). `contentProcessed` chỉ báo dữ liệu đã
            // được đẩy xuống tầng TCP, KHÔNG phải máy in đã nhận/in xong. Với đơn dài
            // (~85KB) còn hàng chục KB nằm trong buffer gửi của iOS và buffer nhận của máy
            // in. `cancel()` đóng CỨNG: huỷ luôn phần chưa flush và gửi RST -> máy in đang
            // đọc dở bị đứt giữa dòng, báo "Connection reset by peer" và BẢN IN CÓ THỂ BỊ
            // CẮT CỤT ĐOẠN CUỐI.
            //
            // `send(content: nil, isComplete: true)` gửi FIN sau khi toàn bộ dữ liệu đã
            // flush xong: máy in đọc hết những gì đã gửi, thấy EOF rồi tự đóng phía nó.
            // Đây cũng là cách máy in RAW/JetDirect nhận biết hết một job.
            //
            // Tách socket đang đóng khỏi `self.connection` NGAY: connect()/send() gọi trong
            // lúc chờ FIN sẽ mở socket MỚI. Trước đây khi FIN xong lại teardown
            // `self.connection` — tức socket MỚI đang connecting — mà không fire completion,
            // timeout cũng bỏ qua (connection đã nil) -> connectLan treo vĩnh viễn.
            //
            // KHÔNG cancel() ngay khi FIN "contentProcessed": callback đó chỉ báo FIN đã xếp
            // vào buffer gửi, trong buffer có thể còn hàng chục KB máy in chưa đọc (máy in
            // chậm). cancel() lúc đó huỷ luôn phần chưa gửi -> máy in nhận lệnh ảnh `GS v 0`
            // dở dang rồi in phần sau thành KÝ TỰ RÁC (đo được: 48240/98102 byte tới máy,
            // socket sống đúng ~1s = 0.4s xác nhận + 0.6s chờ nhả). Chờ máy in đọc hết và tự
            // đóng phía nó (receive báo isComplete / lỗi), có hạn theo dung lượng đã gửi.
            let budget = min(Self.drainMaxSeconds,
                             Self.drainBaseSeconds + Double(self.bytesOnSocket) / Self.drainMinBytesPerSecond)
            self.state = .disconnected
            self.connection = nil
            self.receiveOutstanding = false
            var closed = false
            // [drained] true = máy in tự đóng phía nó sau FIN, tức đã đọc HẾT mọi byte đã gửi: lúc đó
            // mới xoá sổ "in dở". Hết hạn chờ / lỗi (máy ngừng đọc vì hết giấy, rớt mạng...) thì phần
            // đuôi lệnh ảnh có thể chưa tới máy -> GIỮ cờ để lần in sau xả trước.
            let finish: (Bool) -> Void = { [weak self] drained in
                guard !closed else { return }
                closed = true
                closing.stateUpdateHandler = nil
                closing.cancel()
                guard let self = self else { return }
                self.queue.async {
                    if drained {
                        // Đang có job khác chạy trên socket mới thì sổ giờ thuộc về job đó (đã tự ghi sổ
                        // lúc bắt đầu): không xoá của nó.
                        if self.writeQueue.isEmpty, !self.isWriting, self.pendingConfirmJobs.isEmpty {
                            PrintDirtyStore.clear(self.dirtyKey)
                        }
                    } else {
                        Self.markDirty(self.dirtyKey)
                    }
                }
            }
            closing.send(content: nil, contentContext: .finalMessage, isComplete: true,
                         completion: .contentProcessed({ [weak self] error in
                guard let self = self, error == nil else {
                    closing.stateUpdateHandler = nil
                    closing.cancel()
                    Self.markDirty(self?.dirtyKey ?? "")
                    return
                }
                self.queue.async {
                    Self.drainUntilPeerCloses(closing, finish: finish, queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + budget) { finish(false) }
                }
            }))
        }
        idleCloseWork = work
        let delay = isFirstJobOnSocket ? firstJobGraceDelay : idleCloseDelay
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Sau FIN: đọc (bỏ) mọi thứ máy in gửi về cho tới khi máy in đóng phía nó — lúc đó
    /// máy đã đọc hết dữ liệu — rồi gọi [finish]. Chạy trên queue của connection.
    private static func drainUntilPeerCloses(_ conn: NWConnection,
                                             finish: @escaping (Bool) -> Void,
                                             queue: DispatchQueue) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, isComplete, error in
            queue.async {
                if isComplete || error != nil {
                    // isComplete không lỗi = máy in đóng bình thường sau khi đọc hết; có lỗi (RST...) = đứt.
                    finish(error == nil)
                } else {
                    drainUntilPeerCloses(conn, finish: finish, queue: queue)
                }
            }
        }
    }

    private func cancelIdleClose() {
        idleCloseWork?.cancel()
        idleCloseWork = nil
    }
}
