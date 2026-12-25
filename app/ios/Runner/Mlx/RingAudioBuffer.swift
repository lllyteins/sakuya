import Foundation

/// Pure in-memory 60-second 16kHz mono PCM ring buffer (zero temp files on disk).
final class RingAudioBuffer {
  static let sampleRate: Int = 16_000
  static let defaultCapacitySamples: Int = 60 * 16_000

  private let lock = NSLock()
  private var storage: [Int16]
  private var writeIndex: Int = 0
  private var count: Int = 0
  let capacity: Int

  init(capacitySamples: Int = defaultCapacitySamples) {
    self.capacity = max(1, capacitySamples)
    self.storage = Array(repeating: 0, count: self.capacity)
  }

  func append(_ samples: [Int16]) {
    guard !samples.isEmpty else { return }
    lock.lock()
    defer { lock.unlock() }
    for s in samples {
      storage[writeIndex] = s
      writeIndex = (writeIndex + 1) % capacity
      if count < capacity { count += 1 }
    }
  }

  /// Drains all buffered samples in chronological order without touching disk.
  func drainAll() -> [Int16] {
    lock.lock()
    defer { lock.unlock() }
    guard count > 0 else { return [] }
    var out = [Int16]()
    out.reserveCapacity(count)
    let start = (writeIndex - count + capacity) % capacity
    if start + count <= capacity {
      out.append(contentsOf: storage[start..<(start + count)])
    } else {
      out.append(contentsOf: storage[start..<capacity])
      out.append(contentsOf: storage[0..<(count - (capacity - start))])
    }
    writeIndex = 0
    count = 0
    return out
  }

  var bufferedDurationMs: Int {
    lock.lock()
    let c = count
    lock.unlock()
    return (c * 1000) / Self.sampleRate
  }

  func clear() {
    lock.lock()
    writeIndex = 0
    count = 0
    lock.unlock()
  }
}
