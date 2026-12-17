import MetalKit
import SwiftUI

/// Uniform payload matching `VoiceAuraUniforms` in the runtime-compiled MSL fragment shader.
/// Keep field layout strictly aligned with the Metal struct.
private struct VoiceAuraUniforms {
  var resolution: SIMD2<Float>
  var centerY: Float
  var baseRadius: Float
  var energy: Float
  var rhythm: Float
  var seconds: Float
  var phase: Float
  var modeTint: Float
  var compact: Float
}

/// 60/120 Hz GPU-rendered volumetric Siri-style Voice Aura Orb.
///
/// Compiles the volumetric 7-lobe MSL fragment shader directly on the device GPU via
/// `MTLDevice.makeLibrary(source:)` inside `MTKView`, achieving silky 120 Hz ProMotion rendering
/// with zero SwiftUI view-diffing overhead per frame and zero offline MetalToolchain build requirement.
/// Falls back cleanly to a multi-ring SwiftUI `Canvas` renderer if Metal is unavailable.
struct VoiceAuraOrbView: View {
  let mode: VoiceAuraMode
  let levelProvider: () -> Float
  var centerYFraction: CGFloat = 0.36
  var compact: Bool = false

  var body: some View {
    Group {
      if MTLCreateSystemDefaultDevice() != nil {
        MetalVoiceAuraRepresentable(
          mode: mode,
          levelProvider: levelProvider,
          centerYFraction: centerYFraction,
          compact: compact
        )
      } else {
        FallbackVoiceAuraCanvas(
          mode: mode,
          levelProvider: levelProvider,
          centerYFraction: centerYFraction,
          compact: compact
        )
      }
    }
    .accessibilityHidden(true)
  }
}

// MARK: - Native 120 Hz MTKView Volumetric GPU Renderer

private struct MetalVoiceAuraRepresentable: UIViewRepresentable {
  let mode: VoiceAuraMode
  let levelProvider: () -> Float
  let centerYFraction: CGFloat
  let compact: Bool

  func makeCoordinator() -> Coordinator {
    Coordinator(
      mode: mode,
      levelProvider: levelProvider,
      centerYFraction: centerYFraction,
      compact: compact
    )
  }

  func makeUIView(context: Context) -> MTKView {
    let view = MTKView()
    view.device = MTLCreateSystemDefaultDevice()
    view.colorPixelFormat = .bgra8Unorm
    view.framebufferOnly = true
    view.preferredFramesPerSecond = compact ? 60 : 120
    view.enableSetNeedsDisplay = false
    view.isPaused = false
    view.isOpaque = !compact
    view.backgroundColor = compact ? .clear : UIColor(red: 0.016, green: 0.018, blue: 0.026, alpha: 1)
    view.clearColor = compact
      ? MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
      : MTLClearColor(red: 0.016, green: 0.018, blue: 0.026, alpha: 1)
    view.layer.isOpaque = !compact
    context.coordinator.configure(view: view)
    view.delegate = context.coordinator
    return view
  }

  func updateUIView(_ uiView: MTKView, context: Context) {
    context.coordinator.mode = mode
    context.coordinator.levelProvider = levelProvider
    context.coordinator.centerYFraction = centerYFraction
    context.coordinator.compact = compact
  }

  final class Coordinator: NSObject, MTKViewDelegate {
    var mode: VoiceAuraMode
    var levelProvider: () -> Float
    var centerYFraction: CGFloat
    var compact: Bool

    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var frameState = VoiceAuraFrameState(
      initialPhase: Float(Date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60.0))
    )

    init(
      mode: VoiceAuraMode,
      levelProvider: @escaping () -> Float,
      centerYFraction: CGFloat,
      compact: Bool
    ) {
      self.mode = mode
      self.levelProvider = levelProvider
      self.centerYFraction = centerYFraction
      self.compact = compact
    }

    func configure(view: MTKView) {
      guard let device = view.device else { return }
      commandQueue = device.makeCommandQueue()
      do {
        let library = try device.makeLibrary(source: Self.mslSource, options: nil)
        guard
          let vertexFn = library.makeFunction(name: "voiceAuraVertex"),
          let fragmentFn = library.makeFunction(name: "voiceAuraFragment")
        else { return }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertexFn
        descriptor.fragmentFunction = fragmentFn
        descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
        if compact {
          descriptor.colorAttachments[0].isBlendingEnabled = true
          descriptor.colorAttachments[0].sourceRGBBlendFactor = .one
          descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
          descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
          descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
      } catch {
        pipelineState = nil
      }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
      guard
        let pipelineState,
        let commandQueue,
        let drawable = view.currentDrawable,
        let passDescriptor = view.currentRenderPassDescriptor,
        let commandBuffer = commandQueue.makeCommandBuffer(),
        let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
      else { return }

      let width = Float(max(1.0, view.drawableSize.width))
      let height = Float(max(1.0, view.drawableSize.height))
      let shortSide = min(width, height)
      let centerY = compact ? height * 0.5 : height * Float(centerYFraction)
      let baseRadius = compact
        ? shortSide * 0.40
        : min(width * 0.27, height * 0.155)

      let snapshot = frameState.step(
        timestamp: ProcessInfo.processInfo.systemUptime,
        rawLevel: levelProvider(),
        mode: mode
      )

      var uniforms = VoiceAuraUniforms(
        resolution: SIMD2<Float>(width, height),
        centerY: centerY,
        baseRadius: baseRadius / shortSide,
        energy: snapshot.energy,
        rhythm: snapshot.rhythm,
        seconds: snapshot.seconds,
        phase: snapshot.phase,
        modeTint: snapshot.modeTint,
        compact: compact ? 1.0 : 0.0
      )

      encoder.setRenderPipelineState(pipelineState)
      encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VoiceAuraUniforms>.stride, index: 0)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
      encoder.endEncoding()
      commandBuffer.present(drawable)
      commandBuffer.commit()
    }

    /// Borderless atmospheric volumetric fluid-cloud GPU fragment shader.
    /// Zero hard circle borders or stroked rings — only a softly feathered organic edge
    /// that breathes and ripples smoothly with voice energy.
    private static let mslSource = """
      #include <metal_stdlib>
      using namespace metal;

      struct VoiceAuraUniforms {
        float2 resolution;
        float centerY;
        float baseRadius;
        float energy;
        float rhythm;
        float seconds;
        float phase;
        float modeTint;
        float compact;
      };

      struct VertexOut {
        float4 position [[position]];
      };

      vertex VertexOut voiceAuraVertex(uint vid [[vertex_id]]) {
        float2 pos[3] = {
          float2(-1.0, -1.0),
          float2( 3.0, -1.0),
          float2(-1.0,  3.0)
        };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        return out;
      }

      inline float2 rotatePoint(float2 point, float angle) {
        float s = sin(angle);
        float c = cos(angle);
        return float2(c * point.x - s * point.y, s * point.x + c * point.y);
      }

      inline float hashNoise(float2 point) {
        float2 cell = floor(point);
        float2 local = fract(point);
        local = local * local * (3.0 - 2.0 * local);
        float a = fract(sin(dot(cell, float2(127.1, 311.7))) * 43758.5453);
        float b = fract(sin(dot(cell + float2(1.0, 0.0), float2(127.1, 311.7))) * 43758.5453);
        float c = fract(sin(dot(cell + float2(0.0, 1.0), float2(127.1, 311.7))) * 43758.5453);
        float d = fract(sin(dot(cell + float2(1.0, 1.0), float2(127.1, 311.7))) * 43758.5453);
        return mix(mix(a, b, local.x), mix(c, d, local.x), local.y);
      }

      inline float cloudNoise(float2 point) {
        float value = hashNoise(point) * 0.56;
        point = rotatePoint(point * 1.98, 0.52) + float2(11.3, 4.7);
        value += hashNoise(point) * 0.28;
        point = rotatePoint(point * 2.04, -0.37) + float2(7.1, 13.9);
        value += hashNoise(point) * 0.16;
        return value;
      }

      fragment half4 voiceAuraFragment(
          VertexOut in [[stage_in]],
          constant VoiceAuraUniforms &u [[buffer(0)]]
      ) {
        float2 pixel = in.position.xy;
        float2 safeRes = max(u.resolution, float2(1.0, 1.0));
        float shortSide = min(safeRes.x, safeRes.y);
        float2 center = float2(safeRes.x * 0.5, u.centerY);
        float2 point = (pixel - center) / shortSide;
        float safeBaseRadius = max(u.baseRadius, 0.05);
        float2 bodyPoint = point / safeBaseRadius;

        float t = u.phase * 0.65;
        float slowT = u.seconds * 0.24;

        float voiceDrive = smoothstep(0.03, 0.68, u.energy);
        float activity = clamp(voiceDrive * 0.85 + u.rhythm * 0.55, 0.0, 1.0);

        // Gentle organic breathing & voice expansion
        float breathe = 1.0 + 0.028 * sin(slowT * 1.45) + activity * 0.13 + u.rhythm * 0.032;
        bodyPoint /= breathe;

        // Subtle organic squash/drift so the silhouette stays fluid rather than rigid
        float stretch = 1.0 + 0.024 * sin(t * 0.52) + activity * 0.038;
        float2 p = rotatePoint(bodyPoint, slowT * 0.14) / float2(stretch, 2.0 - stretch);
        float angle = atan2(p.y, p.x);

        // Soft organic edge perturbation — undulating cloud boundary, zero rigid circle
        float edgeNoiseA = cloudNoise(p * 1.35 + float2(slowT * 0.42, -slowT * 0.31));
        float edgeNoiseB = cloudNoise(rotatePoint(p * 2.05, 0.9) + float2(-slowT * 0.28, slowT * 0.36));
        float waveWarp =
            sin(angle * 2.0 + t * 0.55) * (0.035 + activity * 0.045) +
            sin(angle * 3.0 - t * 0.41 + 1.2) * (0.024 + activity * 0.038);
        float organicEdge = (edgeNoiseA - 0.5) * (0.20 + activity * 0.14)
                          + (edgeNoiseB - 0.5) * (0.11 + activity * 0.09)
                          + waveWarp;

        float rawR = length(p);
        float softR = rawR + organicEdge;

        // Three concentric soft-feathered masks — ZERO hard border cutoff anywhere
        float coreBody = 1.0 - smoothstep(0.32, 1.06, softR);
        float edgeMist = 1.0 - smoothstep(0.55, 1.42, rawR + organicEdge * 1.45);
        float outerVeil = exp(-rawR * rawR * (0.72 - activity * 0.16));

        // Domain-warped interior liquid silk flow
        float2 warpA = float2(
            cloudNoise(p * 1.55 + float2(slowT * 0.35, -slowT * 0.24)),
            cloudNoise(p * 1.55 + float2(-slowT * 0.27, slowT * 0.33) + 5.2)
        );
        float2 flowed = p * 1.18 + (warpA - 0.5) * (0.88 + activity * 0.48);
        float silkA = cloudNoise(flowed * 1.45 + float2(t * 0.28, -t * 0.22));
        float silkB = cloudNoise(rotatePoint(flowed * 1.95, 1.15) + float2(-t * 0.24, t * 0.31));
        float silkRibbon = smoothstep(0.26, 0.84, silkA * 0.62 + silkB * 0.52);
        float pearlHighlight = smoothstep(0.46, 0.92, silkB) * (1.0 - smoothstep(0.0, 0.92, rawR));

        // Mode-adaptive restrained palette (Apple / ChatGPT atmospheric cerulean-indigo-pearl)
        float speakingMix = 1.0 - smoothstep(0.0, 0.65, abs(u.modeTint - 1.0));
        float toolMix = 1.0 - smoothstep(0.0, 0.65, abs(u.modeTint - 2.0));
        float mutedMix = 1.0 - smoothstep(0.0, 0.65, abs(u.modeTint - 3.0));

        float3 deepBase = float3(0.09, 0.24, 0.64);
        deepBase = mix(deepBase, float3(0.18, 0.26, 0.78), speakingMix);
        deepBase = mix(deepBase, float3(0.07, 0.36, 0.56), toolMix);

        float3 midSilk = float3(0.24, 0.62, 0.98);
        midSilk = mix(midSilk, float3(0.44, 0.64, 1.00), speakingMix);
        midSilk = mix(midSilk, float3(0.20, 0.78, 0.84), toolMix);

        float3 brightHeart = float3(0.86, 0.95, 1.00);
        brightHeart = mix(brightHeart, float3(0.95, 0.93, 1.00), speakingMix);
        brightHeart = mix(brightHeart, float3(0.84, 0.99, 0.96), toolMix);

        float3 edgeTint = mix(
            float3(0.14, 0.38, 0.86),
            float3(0.32, 0.28, 0.78),
            0.5 + 0.5 * sin(angle * 1.5 + slowT * 0.9)
        );
        edgeTint = mix(edgeTint, float3(0.12, 0.58, 0.68), toolMix);

        // Compose soft volumetric orb without any stroked edge or rim
        float3 orbColor = mix(deepBase, midSilk, silkRibbon);
        orbColor = mix(orbColor, brightHeart, pearlHighlight * (0.58 + activity * 0.26));

        // Subtle directional soft depth inside the cloud
        float topLift = clamp(0.55 - p.y * 0.35, 0.25, 1.0);
        orbColor *= (0.76 + 0.34 * topLift) * (0.92 + activity * 0.24);

        // Muted state softens saturation into calm silver-slate vapor
        if (mutedMix > 0.01) {
          float luma = dot(orbColor, float3(0.299, 0.587, 0.114));
          float3 quietMist = float3(luma * 0.46, luma * 0.50, luma * 0.58);
          orbColor = mix(orbColor, quietMist, mutedMix * 0.78);
          edgeTint = mix(edgeTint, float3(0.24, 0.28, 0.36), mutedMix * 0.78);
        }

        // Soft moving edge shadow/mist feather (no crisp line anywhere)
        float3 featheredOrb = orbColor * coreBody;
        float mistBand = clamp(edgeMist - coreBody * 0.65, 0.0, 1.0);
        featheredOrb += edgeTint * mistBand * (0.36 + activity * 0.24) * (0.65 + 0.35 * edgeNoiseA);
        featheredOrb += edgeTint * outerVeil * (0.09 + activity * 0.08);

        // Gentle filmic shoulder so bright silk heart never clips harshly
        featheredOrb = featheredOrb / (1.0 + featheredOrb * 0.22);

        if (u.compact > 0.5) {
          float badgeFade = 1.0 - smoothstep(0.32, 0.495, length((pixel - safeRes * 0.5) / shortSide));
          float alpha = clamp(max(coreBody, edgeMist * 0.72) * badgeFade, 0.0, 0.96);
          float3 premul = clamp(featheredOrb, 0.0, 1.0) * badgeFade;
          return half4(half3(premul), half(alpha));
        }

        // Clean deep obsidian canvas with ultra-subtle ambient falloff
        float3 background = float3(0.016, 0.018, 0.026);
        float ambientBloom = exp(-rawR * rawR * 0.24) * (0.055 + activity * 0.035);
        background += edgeTint * ambientBloom;

        float3 finalColor = clamp(background + featheredOrb, 0.0, 1.0);
        return half4(half3(finalColor), 1.0);
      }
      """
  }
}

// MARK: - Software Canvas Fallback (Previews / Headless)

private final class FallbackAuraClockBox {
  var state = VoiceAuraFrameState()
}

private struct FallbackVoiceAuraCanvas: View {
  let mode: VoiceAuraMode
  let levelProvider: () -> Float
  let centerYFraction: CGFloat
  let compact: Bool

  @State private var clock = FallbackAuraClockBox()

  var body: some View {
    TimelineView(.animation) { timeline in
      let snapshot = clock.state.step(
        timestamp: timeline.date.timeIntervalSinceReferenceDate,
        rawLevel: levelProvider(),
        mode: mode
      )
      Canvas { context, size in
        if !compact {
          context.fill(
            Path(CGRect(origin: .zero, size: size)),
            with: .color(Color(red: 0.016, green: 0.018, blue: 0.026))
          )
        }
        let cx = size.width * 0.5
        let cy = compact ? size.height * 0.5 : size.height * centerYFraction
        let shortSide = min(size.width, size.height)
        let baseRadius = compact ? shortSide * 0.40 : min(size.width * 0.27, size.height * 0.155)
        let scale = CGFloat(1.0 + snapshot.energy * 0.14)
        let center = CGPoint(x: cx, y: cy)
        let driftX = CGFloat(cos(snapshot.phase * 0.45)) * baseRadius * 0.16
        let driftY = CGFloat(sin(snapshot.phase * 0.37)) * baseRadius * 0.14

        // Soft diffused outer veil — zero stroked rings
        let outerRect = CGRect(
          x: cx - baseRadius * 1.55 * scale,
          y: cy - baseRadius * 1.55 * scale,
          width: baseRadius * 3.1 * scale,
          height: baseRadius * 3.1 * scale
        )
        context.fill(
          Path(ellipseIn: outerRect),
          with: .radialGradient(
            Gradient(colors: [
              Color(red: 0.24, green: 0.56, blue: 0.98).opacity(0.42),
              Color(red: 0.14, green: 0.30, blue: 0.78).opacity(0.16),
              Color.clear,
            ]),
            center: center,
            startRadius: 0,
            endRadius: baseRadius * 1.55 * scale
          )
        )

        // Luminous drifting silk heart
        let innerCenter = CGPoint(x: cx + driftX, y: cy + driftY)
        let innerRect = CGRect(
          x: innerCenter.x - baseRadius * 0.95 * scale,
          y: innerCenter.y - baseRadius * 0.95 * scale,
          width: baseRadius * 1.9 * scale,
          height: baseRadius * 1.9 * scale
        )
        context.fill(
          Path(ellipseIn: innerRect),
          with: .radialGradient(
            Gradient(colors: [
              Color(red: 0.86, green: 0.95, blue: 1.0).opacity(0.85),
              Color(red: 0.26, green: 0.64, blue: 0.98).opacity(0.45),
              Color.clear,
            ]),
            center: innerCenter,
            startRadius: 0,
            endRadius: baseRadius * 0.95 * scale
          )
        )
      }
    }
  }
}
