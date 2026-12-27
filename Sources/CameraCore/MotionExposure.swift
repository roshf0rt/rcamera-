import Foundation

/// Auto exposure for video. RCamera uses RWater's `Policy.holdShutter`: ISO glides every frame while
/// the shutter stays on 180° (`CineExposure.referenceShutter`), leaving it only at the ends of the ISO range.
/// Apple Log can be exposed to the right (`bias`), without handing over to native AE at the ISO limits.
///
/// The legacy `Policy.classic` keeps ISO comfortable first (`comfortISO`): in dim light the shutter slows
/// up to a stop past 180° before the ISO climbs. When ISO alone cannot reach the brightness at all, the shutter gives up to one stop (faster in
/// bright light, slower in the dark, never longer than a frame). Past that, for `patience` steps in a row, the light is
/// out of reach of 180° and the iPhone's own auto exposure takes over, until the light has been back within
/// 0.7 stops for as long. The wait keeps a brief flash or a noisy meter from throwing the camera between
/// the two every frame.
///
/// The meter is the camera's: `AVCaptureDevice.exposureTargetOffset`, which in custom exposure still says
/// how far the picture is from the camera's target, with the EV bias added.
public enum MotionExposure {
    /// How the loop splits the light between shutter and ISO.
    public enum Policy: Equatable, Sendable {
        /// Legacy: a comfortable ISO first, the shutter bends up to a stop, the camera takes over out of reach.
        case classic
        /// RCamera / RWater: the shutter holds 180° and the ISO does all the work; the shutter leaves 180° only past the
        /// ends of the ISO range, on the same ramp, and the camera never takes over.
        case holdShutter
    }
    public enum Mode: Equatable, Sendable {
        /// The loop sets shutter and ISO.
        case motion
        /// The camera's own auto exposure runs.
        case native
    }

    /// How the picture stands, for the light on the viewfinder.
    public enum Status: Equatable, Sendable {
        /// On the 180° shutter and exposed right: green.
        case cinematic
        /// On the 180° shutter, still ramping to the target: amber.
        case settling
        /// The shutter had to leave 180° by `stops`: positive faster (too much light), negative slower.
        case bent(stops: Double)
        /// Out of reach of 180°; the camera's own auto exposure runs.
        /// With `Policy.holdShutter` the loop keeps running and this says the light is past what the shutter and
        /// ISO can make by more than `outOfReach` stops.
        case handedOver(tooBright: Bool)
        /// The camera's meter did not answer a test change in exposure; its own auto exposure runs.
        case noMeter
    }

    /// A fallback for devices whose custom-exposure offset does not respond.
    /// Anchor to the actual frame metered by iOS, including its EV setting.
    /// Once on manual exposure use the same ramp as the hardware meter.
    public struct FrameMeter: Sendable {
        private var targetEV: Double?
        public init() {}

        public mutating func offset(luma: Double, log: Bool, bias: Double) -> Double? {
            guard luma.isFinite, (0...1).contains(luma), bias.isFinite else { return nil }
            let linear = log ? Double(AppleLog.decode(Float(luma))) : pow(luma, 2.2)
            let measured = log2(max(0.0001, linear))
            if targetEV == nil { targetEV = measured - bias }
            guard let targetEV else { return nil }
            return min(4, max(-4, measured - targetEV - bias))
        }
    }

    /// Show the exposure actually delivered, even when the device is still
    /// applying the last request. ND describes the remaining deficit at min ISO.
    public static func readout(current: CineExposure.Setting, fps: Int, limits: CineExposure.Limits,
                               status: Status) -> Status {
        switch status {
        case .noMeter, .settling, .handedOver: return status
        case .cinematic, .bent: break
        }
        let reference = CineExposure.shutter(fps: fps)
        let ratio = current.duration / reference
        if abs(ratio - 1) <= 0.005 {
            return status == .cinematic ? .cinematic : .settling
        }
        let gap = shortfall(exposure: current.iso * current.duration, reference: reference, limits: limits)
        guard gap.stops > 0 else { return .settling }
        return .bent(stops: gap.tooBright ? gap.stops : -gap.stops)
    }

    /// Native AE fallback when the exposure offset is not reliable. Keep
    /// the cap at half a frame until the ISO required there exceeds the
    /// sensor's limit. Use a smaller threshold on the way back to avoid pumping.
    public static func fallbackCap(current: CineExposure.Setting, fps: Int,
                                   limits: CineExposure.Limits, lifted: Bool) -> Double {
        let frame = min(limits.maxDuration, 1 / Double(max(1, fps)))
        let reference = min(frame, max(limits.minDuration, CineExposure.shutter(fps: fps)))
        let isoNeeded = current.iso * current.duration / reference
        if lifted && isoNeeded > limits.maxISO * 0.94 { return frame }
        if current.iso >= limits.maxISO * 0.995 && current.duration >= reference * 0.99 { return frame }
        return reference
    }

    /// Which way the camera's meter reads, found out on the device itself: the loop makes the picture a little
    /// brighter (or darker), waits for the meter, and sees which way `exposureTargetOffset` moved. The sign of
    /// the offset is then no guess, and a meter that does not move is caught instead of steered by.
    public enum Meter {
        /// Stops of exposure the test changes the picture by.
        public static let probeStops = 0.6
        /// Loop steps to wait after the change before reading the meter.
        public static let settleSteps = 4

        /// +1 when a brighter picture reads as a higher offset, -1 when it reads lower, 0 when the meter hardly moved.
        public static func sign(before: Double, after: Double, stops: Double) -> Double {
            guard stops.isFinite, abs(stops) >= 0.3 else { return 0 }
            let moved = (after - before) / stops
            // A response much larger than the probe is usually a scene or format change.
            guard (0.5 ... 1.5).contains(abs(moved)) else { return 0 }
            return moved > 0 ? 1 : -1
        }

        /// The test change from `current`: brighter when the ISO range has room above, otherwise darker, with
        /// the shutter untouched. Nil when the range has no room either way.
        public static func probe(current: CineExposure.Setting, limits: CineExposure.Limits) -> (setting: CineExposure.Setting, stops: Double)? {
            let up = current.iso * pow(2, probeStops)
            if up <= limits.maxISO { return (.init(iso: up, duration: current.duration), probeStops) }
            let down = current.iso * pow(2, -probeStops)
            if down >= limits.minISO { return (.init(iso: down, duration: current.duration), -probeStops) }
            return nil
        }
    }

    public struct Decision: Equatable, Sendable {
        public var mode: Mode
        /// Shutter and ISO to set. Nil hands exposure to the camera.
        public var setting: CineExposure.Setting?
        public var status: Status
        /// Steps in a row the light has stood past the threshold for switching mode; pass it to the next step.
        public var strikes = 0
        /// `Policy.holdShutter`: how fast the exposure is moving, in stops per second; pass it to the next step.
        public var velocity = 0.0
    }

    /// Steps in a row past a threshold before the mode switches.
    public static let patience = 6

    /// Stops past the ISO range at which the loop hands over to the camera.
    public static let handOver = 1.0
    /// Stops past the ISO range below which it takes exposure back.
    public static let takeBack = 0.7
    /// Share of the metering error corrected per step.
    public static let rate = 0.2
    /// Errors smaller than this, in stops, are left alone, so the picture does not pump.
    public static let deadband = 0.1

    /// How many stops beyond the ISO range the exposure `exposure` (ISO × seconds) lies at the shutter
    /// `reference`; zero when ISO alone can make it.
    public static func shortfall(exposure: Double, reference: Double, limits: CineExposure.Limits) -> (stops: Double, tooBright: Bool) {
        let iso = exposure / reference
        if iso < limits.minISO { return (log2(limits.minISO / iso), true) }
        if iso > limits.maxISO { return (log2(iso / limits.maxISO), false) }
        return (0, false)
    }

    /// One step. `current` is what the camera runs now, `offset` how far the metered picture is above the
    /// target in stops (positive: too bright), as `AVCaptureDevice.exposureTargetOffset` reports it.
    /// `strikes` is the last decision's.
    public static func step(
        mode: Mode,
        current: CineExposure.Setting,
        offset: Double,
        fps: Int,
        limits: CineExposure.Limits,
        mainsHz: Int? = nil,
        strikes: Int = 0,
        policy: Policy = .classic,
        bias: Double = 0,
        velocity: Double = 0,
        interval: Double = 0.1
    ) -> Decision {
        if policy == .holdShutter {
            return holdStep(mode: mode, current: current, offset: offset, fps: fps, limits: limits, mainsHz: mainsHz, bias: bias, velocity: velocity, interval: interval)
        }
        let longest = min(limits.maxDuration, 1 / Double(max(fps, 1)))
        let reference = min(max(CineExposure.referenceShutter(fps: fps, mainsHz: mainsHz), limits.minDuration), longest)
        let wanted = current.iso * current.duration * pow(2, -offset)
        let gap = shortfall(exposure: wanted, reference: reference, limits: limits)

        switch mode {
        case .native:
            guard gap.stops <= takeBack else {
                return Decision(mode: .native, setting: nil, status: .handedOver(tooBright: gap.tooBright))
            }
            guard strikes + 1 >= patience else {
                // Within reach, not for long enough yet: amber while the camera still runs.
                return Decision(mode: .native, setting: nil, status: .settling, strikes: strikes + 1)
            }
            // The camera was exposing right, so the loop starts from its brightness at once.
            return place(exposure: wanted, reference: reference, longest: longest, limits: limits, offset: 0)
        case .motion:
            var outOfReach = 0
            if gap.stops > handOver {
                outOfReach = strikes + 1
                if outOfReach >= patience {
                    return Decision(mode: .native, setting: nil, status: .handedOver(tooBright: gap.tooBright))
                }
            }
            let correction = abs(offset) < deadband ? 0 : -offset * rate
            let exposure = current.iso * current.duration * pow(2, correction)
            var decision = place(exposure: exposure, reference: reference, longest: longest, limits: limits, offset: offset)
            decision.strikes = outOfReach
            return decision
        }
    }

    /// The ISO the loop would rather not pass: 25 times the camera's lowest (about ISO 800 on a main camera, where
    /// pictures are still clean). Past it the shutter lengthens before the ISO climbs any further.
    public static func comfortISO(limits: CineExposure.Limits) -> Double {
        min(limits.maxISO, max(limits.minISO * 25, 640))
    }

    /// Shutter and ISO for `exposure`: 180° while the ISO stays comfortable; in dimmer light the shutter slows
    /// (at most a stop past 180°, never longer than a frame) to keep the ISO down; at the ends of the ISO range
    /// the shutter bends the other way as well.
    private static func place(exposure: Double, reference: Double, longest: Double, limits: CineExposure.Limits, offset: Double) -> Decision {
        let iso = exposure / reference
        let comfort = comfortISO(limits: limits)
        if iso >= limits.minISO, iso <= comfort {
            // The shutter is already on 180°; the status goes green once the picture has ramped near its target.
            let status: Status = abs(offset) < 0.5 ? .cinematic : .settling
            return Decision(mode: .motion, setting: .init(iso: iso, duration: reference), status: status)
        }
        if iso > comfort {
            let slowest = min(longest, reference * 2)
            let duration = min(slowest, exposure / comfort)
            let finalISO = exposure / duration
            if finalISO <= limits.maxISO {
                let status: Status = duration > reference * 1.02 ? .bent(stops: log2(reference / duration)) : (abs(offset) < 0.5 ? .cinematic : .settling)
                return Decision(mode: .motion, setting: .init(iso: finalISO, duration: duration), status: status)
            }
        }
        let edgeISO = iso < limits.minISO ? limits.minISO : limits.maxISO
        let duration = min(max(exposure / edgeISO, limits.minDuration), longest)
        let finalISO = min(max(exposure / duration, limits.minISO), limits.maxISO)
        return Decision(
            mode: .motion,
            setting: .init(iso: finalISO, duration: duration),
            status: .bent(stops: log2(reference / duration))
        )
    }
    // MARK: Holding the shutter (RWater)

    /// `Policy.holdShutter` moves the exposure like a hand on a dial, every frame: at a speed that follows the
    /// error (`glideGain` per second), never faster than `glideSpeed`, and that speed itself changes no faster
    /// than `glideAccel`, so a change of light starts and ends softly instead of in steps.
    public static let glideGain = 1.6
    /// The fastest the exposure moves, in stops per second.
    public static let glideSpeed = 1.5
    /// How fast that speed may change, in stops per second per second.
    public static let glideAccel = 4.0
    /// Meter wobble under this, in stops, is ignored (a soft edge, not a step).
    public static let glideQuiet = 0.08
    /// Stops past the ends of ISO and shutter at which `Policy.holdShutter` says the light is out of reach.
    public static let outOfReach = 1.0

    /// One step with the shutter held on 180°. `bias` moves the target: +0.7 exposes 0.7 stops brighter than
    /// the camera would (ETTR for Log). `velocity` is the last decision's, `interval` the seconds since it.
    static func holdStep(mode: Mode, current: CineExposure.Setting, offset: Double, fps: Int, limits: CineExposure.Limits, mainsHz: Int?, bias: Double, velocity: Double, interval: Double) -> Decision {
        let longest = min(limits.maxDuration, 1 / Double(max(fps, 1)))
        let reference = min(max(CineExposure.referenceShutter(fps: fps, mainsHz: mainsHz), limits.minDuration), longest)
        let error = offset - bias
        let dt = min(max(interval, 0.005), 0.25)
        let exposure: Double
        var speed = 0.0
        switch mode {
        case .native:
            // Native AE already applied its correction. Keep its brightness on handoff:
            // a delayed offset must never produce a multi-stop jump on the first frame.
            exposure = current.iso * current.duration
        case .motion:
            // Prefer a small underexposure to dragging the shutter at maximum ISO.
            // At 30 fps 1/50 -> 1/60 costs 0.263 EV. Fade out the preference
            // in real darkness. Keep the existing glide limits on both sides.
            let over = log2(current.iso * current.duration / (limits.maxISO * reference))
            let demand = over - error
            let preference = min(max(demand, 0), 0.28) * min(max((0.85 - demand) / 0.57, 0), 1)
            let adjusted = error + preference
            // The quiet zone used to strand the shutter just short of 180°
            // even after the metered target came back into the ISO range.
            let below = log2(current.iso * current.duration / (limits.minISO * reference))
            let recovering = (over > 0 && demand <= 0.28) || (below < 0 && below - error >= -0.0001)
            let deadband = recovering ? 0.0 : glideQuiet
            let quiet = abs(adjusted) <= deadband ? 0 : adjusted - deadband * (adjusted > 0 ? 1 : -1)
            let wanted = min(max(-quiet * glideGain, -glideSpeed), glideSpeed)
            let change = glideAccel * dt
            speed = velocity + min(max(wanted - velocity, -change), change)
            // Never past the target within one step.
            if quiet != 0, abs(speed * dt) > abs(quiet) { speed = -quiet / dt }
            exposure = current.iso * current.duration * pow(2, speed * dt)
        }
        let iso = exposure / reference
        // At the ISO boundary a sub-per-mille residual is smaller than the
        // device command threshold. Finish the move instead of stalling there.
        let tolerance = mode == .motion ? 0.001 : 0
        if iso >= limits.minISO * (1 - tolerance), iso <= limits.maxISO * (1 + tolerance) {
            let iso = min(limits.maxISO, max(limits.minISO, iso))
            let status: Status = abs(error) < 0.5 ? .cinematic : .settling
            return Decision(mode: .motion, setting: .init(iso: iso, duration: reference), status: status, velocity: speed)
        }
        let edgeISO = iso < limits.minISO ? limits.minISO : limits.maxISO
        let duration = min(max(exposure / edgeISO, limits.minDuration), longest)
        let finalISO = min(max(exposure / duration, limits.minISO), limits.maxISO)
        // At the end of both the ISO and the shutter, an error past `outOfReach` is light the camera cannot make.
        let atEnd = iso < limits.minISO ? duration <= limits.minDuration * 1.001 : duration >= longest * 0.999
        let status: Status = atEnd && abs(error) > outOfReach
            ? .handedOver(tooBright: iso < limits.minISO)
            : .bent(stops: log2(reference / duration))
        // Pressed against the end, the dial stops.
        return Decision(mode: .motion, setting: .init(iso: finalISO, duration: duration), status: status, velocity: atEnd ? 0 : speed)
    }
}

/// Cross-check the camera meter against ungraded frames and the response to actual ISO/shutter changes.
public struct MeterWatch: Equatable, Sendable {
    private struct Sample: Equatable, Sendable {
        var exposureEV: Double
        var offset: Double
        var luma: Double?
    }
    /// Steps in a row the contradiction must last (half a second with the loop on every frame).
    public static let stuckSteps = 15
    /// The meter reading, in stops, that counts as far off.
    public static let pinned = 3.0
    /// A picture darker than this (mean, 0…1) cannot be "far too bright"; one brighter than `white` not "far too dark".
    public static let black = 0.25
    public static let white = 0.75

    private var stuck = 0
    private var anchor: Sample?

    public init() {}

    /// `offset` is the meter as the loop reads it (positive: too bright); `pictureLuma` the picture's mean
    /// brightness, nil when unknown (then rely only on a worsening response). True when the meter should be tested again.
    public mutating func check(offset: Double, pictureLuma: Double?, current: CineExposure.Setting? = nil) -> Bool {
        // Apple Log compresses highlights, so the mean may never reach 0.75 even when
        // the graded preview is white. A stop of applied correction should reduce the
        // meter error. If it grows instead, check that the scene did not get darker
        // (or brighter for a negative correction) before handing back to native AE.
        if let current {
            let sample = Sample(exposureEV: log2(current.iso * current.duration), offset: offset, luma: pictureLuma)
            if let start = anchor {
                let delta = sample.exposureEV - start.exposureEV
                if abs(delta) >= 0.8 {
                    anchor = sample
                    let direction = delta > 0 ? 1.0 : -1.0
                    let response = (offset - start.offset) * direction
                    let inconsistent = pictureLuma.map { luma in
                        let moved = (luma - (start.luma ?? luma)) * direction
                        let extreme = direction > 0 ? luma > 0.65 : luma < 0.18
                        return moved > 0.025 || extreme
                    }
                    if -offset * direction > 0.5, response < 0.15, inconsistent ?? (response < -0.35) {
                        reset()
                        return true
                    }
                }
            } else {
                anchor = sample
            }
        }
        let contradicts: Bool
        if let luma = pictureLuma {
            contradicts = (offset >= Self.pinned && luma < Self.black) || (offset <= -Self.pinned && luma > Self.white)
        } else {
            contradicts = false
        }
        stuck = contradicts ? stuck + 1 : 0
        guard stuck >= Self.stuckSteps else { return false }
        reset()
        return true
    }

    public mutating func reset() {
        anchor = nil
        stuck = 0
    }
}

/// How far to the right Apple Log is exposed (ETTR), taken back while highlights clip.
///
/// Fed a few times a second with the share of the picture piled up at the top of the Log signal
/// (`HighlightMeter.clippedShare`): above `clipLimit` the bias drops quickly, below `clearLimit` it creeps back
/// to the target, in between it stays. It stops at zero: at worst the picture is exposed as the camera meters it.
public struct HighlightGuard: Equatable, Sendable {
    /// Share of clipped pixels that starts taking the bias back.
    public static let clipLimit = 0.01
    /// Under this share the bias returns to the target.
    public static let clearLimit = 0.003
    public static let dropPerUpdate = 0.15
    public static let risePerUpdate = 0.03
    /// The lowest the bias goes, in stops: the camera's own metering. The guard only takes back the push to the
    /// right; it never exposes darker than the iPhone would.
    public static let floor = 0.0

    public private(set) var bias: Double

    public init(bias: Double = 0) {
        self.bias = bias
    }

    /// The bias to use now, for a wanted `target` and the latest `clippedShare` (nil: nothing measured).
    @discardableResult
    public mutating func update(target: Double, clippedShare: Double?) -> Double {
        guard let share = clippedShare else {
            bias = target
            return bias
        }
        if share > Self.clipLimit {
            bias = max(Self.floor, min(bias, target) - Self.dropPerUpdate)
        } else if share < Self.clearLimit {
            bias = min(target, bias + Self.risePerUpdate)
        } else {
            bias = min(bias, target)
        }
        return bias
    }
}

/// Finds clipping in a Log picture: a clipped sensor piles its brightest pixels up at one code value, near the top
/// of the signal, where an unclipped highlight spreads out.
public enum HighlightMeter {
    /// Levels under this (0...1 of the signal) are never taken for clipping: Apple Log reaches the sensor's
    /// limit around 0.85–0.95.
    public static let floor = 0.75
    /// How close to the brightest level a pixel counts as piled up.
    public static let width = 0.006

    /// Share of `levels` (0...1) at the brightest level, when that level is high enough to be the clip point.
    public static func clippedShare(levels: [Double]) -> Double {
        guard let peak = levels.max(), peak >= floor else { return 0 }
        let piled = levels.reduce(0) { $0 + ($1 >= peak - width ? 1 : 0) }
        return Double(piled) / Double(levels.count)
    }

    /// The level of a 10-bit video-range luma code (64...940), 0...1.
    public static func level(videoRangeCode code: Int) -> Double {
        min(max(Double(code - 64) / 876, 0), 1)
    }
}
