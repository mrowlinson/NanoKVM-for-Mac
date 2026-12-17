import Foundation

final class AudioRingBuffer {
    private var buf: [Float32]
    private let cap: Int
    private var ri = 0, wi = 0, n = 0
    private let lock: UnsafeMutablePointer<os_unfair_lock>

    init(capacity: Int) {
        cap = capacity
        buf = [Float32](repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func write(_ src: UnsafePointer<Float32>, count: Int) {
        // A burst larger than the ring keeps only its newest cap samples:
        // without this clamp the wrap memcpy reads past the source buffer.
        var src = src
        var count = count
        if count > cap {
            src = src.advanced(by: count - cap)
            count = cap
        }
        os_unfair_lock_lock(lock)
        buf.withUnsafeMutableBufferPointer { bp in
            let first = min(count, cap - wi)
            memcpy(bp.baseAddress! + wi, src, first * MemoryLayout<Float32>.stride)
            if first < count {
                memcpy(bp.baseAddress!, src + first, (count - first) * MemoryLayout<Float32>.stride)
            }
        }
        wi = (wi + count) % cap
        let overflow = (n + count) - cap
        if overflow > 0 { ri = (ri + overflow) % cap }
        n = min(cap, n + count)
        os_unfair_lock_unlock(lock)
    }

    func read(_ dst: UnsafeMutablePointer<Float32>, count: Int) {
        os_unfair_lock_lock(lock)
        if n < count {
            memset(dst, 0, count * MemoryLayout<Float32>.size)
        } else {
            buf.withUnsafeMutableBufferPointer { bp in
                let first = min(count, cap - ri)
                memcpy(dst, bp.baseAddress! + ri, first * MemoryLayout<Float32>.stride)
                if first < count {
                    memcpy(dst + first, bp.baseAddress!, (count - first) * MemoryLayout<Float32>.stride)
                }
            }
            ri = (ri + count) % cap
            n -= count
        }
        os_unfair_lock_unlock(lock)
    }
}
