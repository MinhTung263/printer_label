package com.printer.printer_label

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import net.posprinter.IDeviceConnection
import net.posprinter.POSConnect
import net.posprinter.POSConst
import net.posprinter.POSPrinter

/// Lớp tiện ích in nhiệt (ESC/POS) cho Flutter plugin.
/// build và gửi lệnh ESC/POS
class PrinterThermal {
    companion object {
        /**
         * Đoạn dòng trắng từ ngần này dòng trở lên thì đẩy giấy bằng `ESC J` thay vì
         * gửi raster trắng. ĐANG TẮT (Int.MAX_VALUE): máy in cầm tay BT 58mm thực tế
         * KHÔNG đẩy giấy đúng theo `ESC J` -> mất khoảng trắng giữa các dòng, chữ in
         * đè lên nhau. Chỉ bật lại khi có cơ chế bật theo từng máy in đã kiểm chứng.
         */
        private const val BLANK_FEED_MIN_ROWS = Int.MAX_VALUE
        /**
         * Số dòng LF đẩy giấy sau ảnh hoá đơn, trước lệnh cắt `GS V 66 1`.
         * - Máy in ngoài: `GS V 66 n` đã tự đẩy giấy tới dao cắt rồi mới cắt, nên chỉ cần ít dòng
         *   (trước đây 5 dòng ~19mm làm cuối phiếu thừa nhiều giấy trắng).
         * - Máy in tích hợp (máy cầm tay, xé giấy bằng răng cưa, KHÔNG có dao cắt): lệnh cắt bị bỏ qua,
         *   chỉ LF đẩy nội dung qua răng cưa -> giữ nguyên 5 dòng để không xé vào dòng cuối.
         */
        private const val FEED_LINES_BEFORE_CUT = 2
        private const val FEED_LINES_BUILT_IN = 5
        /**
         * Máy in ngoài (có dao cắt): bỏ lề TRẮNG ở đầu / cuối ảnh hoá đơn để cắt sát nội dung, chỉ chừa
         * lại ngần này dòng (1 dòng = 1 chấm ≈ 0,125mm ở 203dpi). Máy in tích hợp giữ nguyên ảnh vì
         * phần trắng cuối giúp đẩy dòng cuối qua răng cưa xé giấy.
         */
        private const val EDGE_KEEP_TOP_ROWS = 4
        private const val EDGE_KEEP_BOTTOM_ROWS = 8
        /** Máy in Bluetooth ngoài: kích thước mỗi gói gửi. */
        private const val BT_CHUNK_SIZE = 120
        /** Máy in Bluetooth ngoài: tốc độ gửi tối đa (byte/giây) — xem vòng gửi BT. */
        private const val BT_TARGET_BYTES_PER_SEC = 11_000L
        // Khóa gửi RIÊNG cho TỪNG máy in (theo đối tượng IDeviceConnection).
        // SDK POSConnect có hàng đợi + luồng gửi riêng cho mỗi connection, nên 2 máy
        // KHÁC nhau in được song song. Chỉ cần tuần tự hóa các lần gửi trên CÙNG một
        // máy (nhiều chunk/nhiều job vào chung 1 connection) để byte không chèn vào
        // nhau gây in ra ký tự rác. Nhờ vậy in cùng lúc 2 máy không phải đợi nhau.
        @JvmStatic
        val sendLocks = java.util.concurrent.ConcurrentHashMap<IDeviceConnection, ReentrantLock>()

        // Khóa TOÀN CỤC riêng cho Bluetooth Classic — dùng chung cho MỌI connection
        // loại BT, kể cả máy in tích hợp (Sunmi/iMin/Pax connect qua Bluetooth nội bộ,
        // xem BluetoothPrinterManager.autoConnectBuiltIn). Lý do: built-in và một máy
        // Bluetooth ngoài tuy là 2 IDeviceConnection khác nhau nhưng CÙNG đi qua một
        // chip Bluetooth vật lý duy nhất của máy — nếu 2 job in Bluetooth chạy đúng
        // lúc (ví dụ printWidgetToDevices gọi Future.wait in built-in + máy ngoài cùng
        // lúc), tranh chấp ở tầng radio khiến dữ liệu của máy này bị đẩy nhầm sang máy
        // kia: built-in im lặng không ra giấy, còn máy ngoài lại nhận đủ dữ liệu của cả
        // hai lần in nên in ra 2 bản. Ép mọi lần ghi Bluetooth (dù built-in hay ngoài)
        // chạy tuần tự loại bỏ hoàn toàn khả năng ghi chồng lấn đó. LAN/USB không dùng
        // khóa này nên vẫn in song song với nhau và với Bluetooth như cũ.
        @JvmStatic
        val bluetoothGlobalLock = ReentrantLock()

        /**
         * Khoá gửi của [conn]. Là [ReentrantLock] (không phải `synchronized`) để lệnh in
         * chờ khoá CÓ THỜI HẠN ([tryLockForPrint]): trước đây một lần ghi Bluetooth bị
         * kẹt (máy in tích hợp ngừng nhận dữ liệu) giữ khoá chung mãi mãi, mọi lần in
         * sau xếp hàng chờ khoá rồi đều hết hạn ở Dart -> "máy in đang bận" liên tục cho
         * tới khi tắt hẳn app. Mọi chỗ dùng khoá phải đi qua `withLock` / [tryLockForPrint].
         */
        @JvmStatic
        fun lockFor(conn: IDeviceConnection): ReentrantLock {
            if (conn.getConnectType() == POSConnect.DEVICE_TYPE_BLUETOOTH) {
                return bluetoothGlobalLock
            }
            return sendLocks.getOrPut(conn) { ReentrantLock() }
        }

        /** Chờ khoá tối đa ngần này cho một lệnh in; quá thì báo bận thật. */
        const val PRINT_LOCK_WAIT_MS = 20_000L

        /**
         * Lấy khoá gửi của [conn] để in, chờ tối đa [PRINT_LOCK_WAIT_MS]. Không lấy được
         * (lệnh trước còn giữ quá lâu) -> [PrinterStatusException] `PRINTER_BUSY`.
         */
        /** Ai đang giữ khoá in (khoá -> [thiết bị, thời điểm bắt đầu]) — chỉ để chẩn đoán lỗi `PRINTER_BUSY`. */
        private val lockHolders = java.util.concurrent.ConcurrentHashMap<ReentrantLock, Pair<String, Long>>()

        @JvmStatic
        fun <T> withPrintLock(conn: IDeviceConnection, block: () -> T): T {
            val lock = lockFor(conn)
            if (!lock.tryLock(PRINT_LOCK_WAIT_MS, TimeUnit.MILLISECONDS)) {
                // Báo rõ AI đang giữ khoá và giữ bao lâu: khoá Bluetooth dùng chung cho máy in tích hợp và mọi máy
                // Bluetooth ngoài, nên "bận" có thể là do một máy khác (hoặc một lệnh in kẹt) chứ không phải máy này.
                val holder = lockHolders[lock]
                val detail = holder?.let {
                    " (đang in cho ${it.first} đã ${(android.os.SystemClock.elapsedRealtime() - it.second) / 1000}s)"
                } ?: ""
                Log.w("PRINT_BUSY", "Chờ khoá in ${conn.getConnectInfo()} quá ${PRINT_LOCK_WAIT_MS / 1000}s$detail")
                throw PrinterStatusException(
                    "PRINTER_BUSY",
                    "Máy in đang bận với lệnh in khác quá ${PRINT_LOCK_WAIT_MS / 1000}s$detail"
                )
            }
            // Khoá tái nhập (ReentrantLock): chỉ ghi / xoá ở lần giữ NGOÀI CÙNG để lệnh lồng nhau không xoá nhầm.
            val outermost = lock.holdCount == 1
            try {
                if (outermost) lockHolders[lock] = (conn.getConnectInfo() ?: "?") to android.os.SystemClock.elapsedRealtime()
                return block()
            } finally {
                if (outermost) lockHolders.remove(lock)
                lock.unlock()
            }
        }

        /** Lệnh ghi không xong trong (gốc + theo số byte) thì coi là kẹt. */
        private const val STALL_BASE_MS = 10_000L
        private const val STALL_MIN_BYTES_PER_SEC = 8_000L

        private val stallWatchdog = java.util.concurrent.Executors.newSingleThreadScheduledExecutor { r ->
            Thread(r, "printer-send-watchdog").apply { isDaemon = true }
        }

        /**
         * Chạy [block] (ghi [bytes] byte tới [conn]) có canh giờ: quá hạn thì ĐÓNG [conn]
         * để lệnh ghi đang chặn thoát ra (đóng socket làm `write` ném lỗi) và báo
         * `PRINTER_STALLED` — máy in ngừng nhận dữ liệu (hết giấy / mở nắp / dịch vụ máy
         * in tích hợp khởi động lại). Kết nối đã đóng nên lần in sau tự nối lại.
         *
         * LAN đã có canh giờ riêng trong [LanSocketConnection]; dùng cho Bluetooth / máy in
         * tích hợp / USB.
         */
        @JvmStatic
        fun <T> withStallWatchdog(conn: IDeviceConnection, bytes: Int, block: () -> T): T {
            val budgetMs = STALL_BASE_MS + bytes * 1000L / STALL_MIN_BYTES_PER_SEC
            val fired = java.util.concurrent.atomic.AtomicBoolean(false)
            val task = stallWatchdog.schedule({
                fired.set(true)
                Log.w("PRINT_SEND", "Gửi $bytes byte kẹt quá ${budgetMs}ms, đóng kết nối để thoát")
                runCatching { conn.close() }
            }, budgetMs, TimeUnit.MILLISECONDS)
            try {
                val result = block()
                if (fired.get()) throw stalled(budgetMs)
                return result
            } catch (e: PrinterStatusException) {
                throw e
            } catch (e: Exception) {
                if (fired.get()) throw stalled(budgetMs)
                throw e
            } finally {
                task.cancel(false)
            }
        }

        private fun stalled(budgetMs: Long) = PrinterStatusException(
            "PRINTER_STALLED",
            "Máy in không nhận dữ liệu sau ${budgetMs / 1000}s (hết giấy, mở nắp hoặc máy in đang lỗi)"
        )

        /**
         * Gửi hết [data] theo từng gói [chunkSize] và KIỂM TRA số byte thật sự gửi được.
         *
         * `sendSync` trả về số byte đã gửi, có thể NHỎ HƠN số byte đưa vào khi buffer
         * máy in/socket đầy (hay gặp với đơn dài, ảnh vài chục–trăm KB). Trước đây giá
         * trị trả về bị bỏ qua nên phần dữ liệu thiếu biến mất âm thầm: máy in vẫn đợi
         * cho đủ số byte mà lệnh `GS v 0` khai báo, treo luôn và ăn mất cả lệnh cắt lẫn
         * job in kế tiếp. Ở đây gửi tiếp đúng phần còn lại, và ném lỗi nếu không gửi
         * nổi để lớp trên báo thất bại thay vì báo thành công giả.
         */
        /**
         * Chờ tới khi SDK đã đẩy xong hàng đợi gửi nội bộ của [conn].
         *
         * `POSPrinter`/`TSPLPrinter` (đều kế thừa `net.posprinter.a`) gửi qua
         * `IDeviceConnection.sendData(byte[])` — hàm trả về `void` và BẤT ĐỒNG BỘ: nó chỉ
         * XẾP lệnh vào hàng đợi nội bộ rồi return ngay. Nên `result.success(true)` chạy khi
         * byte CHƯA ra khỏi máy. Hậu quả đã quan sát được:
         *  - In 5 tem chỉ ra 1–2 tem: lệnh in xong ở tầng Dart, socket LAN bị nhả (hoặc job
         *    kế tiếp chen vào) trong khi hàng đợi còn dữ liệu -> phần còn lại bị bỏ.
         *  - In tem mẫu KHÁC lại ra tem của lần in TRƯỚC: dữ liệu cũ còn tồn trong hàng đợi
         *    và được đẩy ra ở lần gửi sau.
         *
         * SDK không có API "đã gửi xong hết", nên ta gửi một byte NUL bằng `sendSync` (đồng
         * bộ) làm HÀNG RÀO: nó phải xếp sau toàn bộ dữ liệu đã queue trước đó, nên khi nó
         * trả về thì phần trước đã ra khỏi máy. NUL bị máy in bỏ qua ở cả TSPL và ESC/POS
         * nên không in thêm gì.
         */
        @JvmStatic
        fun awaitFlush(conn: IDeviceConnection) {
            runCatching { conn.sendSync(byteArrayOf(0x00)) }
        }

        /**
         * Chờ tới khi dữ liệu đã XẾP HÀNG của [conn] thực sự được ghi ra socket/OutputStream.
         *
         * KHÁC [awaitFlush]: `sendSync` ghi THẲNG ra stream, KHÔNG đi qua hàng đợi, nên byte
         * NUL của nó có thể VƯỢT MẶT phần dữ liệu còn nằm chờ trong queue — vừa không chứng
         * minh được hàng đợi đã cạn, vừa chen một byte lạ vào giữa luồng lệnh TSPL đang gửi
         * dở. Với ảnh bitmap (vài chục KB) thì đó đúng là lúc dễ hỏng nhất.
         *
         * Cách đúng theo SDK (net.posprinter.a.c): luồng consumer lấy từng gói khỏi hàng đợi,
         * ghi ra stream, RỒI mới gọi `IStatusCallback.receive(soByteDaGhi)`. Vậy callback là
         * tín hiệu "gói này đã ra khỏi máy". Ta đăng ký callback, chờ nó kêu, rồi gỡ ra.
         *
         * Có timeout để không treo vĩnh viễn nếu máy in rút dây/mất điện giữa chừng: quá hạn
         * thì trả về và để lớp trên xử lý như lỗi gửi bình thường.
         *
         * timeoutMs = 500: SDK (net.posprinter.a.c$a, đã decompile bytecode để xác nhận)
         * TỰ GIỚI HẠN tần suất gọi callback — nếu lần gọi trước cách chưa quá 2000ms thì gói
         * kế được ghi ra stream thành công NHƯNG SDK ÂM THẦM BỎ QUA việc gọi
         * `IStatusCallback.receive()` cho gói đó (không có API public nào khác để biết hàng
         * đợi đã cạn). Với in liên tiếp nhiều tem (mỗi tem ghi nhanh hơn 2s), khoảng phân nửa
         * số tem sẽ KHÔNG BAO GIỜ nhận được callback dù đã gửi xong -> timeout sẽ bị "ăn đủ"
         * ở đúng các tem đó. Vì vậy timeout càng ngắn càng đỡ lãng phí, miễn còn đủ cho
         * callback HỢP LỆ (tem không bị throttle) kịp về: bitmap tem (vài chục KB) ghi ra
         * socket LAN bình thường mất dưới 100ms, 500ms đã dư dả cho cả mạng chậm. Từng thử
         * 15000ms (in 5 tem mất cả phút) rồi 3000ms (vẫn còn ~6s lãng phí cho 2-3 tem bị
         * throttle) trước khi chốt 500ms.
         */
        @JvmStatic
        fun awaitLabelSent(conn: IDeviceConnection, timeoutMs: Long = 300L) {
            // Socket LAN tự quản: không bị throttle callback như SDK nên chờ được tới khi
            // gửi hết THẬT (mạng yếu có thể mất vài giây), và biết được là đã lỗi — trước
            // đây tem gửi lỗi vẫn bị báo in thành công.
            if (conn is LanSocketConnection) {
                if (!conn.awaitIdle(LAN_LABEL_SEND_TIMEOUT_MS)) {
                    Log.w("TSPL_FLUSH", "Quá ${LAN_LABEL_SEND_TIMEOUT_MS}ms chưa gửi xong tem qua LAN")
                }
                if (!conn.isConnect) {
                    throw java.io.IOException(conn.lastErrorMessage ?: "Mất kết nối tới máy in khi đang gửi tem")
                }
                return
            }
            val latch = java.util.concurrent.CountDownLatch(1)
            // Giữ tham chiếu MẠNH tới callback trong suốt lúc chờ. SDK chỉ giữ nó bằng
            // WeakReference (xem setSendCallback), nên nếu để lambda làm đối tượng tạm thì
            // GC có thể thu nó trước khi luồng consumer kịp gọi -> latch không bao giờ đếm
            // lùi và ta chờ tới hết timeout ở MỌI tem (in cực chậm mà vẫn không an toàn).
            val callback = net.posprinter.posprinterface.IStatusCallback { latch.countDown() }
            try {
                conn.setSendCallback(callback)
                if (!latch.await(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS)) {
                    Log.w("TSPL_FLUSH", "Quá $timeoutMs ms không thấy xác nhận gửi tem")
                }
            } catch (e: Exception) {
                Log.w("TSPL_FLUSH", "Không chờ được xác nhận gửi: ${e.message}")
            } finally {
                // Gỡ callback để không giữ tham chiếu sang lần in sau.
                runCatching { conn.setSendCallback(null) }
                // Chạm vào `callback` sau khi chờ xong để chắc chắn nó còn sống tới đây,
                // không bị JIT coi là rác sớm.
                callback.hashCode()
            }
        }

        /**
         * Số lần thử lại CHỈ cho gói đầu tiên (offset 0) khi `sendSync` trả về <= 0.
         *
         * Máy in vừa kết nối xong (đặc biệt USB, ngay khi app mới mở) có thể đã báo
         * `CONNECT_SUCCESS` trước khi endpoint thực sự sẵn sàng nhận ghi -> gói đầu
         * tiên gửi thất bại ngay tại byte 0, các lần in sau đó lại bình thường. Đây là
         * cửa sổ "chưa kịp warm up" của SDK/driver, không phải mất kết nối thật, nên
         * retry ngắn ở ĐÚNG điểm này là hợp lý. Từ gói thứ 2 trở đi không retry nữa:
         * lỗi giữa chừng nghĩa là kết nối đã chết thật (rút dây, đầy buffer thật) và
         * cần ném lỗi ngay để lớp trên biết mà báo thất bại, không âm thầm nuốt lỗi.
         */
        // 3 lần/80ms (~240ms) không đủ trên một số thiết bị: cửa sổ "chưa sẵn sàng
        // ghi" của driver USB sau CONNECT_SUCCESS có thể kéo dài cả giây. Tăng lên
        // 8 lần, backoff tuyến tính 150ms/lần (150+300+450+...+1200 ≈ 2.4s tối đa)
        // để đủ chờ những thiết bị chậm nhất mà không giữ UI treo mãi khi kết nối
        // đã chết thật (rút dây) — trường hợp đó sendSync tiếp tục trả <=0 tới hết
        // số lần thử rồi mới ném lỗi như cũ.
        private const val FIRST_CHUNK_MAX_RETRY = 8

        /** Chờ giữa các lần nối lại socket LAN khi gói đầu gửi hỏng (tổng ~11s). */
        private val LAN_FIRST_CHUNK_RECONNECT_DELAYS_MS = longArrayOf(300, 700, 1200, 2000, 3000, 4000)

        /** Tổng thời gian tối đa cho các lần nối lại gói đầu (mỗi lần mở lại còn tự thử ~6s). */
        private const val LAN_FIRST_CHUNK_BUDGET_MS = 15_000L

        /** Hạn chờ một tem gửi xong qua LAN tự quản (watchdog ghi tự cắt sớm hơn nếu kẹt). */
        private const val LAN_LABEL_SEND_TIMEOUT_MS = 30_000L
        private const val FIRST_CHUNK_RETRY_BASE_DELAY_MS = 150L

        /**
         * Gửi lại gói đầu tiên [chunk] khi `sendSync` ban đầu trả về <= 0, với backoff
         * TUYẾN TÍNH (150, 300, 450, ..., 1200ms — tổng tối đa ~2.4s): lần thử càng
         * muộn thì đợi càng lâu, để đủ cửa sổ cho driver USB chậm nhất mà không delay
         * quá lâu ở retry đầu (thường đã đủ trên máy bình thường). Trả về số byte đã
         * gửi (0 nếu vẫn thất bại sau tất cả các lần thử).
         */
        private fun retryFirstChunkSync(
            sendSync: (ByteArray) -> Int,
            chunk: ByteArray,
            logTag: String
        ): Int {
            var sent = 0
            for (attempt in 1 until FIRST_CHUNK_MAX_RETRY) {
                val delay = FIRST_CHUNK_RETRY_BASE_DELAY_MS * attempt
                Log.w(logTag, "Gói đầu tiên gửi thất bại (lần $attempt), thử lại sau ${delay}ms...")
                Thread.sleep(delay)
                sent = sendSync(chunk)
                if (sent > 0) break
            }
            return sent
        }

        /**
         * Lần in ảnh trước tới máy này bị dở (cờ [PrintDirtyStore]): xả bộ đệm máy in TRƯỚC khi gửi
         * bất cứ gì khác — kể cả lệnh hỏi trạng thái giấy, vì máy đang kẹt giữa ảnh sẽ nuốt luôn
         * những byte đó làm dữ liệu ảnh. Lỗi xả KHÔNG chặn việc in (lệnh in tự báo lỗi nếu kết
         * nối hỏng). LAN đã xả lúc mở socket nên ở đây cờ thường đã xoá, bỏ qua.
         *
         * [paced]: máy Bluetooth ngoài nhận chậm (bộ đệm nhỏ) -> gửi phần xả theo đúng tốc độ in.
         */
        @JvmStatic
        fun flushPrinterIfDirty(conn: IDeviceConnection, paced: Boolean) {
            val key = conn.getConnectInfo()
            if (!PrintDirtyStore.isDirty(key)) return
            try {
                val bytes = PrintDirtyStore.FLUSH_BYTES
                if (paced) {
                    withStallWatchdog(conn, bytes.size) { sendPaced(conn, bytes) }
                } else {
                    sendAllSync(conn, bytes, 4096)
                }
                Thread.sleep(PrintDirtyStore.SETTLE_MS)
                PrintDirtyStore.clear(key)
                Log.i("PRINT_FLUSH", "Đã xả bộ đệm $key sau lần in dở")
            } catch (e: Exception) {
                Log.w("PRINT_FLUSH", "Xả bộ đệm $key lỗi: ${e.message}")
            }
        }

        /** Gửi [data] cho máy Bluetooth theo tốc độ mục tiêu (xem BT_TARGET_BYTES_PER_SEC). */
        private fun sendPaced(conn: IDeviceConnection, data: ByteArray) {
            val startedAt = android.os.SystemClock.elapsedRealtime()
            var offset = 0
            while (offset < data.size) {
                val count = Math.min(BT_CHUNK_SIZE, data.size - offset)
                val sent = conn.sendSync(data.copyOfRange(offset, offset + count))
                if (sent <= 0) {
                    throw java.io.IOException("Xả bộ đệm Bluetooth thất bại tại byte $offset/${data.size}")
                }
                offset += sent
                val dueMs = offset * 1000L / BT_TARGET_BYTES_PER_SEC
                val aheadMs = dueMs - (android.os.SystemClock.elapsedRealtime() - startedAt)
                if (aheadMs > 0) Thread.sleep(aheadMs)
            }
        }

        @JvmStatic
        fun sendAllSync(conn: IDeviceConnection, data: ByteArray, chunkSize: Int) {
            var offset = 0
            while (offset < data.size) {
                val count = Math.min(chunkSize, data.size - offset)
                val chunk = data.copyOfRange(offset, offset + count)

                var sent = conn.sendSync(chunk)
                // Retry gói đầu là để chờ driver USB "warm up". Socket LAN tự quản trả -1 nghĩa
                // là kết nối đã chết thật (đã đóng) — thử lại chỉ tốn ~2.4s vô ích.
                if (sent <= 0 && offset == 0 && conn !is LanSocketConnection) {
                    sent = retryFirstChunkSync(conn::sendSync, chunk, "PRINT_SEND")
                }

                // Máy in LAN nhận kết nối rồi đóng ngay (hay gặp khi máy vừa bật / đổi IP / có thiết
                // bị khác đang in): gói đầu gửi hỏng. Mở lại socket mới và gửi lại — thử nhiều lần với
                // thời gian chờ tăng dần thay vì báo lỗi. Máy in CÓ THỂ đã nhận một phần (lỗi TCP báo
                // trễ) nên reopen() đánh dấu "in dở" để socket mới xả bộ đệm trước khi gửi lại.
                if (sent <= 0 && offset == 0 && conn is LanSocketConnection && !conn.writeStalled) {
                    val startedAt = android.os.SystemClock.elapsedRealtime()
                    for ((i, delay) in LAN_FIRST_CHUNK_RECONNECT_DELAYS_MS.withIndex()) {
                        // Có hạn: máy in đang bị thiết bị khác giữ (Gprinter chỉ nhận MỘT kết nối, có lúc
                        // không nhận kết nối mới cả ~45s sau khi hai máy cùng in) thì thử mãi tới quá hạn
                        // phía Dart (60s) -> app báo "không phản hồi" và bỏ phiếu, trong khi native vẫn
                        // chạy tiếp và có thể in muộn (log 27/11 15:19–15:20). Hết hạn thì báo
                        // PRINTER_BUSY: phiếu CHƯA vào máy, app giữ phiếu và tự in lại khi máy rảnh.
                        if (android.os.SystemClock.elapsedRealtime() - startedAt + delay > LAN_FIRST_CHUNK_BUDGET_MS) break
                        Log.w("PRINT_SEND", "Gói đầu gửi hỏng, nối lại lần ${i + 1}/${LAN_FIRST_CHUNK_RECONNECT_DELAYS_MS.size} sau ${delay}ms")
                        Thread.sleep(delay)
                        if (!conn.reopen()) continue
                        sent = conn.sendSync(chunk)
                        if (sent > 0) break
                    }
                }

                if (sent <= 0) {
                    val lan = conn as? LanSocketConnection
                    if (lan?.writeStalled == true) {
                        throw PrinterStatusException(
                            "PRINTER_STALLED",
                            lan.lastErrorMessage ?: "Máy in không nhận dữ liệu"
                        )
                    }
                    if (lan != null && offset == 0) {
                        throw PrinterStatusException(
                            "PRINTER_BUSY",
                            "Máy in chưa nhận kết nối (đang bận với thiết bị khác?): " +
                                (lan.lastErrorMessage ?: "gửi gói đầu thất bại")
                        )
                    }
                    val reason = lan?.lastErrorMessage
                    throw java.io.IOException(
                        "Gửi dữ liệu tới máy in thất bại tại byte $offset/${data.size} " +
                            (reason?.let { "($it)." }
                                ?: "(sendSync trả về $sent). Máy in có thể đã mất kết nối hoặc đầy buffer.")
                    )
                }
                // sendSync có thể gửi thiếu -> chỉ tiến đúng số byte đã gửi được.
                offset += sent
            }
        }

        /**
         * Hỏi cảm biến giấy/nắp của máy in trên CHÍNH kết nối sắp dùng để in, bằng
         * lệnh thời gian thực `DLE EOT 2` (nguyên nhân offline) và `DLE EOT 4` (cảm
         * biến cuộn giấy). Lệnh thời gian thực được máy in trả lời cả khi đang
         * offline vì hết giấy / mở nắp — đúng lúc cần hỏi.
         *
         * Chỉ hỏi qua LAN (socket tự quản) và USB. Bluetooth không hỏi: nhiều máy BT
         * không trả lời, mỗi lần in sẽ phí trọn thời gian chờ.
         *
         * Không trả lời / trả lời sai định dạng -> [PaperStatus.UNKNOWN]: vẫn in như
         * cũ, không chặn máy in không hỗ trợ lệnh này.
         */
        @JvmStatic
        fun queryPaperStatus(conn: IDeviceConnection): PaperStatus {
            val isLan = conn is LanSocketConnection
            if (!isLan && conn.getConnectType() != POSConnect.DEVICE_TYPE_USB) return PaperStatus.UNKNOWN
            // LAN tính thêm thời gian khứ hồi trên Wi-Fi đông; USB trả lời gần như tức thì.
            val timeoutMs = if (isLan) 800 else 300
            return try {
                // Bỏ byte cũ còn tồn trong bộ đệm nhận (VD máy in tự gửi trạng thái),
                // nếu không sẽ đọc nhầm thành câu trả lời.
                for (i in 0 until 4) {
                    if (conn.readSync(1) == null) break
                }
                // Hỏi TỪNG câu và chấp nhận trả lời lẻ: nhiều máy giá rẻ chỉ hiểu DLE EOT 4.
                // Cuộn giấy hỏi trước — không trả lời thì máy không hỗ trợ, khỏi hỏi tiếp.
                val roll = askRealtimeStatus(conn, 4, timeoutMs) ?: return PaperStatus.UNKNOWN
                val offline = askRealtimeStatus(conn, 2, timeoutMs)
                when {
                    offline != null && (offline and 0x04) != 0 -> PaperStatus.COVER_OPEN
                    (roll and 0x60) != 0 || (offline != null && (offline and 0x20) != 0) -> PaperStatus.PAPER_END
                    (roll and 0x0C) != 0 -> PaperStatus.NEAR_END
                    else -> PaperStatus.OK
                }
            } catch (e: Exception) {
                Log.w("PAPER_STATUS", "Không hỏi được trạng thái giấy: ${e.message}")
                PaperStatus.UNKNOWN
            }
        }

        /**
         * Gửi `DLE EOT n` và chờ MỘT byte trạng thái hợp lệ (bit 1, bit 4 = 1; bit 0,
         * bit 7 = 0). Trả null nếu hết [timeoutMs] mà không có.
         */
        private fun askRealtimeStatus(conn: IDeviceConnection, n: Int, timeoutMs: Int): Int? {
            if (conn.sendSync(byteArrayOf(0x10, 0x04, n.toByte())) <= 0) return null
            val deadline = System.currentTimeMillis() + timeoutMs
            while (true) {
                val left = (deadline - System.currentTimeMillis()).toInt()
                if (left <= 0) return null
                val data = conn.readSync(left) ?: continue
                data.map { it.toInt() and 0xFF }.firstOrNull { (it and 0x93) == 0x12 }?.let { return it }
            }
        }
    }

    enum class PaperStatus { OK, NEAR_END, PAPER_END, COVER_OPEN, UNKNOWN }

    /**
     * Trạng thái giấy máy in báo ở lần in gần nhất, theo `device_id` của lệnh in — app đọc qua
     * `paper_status` để báo "sắp hết giấy" (cảm biến gần hết của máy in) mà không phải hỏi máy in
     * thêm lần nào. `UNKNOWN`: máy không trả lời lệnh hỏi (không biết có cảm biến hay không).
     */
    object PaperStatusStore {
        private val last = java.util.concurrent.ConcurrentHashMap<String, String>()

        fun record(deviceId: String?, status: PaperStatus) {
            if (!deviceId.isNullOrEmpty()) last[deviceId] = status.name
        }

        fun get(deviceId: String): String? = last[deviceId]
    }

    /** Lỗi do trạng thái máy in (hết giấy, mở nắp) — mang mã lỗi riêng lên Dart. */
    class PrinterStatusException(val code: String, message: String) : Exception(message)

    fun printImageESC(
        call: MethodCall,
        curConnect: IDeviceConnection,
        result: MethodChannel.Result,
        isTargetBuiltIn: Boolean = false
    ) {
        val type = call.argument<String>("type")
        if (type != "ESC") {
            result.success(false)
            return
        }
        
        // Chạy toàn bộ quá trình in trên luồng nền để tránh khóa UI
        kotlin.concurrent.thread {
            try {
                val image: ByteArray? = call.argument<ByteArray>("image")
                if (image == null) {
                    Handler(Looper.getMainLooper()).post {
                        result.error("PRINT_ERROR", "Image data is null", null)
                    }
                    return@thread
                }
                val bitmap = BitmapFactory.decodeByteArray(image, 0, image.size)
                if (bitmap == null) {
                    Handler(Looper.getMainLooper()).post {
                        result.error("PRINT_ERROR", "Failed to decode bitmap image", null)
                    }
                    return@thread
                }
                val isBluetooth = curConnect.getConnectType() == POSConnect.DEVICE_TYPE_BLUETOOTH

                // USB từng đi qua `printBitmap` của SDK (để SDK tự dựng + gửi lệnh ảnh, tự
                // chia dải nên đơn dài in tốt). Nhưng với `quantity` > 1, lặp
                // `repeat(copies) { initializePrinter()...; awaitLabelSent() }` KHÔNG an
                // toàn: `awaitLabelSent` chỉ đợi ĐÚNG MỘT callback (một gói đã ghi ra
                // stream), trong khi `printBitmap` có thể chia một bitmap thành NHIỀU gói
                // nội bộ. Bản kế tiếp gọi `initializePrinter()` (ESC @, reset máy in) trong
                // lúc phần đuôi của bản trước vẫn còn nằm trong hàng đợi SDK -> phần đó bị
                // hủy, chỉ tờ cuối cùng in ra trọn vẹn (in 3 tờ ra 1 tờ qua USB).
                //
                // Giờ USB đi chung đường raster thủ công + `sendAllSync` bên dưới, giống
                // LAN/BLE: dữ liệu `copies` bản được NỐI SẴN thành một khối rồi gửi ĐỒNG BỘ
                // thật trong một lần, không còn khoảng hở giữa các bản để lệnh reset chen
                // vào. `getEscPosRasterBytes` đã tự chia dải 128 dòng nên đơn dài vẫn an
                // toàn qua đường này.

                // Dựng dữ liệu ảnh thô (GS v 0) sử dụng bộ nhị phân hóa chất lượng cao (threshold 200) để giữ nguyên chất lượng ảnh gốc của Flutter
                // Máy in tích hợp: làm rõ nét mảnh 1 chấm (xem ThinStrokeBooster). Máy in
                // ngoài (LAN/USB/Bluetooth) giữ nguyên ảnh như trước.
                val rasterBytes = getEscPosRasterBytes(
                    bitmap,
                    boostThinStrokes = isTargetBuiltIn,
                    trimBlankEdges = !isTargetBuiltIn
                )
                bitmap.recycle()

                val stream = java.io.ByteArrayOutputStream()
                
                // 1. Initialize printer (ESC @)
                stream.write(byteArrayOf(0x1B, 0x40))
                
                // 2. Set alignment Center (ESC a 1)
                stream.write(byteArrayOf(0x1B, 0x61, 0x01))
                
                // 3. Write raster image data
                stream.write(rasterBytes)
                
                // 4. Đẩy giấy (LF) trước khi cắt — xem FEED_LINES_BEFORE_CUT / FEED_LINES_BUILT_IN
                repeat(if (isTargetBuiltIn) FEED_LINES_BUILT_IN else FEED_LINES_BEFORE_CUT) {
                    stream.write(0x0A)
                }
                
                // 5. Cut paper (GS V 66 1): đẩy giấy tới vị trí dao cắt rồi cắt
                stream.write(byteArrayOf(0x1D, 0x56, 0x42, 0x01))
                
                val oneCopy = stream.toByteArray()

                // In [quantity] bản trong MỘT lời gọi: nối dữ liệu các bản lại rồi gửi
                // trong CÙNG một khối synchronized.
                //
                // Trước đây tầng Dart lặp `for (quantity)` và gọi print nhiều lần, nên giữa
                // hai bản có khoảng trống không job nào giữ socket -> với máy in LAN đang bật
                // chế độ nhả socket, socket bị đóng ngay giữa các bản và bản kế phải mở lại,
                // đụng đúng socket chưa giải phóng hẳn ("Máy in đang bận, thử lại sau
                // 400ms..."), làm in chậm và có bản không ra. Gộp ở đây thì socket được giữ
                // liên tục từ bản đầu tới bản cuối.
                val copies = (call.argument<Int>("quantity") ?: 1).coerceAtLeast(1)
                val allBytes = if (copies == 1) {
                    oneCopy
                } else {
                    val buf = java.io.ByteArrayOutputStream(oneCopy.size * copies)
                    repeat(copies) { buf.write(oneCopy) }
                    buf.toByteArray()
                }

                // Tuần tự hóa việc gửi TRÊN CÙNG máy này (khóa theo connection).
                // Các máy khác dùng khóa khác nên vẫn in song song, không đợi nhau.
                // Chờ khoá có hạn: lệnh trước kẹt thì báo PRINTER_BUSY thay vì chờ mãi.
                withPrintLock(curConnect) {
                    // Máy in tích hợp (Sunmi) không đi qua cổng ngoài nên không cần xả / ghi sổ.
                    val trackDirty = !isTargetBuiltIn
                    val dirtyKey = curConnect.getConnectInfo()
                    if (trackDirty) flushPrinterIfDirty(curConnect, paced = isBluetooth)
                    // LAN: socket vừa mở thì xả LUÔN (không cần cờ): điện thoại khác có thể vừa để máy in dở một
                    // lệnh ảnh mà thiết bị này không hề biết. 0x00 là lệnh rỗng, máy sạch bỏ qua.
                    if (trackDirty && curConnect is LanSocketConnection && curConnect.takeFreshSocket()) {
                        try {
                            sendAllSync(curConnect, PrintDirtyStore.FLUSH_BYTES, 4096)
                        } catch (e: Exception) {
                            Log.w("PRINT_FLUSH", "Xả bộ đệm socket mới lỗi: ${e.message}")
                        }
                    }
                    // Hết giấy / mở nắp: KHÔNG gửi phiếu. Nhiều máy vẫn nhận dữ liệu vào bộ
                    // nhớ rồi in khi thay giấy xong -> phiếu ra trễ, nhân viên đã in lại
                    // thì ra 2 phiếu. Báo lỗi ngay để người dùng xử lý rồi in lại.
                    // Máy in tích hợp (Sunmi): Bluetooth ảo không trả lời lệnh hỏi trạng
                    // thái ESC/POS -> hỏi qua dịch vụ máy in của Sunmi.
                    if (isTargetBuiltIn) {
                        when (SunmiPrinterStatus.query()) {
                            SunmiPrinterStatus.OUT_OF_PAPER -> throw PrinterStatusException(
                                "PRINTER_OUT_OF_PAPER", "Máy in hết giấy"
                            )
                            SunmiPrinterStatus.COVER_OPEN -> throw PrinterStatusException(
                                "PRINTER_COVER_OPEN", "Máy in đang mở nắp"
                            )
                            SunmiPrinterStatus.OVERHEATED -> throw PrinterStatusException(
                                "PRINTER_OVERHEATED", "Máy in quá nóng, chờ nguội rồi in lại"
                            )
                            else -> Unit
                        }
                    }
                    val paper = queryPaperStatus(curConnect)
                    PaperStatusStore.record(call.argument<String>("device_id"), paper)
                    when (paper) {
                        PaperStatus.PAPER_END -> throw PrinterStatusException(
                            "PRINTER_OUT_OF_PAPER", "Máy in hết giấy"
                        )
                        PaperStatus.COVER_OPEN -> throw PrinterStatusException(
                            "PRINTER_COVER_OPEN", "Máy in đang mở nắp"
                        )
                        else -> Unit
                    }
                    // Ghi sổ "đang in dở" TRƯỚC byte đầu (ghi đĩa đồng bộ, một lần cho cả lệnh in):
                    // app bị kill / crash giữa chừng thì lần in sau vẫn biết mà xả. Chỉ xoá sổ khi
                    // cả lệnh đã gửi xong; mọi lỗi / gián đoạn ở giữa đều để lại cờ.
                    if (trackDirty) PrintDirtyStore.mark(dirtyKey)
                    if (isBluetooth && !isTargetBuiltIn) {
                        // Máy in Bluetooth ngoài: gửi ĐỀU theo tốc độ mục tiêu (bản cũ: gói
                        // 120B, nghỉ 4ms mỗi gói + 80ms mỗi 1500B ≈ 11KB/s nhưng dồn cục).
                        // KHÔNG nâng tốc độ mặc định: máy in cầm tay 58mm giá rẻ (bộ đệm nhỏ,
                        // in ~50mm/s, chậm hơn nữa khi pin yếu) đã thử ở 20–30KB/s đều TRÀN
                        // bộ đệm -> mất byte -> lệnh ảnh lệch, in ra ký tự lạ giữa bill.
                        // ~11KB/s là mức an toàn đã kiểm chứng trên nhiều máy.
                        withStallWatchdog(curConnect, allBytes.size) {
                        val startedAt = android.os.SystemClock.elapsedRealtime()
                        var offset = 0
                        while (offset < allBytes.size) {
                            val count = Math.min(BT_CHUNK_SIZE, allBytes.size - offset)
                            val chunk = allBytes.copyOfRange(offset, offset + count)

                            var sent = curConnect.sendSync(chunk)
                            if (sent <= 0 && offset == 0) {
                                // Xem giải thích ở sendAllSync(): kết nối vừa mở (lần in đầu
                                // sau khi vào app) có thể báo thành công trước khi sẵn sàng ghi.
                                sent = retryFirstChunkSync(curConnect::sendSync, chunk, "PRINT_SEND")
                            }

                            if (sent <= 0) {
                                throw java.io.IOException(
                                    "Gửi dữ liệu tới máy in Bluetooth thất bại tại byte " +
                                        "$offset/${allBytes.size} (sendSync trả về $sent)."
                                )
                            }
                            // Tiến theo số byte THẬT SỰ gửi được, không phải số muốn gửi.
                            offset += sent

                            val dueMs = offset * 1000L / BT_TARGET_BYTES_PER_SEC
                            val aheadMs = dueMs - (android.os.SystemClock.elapsedRealtime() - startedAt)
                            if (aheadMs > 0) Thread.sleep(aheadMs)
                        }
                        }
                    } else {
                        // USB/LAN/máy in tích hợp: cũng phải chia gói. Gửi cả cục cho đơn
                        // dài (ảnh vài chục–trăm KB) làm tràn buffer máy in/socket:
                        // sendSync chỉ gửi được một phần, phần còn lại bị mất. Máy in vẫn
                        // đợi cho đủ số byte mà lệnh GS v 0 đã khai báo nên treo luôn —
                        // ăn mất cả lệnh cắt và job in kế tiếp.
                        // Gói 4KB lớn hơn Bluetooth nhiều nên vẫn nhanh, không cần sleep.
                        if (curConnect is LanSocketConnection) {
                            // LAN có canh giờ riêng (LanSocketConnection).
                            sendAllSync(curConnect, allBytes, 4096)
                        } else {
                            withStallWatchdog(curConnect, allBytes.size) {
                                sendAllSync(curConnect, allBytes, 4096)
                            }
                        }
                    }
                    if (trackDirty) PrintDirtyStore.clear(dirtyKey)
                }

                Handler(Looper.getMainLooper()).post {
                    result.success(true)
                }
            } catch (e: Exception) {
                val code = (e as? PrinterStatusException)?.code ?: "PRINT_ERROR"
                // Máy in tích hợp (Sunmi): kèm trạng thái THẬT của dịch vụ máy in lúc lỗi (2 đang khởi động, 3 lỗi
                // giao tiếp, 7 lỗi dao cắt, 505 không có máy in, 507 lỗi cập nhật...) để app báo đúng nguyên nhân.
                // Trước đây app báo "đang bận" cho mọi lỗi này. Lỗi đã có mã riêng (hết giấy, mở nắp...) khỏi hỏi lại.
                val state = if (isTargetBuiltIn && e !is PrinterStatusException) {
                    runCatching { SunmiPrinterStatus.query() }.getOrNull()
                } else null
                val details = if (state != null && state != 1) mapOf("printer_state" to state) else null
                Handler(Looper.getMainLooper()).post {
                    result.error(code, e.message, details)
                }
            }
        }
    }

    private fun getEscPosRasterBytes(
        bitmap: Bitmap,
        boostThinStrokes: Boolean = false,
        trimBlankEdges: Boolean = false
    ): ByteArray {
        val width = bitmap.width
        val height = bitmap.height
        val widthBytes = (width + 7) / 8

        // 1) Nhị phân hoá ảnh theo từng DẢI dòng ([RasterBinarizer]): không cấp phát mảng điểm ảnh cho cả
        //    ảnh (hoá đơn 150 món ở khổ 80mm ~57MB). Quy tắc: cháy khi alpha > 50 và xám < 200, với
        //    xám = 0.299R + 0.587G + 0.114B (số nguyên, nhân 1000). Ngưỡng 200 — KHÔNG hạ về 128: đầu in
        //    nhiệt chỉ có cháy/trắng; chữ anti-alias gồm lõi đậm + viền xám, ngưỡng 128 chỉ còn bộ xương
        //    mảnh -> in RẤT MỜ (đã ghi nhận trên máy BLE ở cả iOS và Android). Dùng chung cho mọi kết nối.
        val raster = RasterBinarizer.binarize(width, height) { startRow, rowCount, buffer ->
            bitmap.getPixels(buffer, 0, width, 0, startRow, width, rowCount)
        }
        var bits = raster.bits
        val blankRow = raster.blankRow
        // Chỉ thêm chấm trên dòng đã có chấm đen nên [blankRow] không đổi.
        if (boostThinStrokes) bits = ThinStrokeBooster.boost(bits, widthBytes, width, height)

        // 2) Dựng lệnh. Chia ảnh thành nhiều DẢI `GS v 0` tối đa 128 dòng: nhồi cả bill
        //    dài vào một lệnh sẽ vượt giới hạn chiều cao raster của máy in (Epson chỉ
        //    nhận vài trăm dòng/lệnh) -> máy in ra ký tự rác, không cắt.
        //
        //    Đoạn dòng TRẮNG dài (>= BLANK_FEED_MIN_ROWS) gửi bằng `ESC J n` (in & đẩy
        //    giấy n chấm) thay vì raster toàn số 0: bill có nhiều khoảng trắng; đẩy giấy
        //    nhanh hơn in raster trắng, và dữ liệu nhỏ hơn hẳn -> máy in Bluetooth (gửi
        //    theo gói nhỏ có nghỉ) nhận xong sớm hơn. Khoảng trắng ngắn (giữa các dòng
        //    chữ) vẫn để trong raster để giữ nguyên bố cục.
        // Vùng in thực sự: bỏ dòng trắng đầu / cuối nếu [trimBlankEdges] (xem EDGE_KEEP_*).
        val (startRow, endRow) = if (trimBlankEdges) {
            RasterBinarizer.contentRange(blankRow, EDGE_KEEP_TOP_ROWS, EDGE_KEEP_BOTTOM_ROWS)
        } else {
            0 to height
        }
        val out = java.io.ByteArrayOutputStream(bits.size + (height / 128 + 2) * 8)
        var y = startRow
        while (y < endRow) {
            if (blankRow[y]) {
                var run = 0
                while (y + run < endRow && blankRow[y + run]) run++
                if (run >= BLANK_FEED_MIN_ROWS) {
                    var left = run
                    while (left > 0) {
                        val n = Math.min(255, left)
                        out.write(0x1B); out.write(0x4A); out.write(n)
                        left -= n
                    }
                    y += run
                    continue
                }
            }
            // Gom các dòng tới khi gặp đoạn trắng dài hoặc đủ 128 dòng.
            var rows = 0
            while (y + rows < endRow && rows < 128) {
                if (blankRow[y + rows]) {
                    var run = 0
                    while (y + rows + run < endRow && blankRow[y + rows + run]) run++
                    if (run >= BLANK_FEED_MIN_ROWS) break
                    rows += Math.min(run, 128 - rows)
                } else {
                    rows++
                }
            }
            out.write(byteArrayOf(
                0x1D, 0x76, 0x30, 0x00,
                (widthBytes % 256).toByte(), (widthBytes / 256).toByte(),
                (rows % 256).toByte(), (rows / 256).toByte()
            ))
            out.write(bits, y * widthBytes, rows * widthBytes)
            y += rows
        }
        return out.toByteArray()
    }

    fun printTextESC(
        call: MethodCall,
        curConnect: IDeviceConnection,
        result: MethodChannel.Result
    ) {
        val printer = POSPrinter(curConnect)
        val text = call.argument<String>("text") ?: ""
        try {
            lockFor(curConnect).withLock {
                printer.initializePrinter()
                    .printText(text, 0, POSConst.ALIGNMENT_LEFT, 0)
                    .feedLine()
                    .cutHalfAndFeed(1)
            }
            result.success(true)
        } catch (e: Exception) {
            result.error("PRINT_ERROR", e.message, null)
        }
    }

    fun printBarcodeESC(
        call: MethodCall,
        curConnect: IDeviceConnection,
        result: MethodChannel.Result
    ) {
        val printer = POSPrinter(curConnect)
        val code = call.argument<String>("code") ?: ""
        val typeVal = call.argument<String>("type") ?: "128"
        val width = call.argument<Int>("width") ?: 2
        val height = call.argument<Int>("height") ?: 162
        try {
            val type = when (typeVal) {
                "UPCA" -> 65
                "UPCE" -> 66
                "EAN13" -> 67
                "EAN8" -> 68
                "CODE39" -> 69
                "ITF" -> 70
                "CODEBAR" -> 71
                "CODE93" -> 72
                else -> 73
            }
            lockFor(curConnect).withLock {
                printer.initializePrinter()
                    .printBarCode(code, type, width, height, 2)
                    .feedLine()
                    .cutHalfAndFeed(1)
            }
            result.success(true)
        } catch (e: Exception) {
            result.error("PRINT_ERROR", e.message, null)
        }
    }

    fun printQRCodeESC(
        call: MethodCall,
        curConnect: IDeviceConnection,
        result: MethodChannel.Result
    ) {
        val code = call.argument<String>("code") ?: ""
        val size = call.argument<Int>("size") ?: 8
        try {
            val stream = java.io.ByteArrayOutputStream()
            
            // 1. Initialize printer (ESC @)
            stream.write(byteArrayOf(0x1B, 0x40))
            
            // 2. Set alignment Center (ESC a 1)
            stream.write(byteArrayOf(0x1B, 0x61, 0x01))
            
            // 3. QR Code bytes
            val qrBytes = getQRCodeBytes(code, size)
            stream.write(qrBytes)
            
            // 4. Feed 5 lines (LF)
            stream.write(byteArrayOf(0x0A, 0x0A, 0x0A, 0x0A, 0x0A))
            
            // 5. Cut paper (GS V 66 1)
            stream.write(byteArrayOf(0x1D, 0x56, 0x42, 0x01))

            lockFor(curConnect).withLock {
                curConnect.sendData(stream.toByteArray())
            }
            result.success(true)
        } catch (e: Exception) {
            result.error("PRINT_ERROR", e.message, null)
        }
    }

    private fun getQRCodeBytes(code: String, size: Int): ByteArray {
        val bytes = code.toByteArray(Charsets.UTF_8)
        val pL = (bytes.size + 3) % 256
        val pH = (bytes.size + 3) / 256
        
        val stream = java.io.ByteArrayOutputStream()
        
        // Set model (Model 2)
        stream.write(byteArrayOf(0x1D, 0x28, 0x6B, 0x04, 0x00, 0x31, 0x41, 0x31, 0x00))
        
        // Set size
        stream.write(byteArrayOf(0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x43, size.toByte()))
        
        // Set error correction level (L)
        stream.write(byteArrayOf(0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x44, 0x30))
        
        // Store data
        stream.write(byteArrayOf(0x1D, 0x28, 0x6B, pL.toByte(), pH.toByte(), 0x31, 0x50, 0x30))
        stream.write(bytes)
        
        // Print QR code
        stream.write(byteArrayOf(0x1D, 0x28, 0x6B, 0x03, 0x00, 0x31, 0x51, 0x30))
        
        return stream.toByteArray()
    }

    /** Gửi nguyên [call.bytes] xuống máy in (VD lệnh còi nhận diện máy), không thêm gì. */
    fun sendRawBytes(
        call: MethodCall,
        curConnect: IDeviceConnection,
        result: MethodChannel.Result
    ) {
        try {
            val bytes = call.argument<ByteArray>("bytes")
            if (bytes == null || bytes.isEmpty()) {
                result.success(false)
                return
            }
            lockFor(curConnect).withLock {
                sendAllSync(curConnect, bytes, bytes.size)
            }
            result.success(true)
        } catch (e: Exception) {
            result.error("PRINT_ERROR", e.message, null)
        }
    }

    fun openDrawer(
        call: MethodCall,
        curConnect: IDeviceConnection,
        result: MethodChannel.Result
    ) {
        try {
            val stream = java.io.ByteArrayOutputStream()
            // ESC p 0 25 250 (Pin 2) & ESC p 1 25 250 (Pin 5)
            stream.write(byteArrayOf(0x1B, 0x70, 0x00, 0x19, 0xFA.toByte(), 0x1B, 0x70, 0x01, 0x19, 0xFA.toByte()))
            val bytes = stream.toByteArray()
            lockFor(curConnect).withLock {
                curConnect.sendData(bytes)
            }
            result.success(true)
        } catch (e: Exception) {
            result.error("PRINT_ERROR", e.message, null)
        }
    }
}