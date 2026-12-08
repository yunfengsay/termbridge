import Foundation

/// Visual energy mode of the volumetric Siri-like voice aura orb.
enum VoiceAuraMode: Equatable, Sendable {
  case idle
  case connecting
  case listening
  case muted
  case speaking
  case tool

  /// Base orbital animation speed multiplier matching Android `VoiceLevelView.animationSpeed()`.
  var baseSpeed: Float {
    switch self {
    case .idle: return 0.42
    case .muted: return 0.28
    case .connecting: return 0.72
    case .listening: return 0.92
    case .tool: return 1.28
    case .speaking: return 1.38
    }
  }

  /// Shader palette bias (`0` listening, `1` speaking warm radiance, `2` tool focus, `3` muted cool).
  var shaderModeTint: Float {
    switch self {
    case .idle, .connecting, .listening: return 0.0
    case .speaking: return 1.0
    case .tool: return 2.0
    case .muted: return 3.0
    }
  }

  /// Gentle organic baseline breathing so the orb never looks dead or frozen.
  func baselineEnergy(seconds: Float) -> Float {
    switch self {
    case .idle: return 0.055 + 0.020 * sin(seconds * 1.10)
    case .muted: return 0.018 + 0.006 * sin(seconds * 0.80)
    case .connecting: return 0.11 + 0.045 * sin(seconds * 1.85)
    case .listening: return 0.085 + 0.028 * sin(seconds * 1.45)
    case .tool: return 0.30 + 0.085 * sin(seconds * 2.35)
    case .speaking: return 0.28 + 0.10 * sin(seconds * 2.85)
    }
  }
}

/// Perceptual voice-level dynamics ported from Android `VoiceLevelDynamics` for silky Siri-like response.
///
/// Removes mic noise floor, applies a soft exponential compressor so normal conversational volume
/// visibly drives the orb while preserving headroom for emphatic peaks, and tracks short-term
/// syllable transients (`rhythm`) for fluid organic acceleration.
enum VoiceAuraDynamics {
  static let frameMs: Float = 16.0
  static let maxFrameMs: Float = 50.0

  private static let inputFloor: Float = 0.012
  private static let inputRange: Float = 0.23
  private static let inputCompression: Float = 2.1
  private static let inputCompressionMax: Float = 1.0 - exp(-2.1)
  private static let inputDeadband: Float = 0.007
  private static let inputAttack: Float = 0.78
  private static let inputRelease: Float = 0.24
  private static let rhythmLevelWeight: Float = 0.46
  private static let rhythmTransientGain: Float = 4.1
  private static let attackMs: Float = 42.0
  private static let releaseMs: Float = 190.0
  private static let rhythmAttackMs: Float = 30.0
  private static let rhythmReleaseMs: Float = 165.0
  private static let energySpeedGain: Float = 1.12
  private static let rhythmSpeedGain: Float = 2.15
  private static let settleEpsilon: Float = 0.002

  static func amplify(_ level: Float) -> Float {
    let clamped = min(1.0, max(0.0, level))
    let normalized = min(1.0, max(0.0, (clamped - inputFloor) / inputRange))
    let compressed = 1.0 - exp(-normalized * inputCompression)
    return min(1.0, max(0.0, compressed / inputCompressionMax))
  }

  static func rhythmTarget(previous: Float, current: Float) -> Float {
    let level = min(1.0, max(0.0, current))
    let transient = abs(level - min(1.0, max(0.0, previous)))
    return min(1.0, max(0.0, level * rhythmLevelWeight + transient * rhythmTransientGain))
  }

  static func filterInput(current: Float, target: Float) -> Float {
    let delta = target - current
    if abs(delta) < inputDeadband { return current }
    return current + delta * (delta > 0 ? inputAttack : inputRelease)
  }

  static func animate(current: Float, target: Float, elapsedMs: Float) -> Float {
    let timeConstant = target > current ? attackMs : releaseMs
    let progress = 1.0 - exp(-max(1.0, elapsedMs) / timeConstant)
    let next = current + (target - current) * progress
    return abs(target - next) < settleEpsilon ? target : next
  }

  static func animateRhythm(current: Float, target: Float, elapsedMs: Float) -> Float {
    let timeConstant = target > current ? rhythmAttackMs : rhythmReleaseMs
    let progress = 1.0 - exp(-max(1.0, elapsedMs) / timeConstant)
    return current + (target - current) * progress
  }

  static func phaseAdvance(elapsedMs: Float, baseSpeed: Float, energy: Float, rhythm: Float) -> Float {
    let clampedEnergy = min(1.0, max(0.0, energy))
    let clampedRhythm = min(1.0, max(0.0, rhythm))
    let audioMultiplier = 1.0 + clampedEnergy * energySpeedGain + clampedRhythm * rhythmSpeedGain
    return min(maxFrameMs, max(1.0, elapsedMs)) / 1_000.0 * baseSpeed * audioMultiplier
  }
}

/// Pure harmonic ring deformation math ported from Android `VoiceRingDynamics`.
enum VoiceRingDynamics {
  private static let idleDeformation: Float = 0.018
  private static let audioDeformation: Float = 0.18

  static func radialOffset(
    angle: Float,
    ringIndex: Int,
    seconds: Float,
    energy: Float,
    speed: Float = 1.0
  ) -> Float {
    let phase = Float(ringIndex) * 0.91
    let harmonic =
      sin(angle * Float(3 + ringIndex % 3) + seconds * speed * 1.8 + phase) * 0.52
      + sin(angle * Float(6 + ringIndex % 2) - seconds * speed * 1.25 + phase * 1.7) * 0.30
      + sin(angle * Float(10 + ringIndex % 4) + seconds * speed * 0.72 - phase * 0.6) * 0.18
    return harmonic * deformationAmplitude(energy: energy)
  }

  static func deformationAmplitude(energy: Float) -> Float {
    idleDeformation + min(1.0, max(0.0, energy)) * audioDeformation
  }
}

/// Stateful per-frame animator stepped by `TimelineView(.animation)` at 60/120 Hz.
struct VoiceAuraFrameState: Sendable {
  private(set) var displayedLevel: Float = 0
  private(set) var displayedRhythm: Float = 0
  private(set) var filteredInput: Float = 0
  private(set) var previousAmplified: Float = 0
  private(set) var targetLevel: Float = 0
  private(set) var targetRhythm: Float = 0
  private(set) var motionPhase: Float
  private var lastTimestamp: TimeInterval?

  struct Snapshot: Equatable, Sendable {
    let energy: Float
    let rhythm: Float
    let seconds: Float
    let phase: Float
    let modeTint: Float
  }

  init(initialPhase: Float = 0) {
    self.motionPhase = initialPhase
  }

  mutating func step(
    timestamp: TimeInterval,
    rawLevel: Float,
    mode: VoiceAuraMode
  ) -> Snapshot {
    let elapsedMs: Float
    if let last = lastTimestamp {
      let dt = Float((timestamp - last) * 1_000.0)
      elapsedMs = min(VoiceAuraDynamics.maxFrameMs, max(1.0, dt))
    } else {
      elapsedMs = VoiceAuraDynamics.frameMs
    }
    lastTimestamp = timestamp

    if mode == .muted || mode == .idle {
      previousAmplified = 0
      filteredInput = 0
      targetLevel = 0
      targetRhythm = 0
    } else {
      let amplified = VoiceAuraDynamics.amplify(rawLevel)
      targetRhythm = VoiceAuraDynamics.rhythmTarget(previous: previousAmplified, current: amplified)
      previousAmplified = amplified
      filteredInput = VoiceAuraDynamics.filterInput(current: filteredInput, target: amplified)
      targetLevel = filteredInput
    }

    displayedLevel = VoiceAuraDynamics.animate(
      current: displayedLevel,
      target: targetLevel,
      elapsedMs: elapsedMs
    )
    displayedRhythm = VoiceAuraDynamics.animateRhythm(
      current: displayedRhythm,
      target: targetRhythm,
      elapsedMs: elapsedMs
    )

    let seconds = Float(timestamp.truncatingRemainder(dividingBy: 3_600.0))
    let baseline = mode.baselineEnergy(seconds: seconds)
    let energy = min(1.0, max(0.0, max(displayedLevel, baseline)))

    motionPhase += VoiceAuraDynamics.phaseAdvance(
      elapsedMs: elapsedMs,
      baseSpeed: mode.baseSpeed,
      energy: displayedLevel,
      rhythm: displayedRhythm
    )
    if motionPhase > 10_000 {
      motionPhase = motionPhase.truncatingRemainder(dividingBy: Float.pi * 2.0)
    }

    return Snapshot(
      energy: energy,
      rhythm: displayedRhythm,
      seconds: seconds,
      phase: motionPhase,
      modeTint: mode.shaderModeTint
    )
  }
}
