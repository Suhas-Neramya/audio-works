import AudioToolbox
import Darwin
import Foundation

// MARK: - Output sample-rate conversion
//
// The engine renders at the Audio Works rate (up to 192 kHz); most headphones run at 48 kHz. AUHAL's
// built-in converter is audibly lossy: measured 192 -> 48 kHz it loses 1.7 dB at 16 kHz and 4.4 dB at
// 20 kHz and folds ultrasonics back only 22 dB down (best quality setting: still -2.3 dB at 20 kHz).
// This one is a linear-phase Kaiser-windowed sinc: flat to 20.5 kHz, aliases that land below 20.5 kHz
// are 120 dB down. It sits inside the output callback, so AUHAL always runs at the device rate.

/// Pulls `frames` rendered frames (non-interleaved, <= maxChunk) into the buffer list.
typealias SEOutputPull = @convention(c) (UnsafeMutableRawPointer, Int, UnsafeMutablePointer<AudioBufferList>) -> Void

struct SEOutputResamplerState {
    var pull: SEOutputPull
    var ctx: UnsafeMutableRawPointer
    var channels: Int
    var ratio: Double                  // input frames per output frame
    var taps: Int                      // multiple of 8
    var phases: Int
    var table: UnsafeMutablePointer<Float>                         // (phases + 1) x taps
    var coef: UnsafeMutablePointer<Float>                          // taps (scratch)
    var buf: UnsafeMutablePointer<UnsafeMutablePointer<Float>>     // per channel: history + new input
    var capacity: Int
    var fill: Int
    var pos: Double                    // read position of the next output frame in `buf`
    var abl: UnsafeMutablePointer<AudioBufferList>
}

final class SEOutputResampler {
    static let maxChunk = 4096
    private static let phases = 512
    let state: UnsafeMutablePointer<SEOutputResamplerState>
    var taps: Int { state.pointee.taps }

    init(inputRate: Double, outputRate: Double, channels: Int, pull: @escaping SEOutputPull, ctx: UnsafeMutableRawPointer) {
        let low = min(inputRate, outputRate), ch = max(channels, 1)
        // Transition band centred on the lower Nyquist: pass to 20.5 kHz (44.1 kHz and up), stop where
        // folding would reach 20.5 kHz. 120 dB stop band.
        let width = max(low - 41000, 0.07 * low) / inputRate
        let taps = min(max(Int((112 / (2.285 * 2 * Double.pi * width) / 8).rounded(.up)) * 8, 32), 2048)
        let cap = taps + Self.maxChunk + 8
        let buf = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: ch)
        for c in 0..<ch {
            buf[c] = .allocate(capacity: cap)
            buf[c].initialize(repeating: 0, count: cap)
        }
        let coef = UnsafeMutablePointer<Float>.allocate(capacity: taps)
        coef.initialize(repeating: 0, count: taps)
        state = .allocate(capacity: 1)
        state.initialize(to: SEOutputResamplerState(
            pull: pull, ctx: ctx, channels: ch, ratio: inputRate / outputRate, taps: taps, phases: Self.phases,
            table: seMakeSincTable(taps: taps, phases: Self.phases, beta: 12.27, cutoff: min(low / inputRate, 1)),
            coef: coef, buf: buf, capacity: cap, fill: taps / 2, pos: 0,
            abl: AudioBufferList.allocate(maximumBuffers: ch).unsafeMutablePointer))
    }

    deinit {
        let s = state.pointee
        for c in 0..<s.channels { s.buf[c].deallocate() }
        s.buf.deallocate(); s.table.deallocate(); s.coef.deallocate()
        free(s.abl)
        state.deallocate()
    }
}

/// Render thread: fill `out` (non-interleaved float, one buffer per channel) with `frames` frames.
func seResampleOutput(_ r: UnsafeMutablePointer<SEOutputResamplerState>, _ frames: Int, _ out: UnsafeMutableAudioBufferListPointer) {
    let taps = r.pointee.taps, ch = min(r.pointee.channels, out.count), ratio = r.pointee.ratio
    let table = r.pointee.table, coef = r.pointee.coef, buf = r.pointee.buf
    let phases = Double(r.pointee.phases)
    var pos = r.pointee.pos
    var done = 0
    while done < frames {
        var base = Int(pos)
        if base + taps > r.pointee.fill {
            // Drop what is behind the read position, then render exactly what the rest of this block needs.
            let drop = min(base, r.pointee.fill), keep = r.pointee.fill - drop
            for c in 0..<r.pointee.channels { memmove(buf[c], buf[c] + drop, keep * 4) }
            pos -= Double(drop); base -= drop
            let need = Int(pos + Double(frames - done - 1) * ratio) + taps - keep
            let n = min(max(need, 1), SEOutputResampler.maxChunk, r.pointee.capacity - keep)
            let abl = UnsafeMutableAudioBufferListPointer(r.pointee.abl)
            for c in 0..<r.pointee.channels {
                abl[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: UnsafeMutableRawPointer(buf[c] + keep))
            }
            r.pointee.pull(r.pointee.ctx, n, abl.unsafeMutablePointer)
            r.pointee.fill = keep + n
            continue
        }
        let ph = (pos - Double(base)) * phases
        let j = min(Int(ph), r.pointee.phases - 1)
        let f = Float(ph - Double(j))
        var h = UnsafePointer(table + j * taps)
        if f != 0 {
            let a = table + j * taps, b = a + taps
            for k in 0..<taps { coef[k] = a[k] + (b[k] - a[k]) * f }
            h = UnsafePointer(coef)
        }
        for c in 0..<ch {
            let x = buf[c] + base
            var acc = SIMD8<Float>.zero
            var k = 0
            while k < taps {
                acc += UnsafeRawPointer(h + k).loadUnaligned(as: SIMD8<Float>.self) * UnsafeRawPointer(x + k).loadUnaligned(as: SIMD8<Float>.self)
                k += 8
            }
            if let d = out[c].mData { d.assumingMemoryBound(to: Float.self)[done] = acc.sum() }
        }
        pos += ratio
        done += 1
    }
    r.pointee.pos = pos
    for c in ch..<max(out.count, ch) where c < out.count { if let d = out[c].mData { memset(d, 0, frames * 4) } }
}
