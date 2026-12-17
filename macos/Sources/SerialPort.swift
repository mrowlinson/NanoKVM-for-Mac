import Foundation

class SerialPort {
    // fd is writeQueue-confined: assigned in open(), closed in close()/
    // sendReset()/error paths, read via isOpen — never touched off-queue.
    private var fd: Int32 = -1
    private static let writeQueueKey = DispatchSpecificKey<UInt8>()
    private let writeQueue: DispatchQueue = {
        let q = DispatchQueue(label: "com.nanokvm.serial")
        q.setSpecific(key: SerialPort.writeQueueKey, value: 1)
        return q
    }()
    private var onWriteQueue: Bool { DispatchQueue.getSpecific(key: Self.writeQueueKey) != nil }
    private var writeBuf = [UInt8](repeating: 0, count: 32)
    var isOpen: Bool {
        if onWriteQueue { return fd >= 0 }
        return writeQueue.sync { fd >= 0 }
    }
    func open(path: String, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let newFd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
            guard newFd >= 0 else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            var tty = termios()
            tcgetattr(newFd, &tty)
            cfsetispeed(&tty, speed_t(B57600))
            cfsetospeed(&tty, speed_t(B57600))
            cfmakeraw(&tty)
            tty.c_cflag |= tcflag_t(CS8 | CLOCAL | CREAD)
            tty.c_cflag &= ~tcflag_t(PARENB | CSTOPB)
            withUnsafeMutablePointer(to: &tty.c_cc) {
                let p = UnsafeMutableRawPointer($0).assumingMemoryBound(to: cc_t.self)
                p[Int(VMIN)] = 0; p[Int(VTIME)] = 5
            }
            tcsetattr(newFd, TCSANOW, &tty)
            usleep(100_000)
            // Assign on the owning queue, closing any previous descriptor
            // first (a second open must not leak the old fd).
            self.writeQueue.sync {
                if self.fd >= 0 { Darwin.close(self.fd) }
                self.fd = newFd
            }
            DispatchQueue.main.async { completion(true) }
        }
    }
    func close() {
        // Inline when already on writeQueue (sync onto self deadlocks).
        let block = {
            guard self.fd >= 0 else { return }
            Darwin.close(self.fd); self.fd = -1
        }
        if onWriteQueue { block() } else { writeQueue.sync(execute: block) }
    }
    private func send(cmd: UInt8, data: [UInt8]) {
        guard isOpen, data.count <= 26 else { return }
        writeQueue.async { [self] in
            guard self.fd >= 0 else { return }
            let n = data.count
            let total = 6 + n
            if self.writeBuf.count < total { self.writeBuf = [UInt8](repeating: 0, count: total) }
            self.writeBuf[0]=0x57;self.writeBuf[1]=0xAB;self.writeBuf[2]=0x00;self.writeBuf[3]=cmd;self.writeBuf[4]=UInt8(n)
            for i in 0..<n { self.writeBuf[5+i] = data[i] }
            var s: UInt32 = 0
            for i in 0..<(5+n) { s += UInt32(self.writeBuf[i]) }
            self.writeBuf[5+n] = UInt8(s & 0xFF)
            // Write the WHOLE frame: a partial non-blocking write would
            // leave the next frame appended mid-packet and desync the
            // CH9329 framing (0x57 0xAB … checksum) for every command
            // after it. On EAGAIN, poll briefly; then drop the whole
            // frame rather than emit a fragment.
            var writtenTotal = 0
            while writtenTotal < total {
                let w = self.writeBuf.withUnsafeBufferPointer {
                    Darwin.write(self.fd, $0.baseAddress!.advanced(by: writtenTotal), total - writtenTotal)
                }
                if w > 0 { writtenTotal += w; continue }
                if errno == EAGAIN {
                    var pfd = pollfd(fd: self.fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&pfd, 1, 50) > 0 { continue }
                    return  // drop whole frame
                }
                Darwin.close(self.fd); self.fd = -1
                DispatchQueue.main.async { print("Serial: device disconnected") }
                return
            }
        }
    }
    func sendKeyboard(_ r: [UInt8]) { send(cmd: 0x02, data: r) }
    func sendMouseAbsolute(_ r: [UInt8]) { send(cmd: 0x04, data: r) }
    func sendMouseRelative(_ r: [UInt8]) { send(cmd: 0x05, data: r) }
    /// Firmware-level reset (CMD=0x0F). The CH552 power-cycles itself, which
    /// re-enumerates the HID interface to the remote PC (the equivalent of
    /// physically unplugging) and also drops /dev/cu.usbserial-* on this Mac for
    /// 1-2 seconds. We close the fd after the write drains; the caller is
    /// responsible for reopening once the port reappears.
    func sendReset() {
        send(cmd: 0x0F, data: [])
        writeQueue.async { [self] in
            guard fd >= 0 else { return }
            tcdrain(fd)
            Darwin.close(fd); fd = -1
        }
    }
    func getInfo(completion: @escaping ([UInt8]?) -> Void) {
        writeQueue.async { [self] in
            guard fd >= 0 else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            var b = [UInt8](repeating: 0, count: 32)
            b[0]=0x57;b[1]=0xAB;b[2]=0x00;b[3]=0x01;b[4]=0x01;b[5]=0x00
            var s: UInt32 = 0
            for i in 0..<6 { s += UInt32(b[i]) }
            b[6] = UInt8(s & 0xFF)
            // Flush stale ACKs from prior keyboard/mouse sends first —
            // the CH9329 ACKs every command, and the first bytes in the
            // RX buffer are almost certainly an old ACK, not this reply.
            tcflush(fd, TCIFLUSH)
            _ = b.withUnsafeBufferPointer { Darwin.write(fd, $0.baseAddress!, 7) }
            // Read until a complete framed reply arrives (poll + loop):
            // 0x57 0xAB, cmd, len, payload, checksum. A single 8-byte
            // read races the device and truncates longer replies.
            var result: [UInt8]?
            var acc = [UInt8](repeating: 0, count: 64)
            var accCount = 0
            let deadline = Date().addingTimeInterval(0.5)
            while Date() < deadline {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 100) <= 0 { continue }
                let n = acc.withUnsafeMutableBufferPointer { Darwin.read(fd, $0.baseAddress! + accCount, 64 - accCount) }
                guard n > 0 else { break }
                accCount += n
                // Scan for a complete frame with valid checksum.
                var i = 0
                while i + 5 <= accCount {
                    if acc[i] == 0x57 && acc[i + 1] == 0xAB {
                        let frameTotal = 5 + Int(acc[i + 4]) + 1
                        if i + frameTotal <= accCount {
                            var sum: UInt32 = 0
                            for k in 0..<(frameTotal - 1) { sum += UInt32(acc[i + k]) }
                            if UInt8(sum & 0xFF) == acc[i + frameTotal - 1] {
                                result = Array(acc[i..<(i + frameTotal)])
                            }
                        }
                        break
                    }
                    i += 1
                }
                if result != nil || accCount >= 64 { break }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}
