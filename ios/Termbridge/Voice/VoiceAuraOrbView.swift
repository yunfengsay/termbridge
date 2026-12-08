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
    view.backgroundColor = compact ? .clear : UIColor(red: 0.012, green: 0.020, blue: 0.039, alpha: 1)
    view.clearColor = compact
      ? MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
      : MTLClearColor(red: 0.004, green: 0.007, blue: 0.013, alpha: 1)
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
        ? shortSide * 0.36
        : min(width * 0.255, height * 0.145)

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

    /// Volumetric 7-lobe Siri-style GPU fragment shader ported from Android `VoiceAuraRenderer`.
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
        float value = hashNoise(point) * 0.64;
        point = rotatePoint(point * 2.03, 0.47) + 11.7;
        value += hashNoise(point) * 0.25;
        point = rotatePoint(point * 2.07, -0.31) + 7.3;
        return value + hashNoise(point) * 0.11;
      }

      inline float2 layerSpace(float2 point, float rotation, float squash, float shear) {
        float2 local = rotatePoint(point, -rotation);
        local.x += local.y * shear;
        local.y /= max(squash, 0.28);
        return local;
      }

      inline float auraLobe(
          float2 point,
          float2 center,
          float2 scale,
          float cut,
          float curve,
          float feather
      ) {
        float2 local = (point - center) / scale;
        float outer = 1.0 - smoothstep(1.0 - feather, 1.0 + feather, length(local));
        float boundary = local.x + curve * local.y * local.y - cut;
        float clipped = smoothstep(-feather * 1.8, feather * 1.8, boundary);
        return outer * clipped;
      }

      inline float auraCapsule(float2 point, float halfLength, float radius, float feather) {
        float2 nearest = float2(clamp(point.x, -halfLength, halfLength), 0.0);
        float dist = length(point - nearest) - radius;
        return 1.0 - smoothstep(-feather, feather, dist);
      }

      inline float3 screenLayer(float3 base, float3 tint, float amount) {
        float3 layer = clamp(tint * amount, 0.0, 1.0);
        return 1.0 - (1.0 - base) * (1.0 - layer);
      }

      fragment half4 voiceAuraFragment(
          VertexOut in [[stage_in]],
          constant VoiceAuraUniforms &u [[buffer(0)]]
      ) {
        float2 pixel = in.position.xy;
        float2 safeRes = max(u.resolution, float2(1.0, 1.0));
        float shortSide = min(safeRes.x, safeRes.y);
        float2 uv = pixel / safeRes;
        float aspect = safeRes.x / safeRes.y;
        float2 screenPoint = (uv - float2(0.5, 0.48)) * float2(aspect, 1.0);

        float3 background = float3(0.0);
        if (u.compact < 0.5) {
          float cloudTime = u.seconds * 0.055;
          float2 cloudPoint = (uv - 0.5) * float2(aspect, 1.0) * 1.08;
          float cloudWarp = cloudNoise(
              cloudPoint * 1.02 + float2(cloudTime * 0.31, -cloudTime * 0.19)
          );
          float cloudA = cloudNoise(
              cloudPoint * 1.26 + float2(cloudWarp * 0.68, -cloudWarp * 0.41) +
                  float2(-cloudTime * 0.17, cloudTime * 0.23)
          );
          float cloudB = cloudNoise(
              rotatePoint(cloudPoint * 1.10, 1.03) +
                  float2(cloudTime * 0.19, cloudTime * 0.14)
          );
          cloudA = smoothstep(0.24, 0.88, cloudA + cloudWarp * 0.21);
          cloudB = smoothstep(0.27, 0.86, cloudB);
          float vignette = 1.0 - smoothstep(0.26, 0.94, length(screenPoint));
          background = float3(0.004, 0.007, 0.013);
          background += float3(0.009, 0.040, 0.070) * cloudA;
          background += float3(0.064, 0.012, 0.036) * cloudB;
          background += float3(0.024, 0.008, 0.030) * cloudA * cloudB;
          background *= 0.66 + 0.34 * vignette;
        }

        float2 center = float2(safeRes.x * 0.5, u.centerY);
        float2 point = (pixel - center) / shortSide;
        float safeBaseRadius = max(u.baseRadius, 0.05);
        float2 bodyPoint = point / safeBaseRadius;
        float t = u.phase;

        float voiceDrive = smoothstep(0.04, 0.66, u.energy);
        float activity = clamp(voiceDrive * 0.88 + u.rhythm * 0.64, 0.0, 1.0);

        float voiceScale = 1.0 + activity * 0.125 + u.rhythm * 0.034;
        bodyPoint /= voiceScale;
        float stretch = 1.0 + 0.018 * sin(t * 0.42) + activity * 0.036;
        bodyPoint /= float2(stretch, 2.0 - stretch);
        float angle = atan2(bodyPoint.y, bodyPoint.x);
        float boundary = 1.0 +
            sin(angle * 3.0 + t * 0.31) * (0.007 + activity * 0.032) +
            sin(angle * 5.0 - t * 0.22 + 1.4) * (0.005 + activity * 0.021) +
            sin(angle * 8.0 + t * 0.47 - 0.8) * activity * u.rhythm * 0.014;
        float radius = length(bodyPoint) / boundary;
        float inside = 1.0 - smoothstep(0.985, 1.014, radius);
        float depth = sqrt(max(0.0, 1.0 - min(radius * radius, 1.0)));

        float lens = 1.0 - 0.105 * max(1.0 - radius * radius, 0.0);
        float2 fieldPoint = bodyPoint * lens;
        float voiceWarp = activity * (0.016 + u.rhythm * 0.026);
        fieldPoint += float2(
            sin(fieldPoint.y * 4.7 + t * 0.83),
            sin(fieldPoint.x * 4.1 - t * 0.71 + 1.2)
        ) * voiceWarp;
        float spread = 1.0 + activity * 0.16;
        fieldPoint /= spread;

        float2 blueRightPoint = layerSpace(
            fieldPoint,
            0.46 + t * 0.29,
            0.70 + 0.08 * sin(t * 0.21),
            -0.17 + 0.08 * sin(t * 0.17)
        );
        float blueRight = auraLobe(
            blueRightPoint, float2(-0.10, 0.00), float2(1.04, 1.00), -0.03, 0.12, 0.050
        ) * inside;

        float2 blueMiddlePoint = layerSpace(
            fieldPoint,
            -0.98 - t * 0.23,
            0.47 + 0.08 * cos(t * 0.18),
            0.24
        );
        float blueMiddle = auraLobe(
            blueMiddlePoint, float2(-0.22, 0.02), float2(0.98, 0.82), 0.05, -0.20, 0.052
        ) * inside;

        float2 pinkTopPoint = layerSpace(
            fieldPoint,
            1.56 + t * 0.20,
            0.58 + 0.07 * sin(t * 0.25 + 1.2),
            -0.12
        );
        float pinkTop = auraLobe(
            pinkTopPoint, float2(-0.27, -0.03), float2(0.91, 0.78), 0.31, 0.23, 0.054
        ) * inside;

        float2 pinkLeftPoint = layerSpace(
            fieldPoint,
            -0.42 + t * 0.17,
            0.78 + 0.06 * cos(t * 0.16),
            0.20
        );
        float pinkLeft = auraLobe(
            pinkLeftPoint, float2(-0.08, 0.02), float2(1.05, 0.90), -0.14, 0.34, 0.050
        ) * inside;

        float2 greenLeftPoint = layerSpace(
            fieldPoint,
            0.92 - t * 0.19,
            0.67 + 0.09 * sin(t * 0.14 + 2.1),
            -0.26
        );
        float greenLeft = auraLobe(
            greenLeftPoint, float2(-0.10, -0.02), float2(1.03, 0.86), -0.08, -0.31, 0.055
        ) * inside;

        float2 greenRightPoint = layerSpace(
            fieldPoint,
            -0.10 + t * 0.13 + u.seconds * 0.17,
            0.58 + 0.08 * sin(t * 0.20),
            0.15
        );
        float greenRight = auraCapsule(
            greenRightPoint - float2(0.05 + 0.07 * sin(u.seconds * 0.23), 0.05 * cos(u.seconds * 0.19)),
            0.52,
            0.16 + activity * 0.055,
            0.085
        ) * inside;

        float2 bottomPinkPoint = layerSpace(
            fieldPoint,
            2.34 - t * 0.14,
            0.52 + 0.06 * cos(t * 0.19),
            -0.18
        );
        float bottomPink = auraLobe(
            bottomPinkPoint, float2(-0.30, 0.03), float2(0.90, 0.78), 0.34, -0.15, 0.058
        ) * inside;

        float layerShade = 0.56 + depth * 0.38;
        float pulse = 0.94 + activity * 0.46;

        float speakingMix = 1.0 - smoothstep(0.0, 0.6, abs(u.modeTint - 1.0));
        float toolMix = 1.0 - smoothstep(0.0, 0.6, abs(u.modeTint - 2.0));
        float mutedMix = 1.0 - smoothstep(0.0, 0.6, abs(u.modeTint - 3.0));

        float3 cBlue1 = mix(float3(0.050, 0.42, 0.96), float3(0.10, 0.54, 1.00), speakingMix);
        float3 cBlue2 = mix(float3(0.13, 0.64, 1.00), float3(0.32, 0.46, 1.00), toolMix);
        float3 cPink1 = mix(float3(0.98, 0.13, 0.34), float3(1.00, 0.26, 0.48), speakingMix);
        float3 cPink2 = mix(float3(0.80, 0.15, 0.76), float3(0.58, 0.26, 0.98), toolMix);
        float3 cGreen1 = mix(float3(0.13, 0.88, 0.72), float3(0.20, 0.94, 0.86), toolMix);
        float3 cGreen2 = float3(0.30, 0.96, 0.88);
        float3 cPink3 = float3(0.94, 0.20, 0.52);

        float3 field = float3(0.0);
        field = screenLayer(field, cBlue1, blueRight * 0.66 * layerShade * pulse);
        field = screenLayer(field, cBlue2, blueMiddle * 0.60 * layerShade * pulse);
        field = screenLayer(field, cPink1, pinkTop * 0.63 * layerShade * pulse);
        field = screenLayer(field, cPink2, pinkLeft * 0.58 * layerShade * pulse);
        field = screenLayer(field, cGreen1, greenLeft * 0.48 * layerShade * pulse);
        field = screenLayer(field, cGreen2, greenRight * 0.50 * layerShade * pulse);
        field = screenLayer(field, cPink3, bottomPink * 0.42 * layerShade * pulse);

        float overlap =
            blueRight * pinkLeft +
            blueMiddle * pinkTop +
            greenRight * max(blueRight, pinkLeft) +
            greenLeft * bottomPink;
        float hot = smoothstep(0.50, 1.70, overlap) * exp(-dot(fieldPoint * 1.22, fieldPoint * 1.22));
        field = screenLayer(field, float3(1.0, 0.95, 0.90), hot * (0.32 + activity * 0.36));

        if (mutedMix > 0.01) {
          float luma = dot(field, float3(0.299, 0.587, 0.114));
          float3 coolDim = float3(luma * 0.42, luma * 0.50, luma * 0.64);
          field = mix(field, coolDim, mutedMix * 0.72);
        }

        float fieldEnergy = max(field.r, max(field.g, field.b));
        float rNorm = clamp(radius / 0.91, 0.0, 2.0);
        float rPow5 = rNorm * rNorm * rNorm * rNorm * rNorm;
        float volume = exp(-rPow5) * inside;
        float3 light = field;
        light += field * fieldEnergy * (0.14 + activity * 0.16);
        light += float3(0.022, 0.044, 0.086) * volume;

        float sideArc = smoothstep(0.30, 0.91, abs(bodyPoint.x) / max(radius, 0.001));
        float rimWidth = mix(0.012, 0.032, sideArc);
        float rimDist = (radius - 0.992) / rimWidth;
        float rim = exp(-(rimDist * rimDist));
        float3 rimTint = mix(
            float3(0.58, 0.16, 0.48),
            float3(0.12, 0.52, 0.84),
            smoothstep(-0.82, 0.82, bodyPoint.x)
        );
        light += rimTint * rim * (0.028 + sideArc * 0.10 + fieldEnergy * 0.058);
        float fresnel = pow(max(0.0, 1.0 - depth), 3.1) * inside;
        light += float3(0.10, 0.19, 0.32) * fresnel * 0.056;

        light = light / (1.0 + light * 0.28);

        float nearD = (radius - 1.0) / 0.17;
        float farD = (radius - 1.0) / 0.36;
        float nearGlow = exp(-(nearD * nearD));
        float farGlow = exp(-(farD * farD));
        float3 glow = mix(float3(0.16, 0.050, 0.14), float3(0.030, 0.12, 0.22), uv.x);
        glow *= nearGlow * (0.022 + fieldEnergy * 0.058 + activity * 0.028 + speakingMix * 0.018)
            + farGlow * (0.008 + activity * 0.010);

        if (u.compact < 0.5 && mutedMix < 0.5) {
          float ringWave =
              sin(angle * 3.0 + t * 1.8) * 0.52 +
              sin(angle * 6.0 - t * 1.25 + 1.5) * 0.30 +
              sin(angle * 10.0 + t * 0.72 - 0.6) * 0.18;
          float targetR = 1.08 + activity * 0.12 + ringWave * (0.014 + activity * 0.085);
          float ringDist = (radius - targetR) / (0.010 + activity * 0.008);
          float ringGlow = exp(-(ringDist * ringDist));
          float3 ringColor = mix(
              float3(0.25, 0.84, 1.0),
              float3(0.95, 0.28, 0.76),
              0.5 + 0.5 * sin(angle + t * 0.7)
          );
          glow += ringColor * ringGlow * (0.05 + activity * 0.26);
        }

        if (u.compact > 0.5) {
          float edge = 1.0 - smoothstep(0.40, 0.495, length((pixel - safeRes * 0.5) / shortSide));
          float glass = 0.10 * exp(-radius * radius * 0.42);
          float3 radiance = clamp(light + glow, 0.0, 1.0);
          float opacity = clamp(max(max(radiance.r, radiance.g), radiance.b) + glass, 0.0, 0.94);
          float3 premultiplied = min(radiance + float3(0.40, 0.46, 0.54) * glass, float3(opacity));
          return half4(half3(premultiplied * edge), half(opacity * edge));
        }

        float3 finalColor = clamp(background + glow + light, 0.0, 1.0);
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
            with: .color(Color(red: 0.012, green: 0.020, blue: 0.039))
          )
        }
        let cx = size.width * 0.5
        let cy = compact ? size.height * 0.5 : size.height * centerYFraction
        let shortSide = min(size.width, size.height)
        let baseRadius = compact ? shortSide * 0.36 : min(size.width * 0.24, size.height * 0.14)
        let colors: [Color] = [
          Color(red: 0.25, green: 0.86, blue: 1.0),
          Color(red: 0.26, green: 0.49, blue: 1.0),
          Color(red: 0.54, green: 0.31, blue: 1.0),
          Color(red: 0.97, green: 0.29, blue: 0.84),
          Color(red: 0.29, green: 0.92, blue: 0.70),
          Color(red: 0.25, green: 0.86, blue: 1.0),
        ]
        for ringIndex in 0..<5 {
          let progress = CGFloat(ringIndex) / 4.0
          let ringRadius = baseRadius * (0.72 + progress * 0.42)
          var path = Path()
          for sample in 0...96 {
            let angle = Float.pi * 2.0 * Float(sample) / 96.0
            let deformation = VoiceRingDynamics.radialOffset(
              angle: angle,
              ringIndex: ringIndex,
              seconds: snapshot.phase,
              energy: snapshot.energy
            )
            let r = ringRadius * CGFloat(1.0 + deformation)
            let pt = CGPoint(x: cx + CGFloat(cos(angle)) * r, y: cy + CGFloat(sin(angle)) * r)
            if sample == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
          }
          path.closeSubpath()
          let shading = GraphicsContext.Shading.conicGradient(
            Gradient(colors: colors),
            center: CGPoint(x: cx, y: cy),
            angle: .degrees(Double(snapshot.phase * 28.0 + Float(ringIndex) * 32.0))
          )
          context.opacity = 0.28 + Double(snapshot.energy) * 0.45
          context.stroke(path, with: shading, style: StrokeStyle(lineWidth: 2.5 + CGFloat(snapshot.energy) * 3.0))
        }
      }
    }
  }
}
