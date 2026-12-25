//
//  AgentGlass.swift
//  iPhoneUse
//
//  The glass renderer is adapted from JuanQuenga/skydive-ios (Apache-2.0,
//  see Licenses/skydive-ios-LICENSE.txt and THIRD_PARTY_NOTICES.md).
//  The orb geometry and texture are original to iPhone Use; no Skydive
//  mark geometry, logo, or brand artwork is used.
//

import Foundation
import MetalKit
import SwiftUI
import UIKit
import simd

private enum AgentGlassGeometry {
    typealias Point = SIMD2<Float>
    struct Vertex {
        let position: SIMD4<Float>
        let normal: SIMD4<Float>
    }

    /// A glass lens: rows run from the centre (row 0) out to the rim.
    static func make() -> ([Vertex], [UInt32]) {
        let segments = 96
        let rows = 26
        let contour: [Point] = (0..<segments).map { i in
            let a = 2 * Float.pi * Float(i) / Float(segments)
            return Point(cos(a), sin(a))
        }
        var profile: [Point] = []
        for r in 0...rows {
            let t = Float(r) / Float(rows)
            let angle = t * Float.pi / 2
            profile.append(Point(sin(angle), -0.23 * cos(angle)))
        }
        var vertices: [Vertex] = []
        var indices: [UInt32] = []
        let count = contour.count
        func pos(_ row: Int, _ column: Int) -> SIMD3<Float> {
            let p = contour[(column + count) % count] * profile[row].x
            return SIMD3<Float>(p.x, p.y, profile[row].y)
        }
        for row in profile.indices {
            for j in contour.indices {
                let here = pos(row, j)
                let tangent = pos(row, j + 1) - pos(row, j - 1)
                let slope = pos(min(row + 1, profile.count - 1), j) - pos(max(row - 1, 0), j)
                let normal = row == 0 ? SIMD3<Float>(0, 0, 1) : normalize(cross(slope, tangent))
                vertices.append(Vertex(position: SIMD4(here.x, here.y, here.z, 0),
                                       normal: SIMD4(normal.x, normal.y, normal.z, profile[row].x)))
                if row > 0 {
                    let a = UInt32((row - 1) * count + j)
                    let b = UInt32((row - 1) * count + (j + 1) % count)
                    let c = a + UInt32(count)
                    let d = b + UInt32(count)
                    indices += [a, c, d, a, d, b]
                }
            }
        }
        return (vertices, indices)
    }
}

final class AgentGlass {
    private let pipeline: MTLRenderPipelineState
    private let depth: MTLDepthStencilState
    private let mesh, indices: MTLBuffer
    private let count: Int
    private let texture: MTLTexture
    let queue: MTLCommandQueue

    init(device: MTLDevice, image: CGImage, samples: Int) throws {
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "rotateGlass")
        descriptor.fragmentFunction = library.makeFunction(name: "shadeGlass")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.depthAttachmentPixelFormat = .depth32Float
        descriptor.rasterSampleCount = samples
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let state = MTLDepthStencilDescriptor()
        state.isDepthWriteEnabled = true
        state.depthCompareFunction = .less
        let (v, i) = AgentGlassGeometry.make()
        guard let q = device.makeCommandQueue(),
              let ds = device.makeDepthStencilState(descriptor: state),
              let vb = device.makeBuffer(bytes: v, length: v.count * MemoryLayout<AgentGlassGeometry.Vertex>.stride),
              let ib = device.makeBuffer(bytes: i, length: i.count * MemoryLayout<UInt32>.stride)
        else { throw CocoaError(.coderInvalidValue) }
        queue = q
        depth = ds
        mesh = vb
        indices = ib
        count = i.count
        texture = try MTKTextureLoader(device: device).newTexture(cgImage: image, options: [.SRGB: false])
    }

    func draw(_ encoder: MTLRenderCommandEncoder, time: Float, listening: Float) {
        var settings = SIMD2(time, listening)
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depth)
        encoder.setVertexBuffer(mesh, offset: 0, index: 0)
        encoder.setVertexBytes(&settings, length: 8, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&settings, length: 8, index: 0)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: count, indexType: .uint32,
                                      indexBuffer: indices, indexBufferOffset: 0)
        encoder.endEncoding()
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 point, normal; };
    struct Surface { float4 pos [[position]]; float3 n; float3 p; float2 uv; float raised; float radius; };
    vertex Surface rotateGlass(uint id [[vertex_id]], device const Vertex *mesh [[buffer(0)]],
                               constant float2 &params [[buffer(1)]]) {
        Vertex v = mesh[id];
        float t = params.x;
        float pitch = 0.20*sin(t*0.83+0.3);
        float yaw = 0.30*sin(t*0.67-0.28);
        float3x3 rx(float3(1,0,0),float3(0,cos(pitch),sin(pitch)),float3(0,-sin(pitch),cos(pitch)));
        float3x3 ry(float3(cos(yaw),0,-sin(yaw)),float3(0,1,0),float3(sin(yaw),0,cos(yaw)));
        float3x3 rotation = ry*rx;
        float3 p = rotation*v.point.xyz;
        float zoom = 0.899 + 0.014*sin(t*1.2) + params.y*(0.019+0.014*sin(t*3.1));
        float w = 1.0 - p.z*0.135;
        Surface s;
        s.pos = float4(p.x*zoom,-p.y*zoom+0.034*sin(t*1.2),0.5-0.4*p.z,w);
        s.uv = v.point.xy*0.402 + 0.499;
        float3 normal = v.normal.xyz;
        if (v.point.w < 0.5) {
            float3 dome = normalize(float3(v.point.xy*0.33,1.0));
            normal = normalize(mix(dome,normal,smoothstep(0.64,0.985,v.normal.w)));
        }
        s.n = rotation*normal;
        s.p = p;
        s.raised = v.point.w;
        s.radius = v.normal.w;
        return s;
    }
    float softbox(float3 r,float3 dir,float2 size) {
        float3 u = normalize(cross(float3(0,1,0),dir));
        float3 v = cross(dir,u);
        float2 d = abs(float2(dot(r,u),dot(r,v))) / size;
        return smoothstep(0.25,0.7,dot(r,dir))*(1.0-smoothstep(0.54,1.18,length(d)));
    }
    fragment float4 shadeGlass(Surface s [[stage_in]],texture2d<float> art [[texture(0)]],
                               constant float2 &params [[buffer(0)]]) {
        constexpr sampler sampleArt(filter::linear,address::clamp_to_edge);
        float3 n = normalize(s.n);
        float3 eye = normalize(float3(0,0,7.4)-s.p);
        float3 r = reflect(-eye,n);
        float t = params.x;
        float edge = pow(1.0-saturate(dot(n,eye)),2.1);
        float3 key = normalize(float3(-0.62+0.35*sin(t*0.68),-0.86,0.72));
        float3 fill = normalize(float3(0.97,0.30*cos(t*0.69),0.39));
        float glint = softbox(r,key,float2(0.49,0.115));
        float ribbon = softbox(r,fill,float2(0.105,0.68));
        float diffuse = dot(n,key);
        float3 col = art.sample(sampleArt,s.uv).rgb;
        if (s.raised > 0.5) {
            col = mix(float3(0.015,0.24,0.40),float3(0.014,0.019,0.28),smoothstep(0.33,0.64,s.uv.y));
            col += float3(0.02,0.05,0.095)*diffuse;
            col *= 1.0-0.48*smoothstep(0.95,1.0,s.radius);
            col += float3(0.29,0.72,1.0)*(glint*0.83+ribbon*0.44+edge*0.32);
        } else {
            col *= 0.86+0.14*diffuse;
            col += float3(0.08,0.15,0.19)*pow(saturate(dot(r,key)),5.0);
            col += float3(0.29,0.58,0.8)*ribbon*0.63 + float3(0.88,0.99,1.0)*glint*0.50;
            col = mix(col,float3(0.12,0.41,0.85),edge*0.62);
            col += float3(0.27,0.73,1.0)*edge*0.28;
            col += float3(0.12,0.27,0.34)*pow(saturate(dot(r,normalize(float3(-0.1,0.91,-0.4)))),16.0);
        }
        return float4(saturate(col),1);
    }
    """
}

/// Original abstract texture (not a Skydive asset): soft opal gradient with a
/// white five-bar waveform.
enum AgentGlassArt {
    static func makeImage() -> CGImage? {
        let side = 512
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let colors = [
            UIColor(red: 0.02, green: 0.03, blue: 0.20, alpha: 1).cgColor,
            UIColor(red: 0.03, green: 0.26, blue: 0.68, alpha: 1).cgColor,
            UIColor(red: 0.10, green: 0.72, blue: 0.82, alpha: 1).cgColor,
        ] as CFArray
        if let g = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 0.55, 1]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: 80, y: 40), end: CGPoint(x: 440, y: 470), options: [])
        }
        func glow(_ color: UIColor, _ center: CGPoint, _ radius: CGFloat) {
            let c = [color.cgColor, UIColor.clear.cgColor] as CFArray
            if let g = CGGradient(colorsSpace: cs, colors: c, locations: [0, 1]) {
                ctx.drawRadialGradient(g, startCenter: center, startRadius: 0,
                                       endCenter: center, endRadius: radius, options: [])
            }
        }
        glow(UIColor(red: 0.66, green: 0.46, blue: 1, alpha: 0.75), CGPoint(x: 360, y: 370), 230)
        glow(UIColor(red: 0.35, green: 0.95, blue: 0.95, alpha: 0.55), CGPoint(x: 150, y: 150), 200)
        glow(UIColor(red: 1, green: 1, blue: 1, alpha: 0.35), CGPoint(x: 220, y: 350), 120)
        let heights: [CGFloat] = [58, 118, 176, 118, 58]
        let barWidth: CGFloat = 26
        let gap: CGFloat = 18
        let total = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
        var x = (CGFloat(side) - total) / 2
        for h in heights {
            let rect = CGRect(x: x, y: (CGFloat(side) - h) / 2, width: barWidth, height: h)
            ctx.addPath(UIBezierPath(roundedRect: rect, cornerRadius: barWidth / 2).cgPath)
            ctx.setFillColor(UIColor(white: 1, alpha: 0.82).cgColor)
            ctx.fillPath()
            x += barWidth + gap
        }
        return ctx.makeImage()
    }
}

/// The glass orb used in the hands-free bar and the empty chat. Same animation
/// behaviour as skydive-ios's view: spin/zoom while active, frozen for Reduce
/// Motion or when the scene is inactive, and a SwiftUI fallback if Metal fails.
struct AgentGlassBloom: View {
    let size: CGFloat
    let listening: Bool
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var fallback = false

    var body: some View {
        Group {
            if fallback {
                FallbackGlassOrb(size: size)
            } else {
                AgentGlassView(animated: visible && phase == .active && !reduceMotion,
                               listening: listening, fallback: $fallback)
                    .frame(width: size * 1.13, height: size * 1.13)
            }
        }
        .shadow(color: Color(red: 0.09, green: 0.29, blue: 0.68).opacity(0.18), radius: 15, y: 12)
        .frame(width: size, height: size * 1.2)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct AgentGlassView: UIViewRepresentable {
    let animated: Bool
    let listening: Bool
    @Binding var fallback: Bool

    func makeCoordinator() -> Driver { Driver() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.isOpaque = false
        view.backgroundColor = .clear
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.preferredFramesPerSecond = 30
        view.isPaused = true
        guard let device = view.device, let image = AgentGlassArt.makeImage() else {
            Task { @MainActor in fallback = true }
            return view
        }
        view.sampleCount = device.supportsTextureSampleCount(4) ? 4 : 1
        let driver = context.coordinator
        view.delegate = driver
        driver.setup = Task {
            do {
                let glass = try AgentGlass(device: device, image: image, samples: view.sampleCount)
                guard !Task.isCancelled else { return }
                driver.glass = glass
                view.isPaused = !driver.animated
                view.draw()
            } catch {
                if !Task.isCancelled { fallback = true }
            }
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        let driver = context.coordinator
        driver.animated = animated
        driver.listening = listening
        view.isPaused = !animated || driver.glass == nil
        if view.isPaused, driver.glass != nil { view.setNeedsDisplay() }
    }

    static func dismantleUIView(_ view: MTKView, coordinator: Driver) {
        view.isPaused = true
        view.delegate = nil
        coordinator.setup?.cancel()
        coordinator.glass = nil
    }

    @MainActor final class Driver: NSObject, MTKViewDelegate {
        var animated = false
        var listening = false
        var glass: AgentGlass?
        var setup: Task<Void, Never>?
        private var last: CFTimeInterval?
        private var time: Float = 0
        private var strength: Float = 0

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            if view.isPaused, glass != nil { view.draw() }
        }

        func draw(in view: MTKView) {
            guard let glass, let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable, let buffer = glass.queue.makeCommandBuffer(),
                  let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            let now = CACurrentMediaTime()
            let dt = Float(min(0.05, now - (last ?? now)))
            last = now
            if animated {
                strength += ((listening ? 1 : 0) - strength) * dt * 4
                time += dt * (1 + strength * 0.32)
            }
            glass.draw(encoder, time: time, listening: strength)
            buffer.present(drawable)
            buffer.commit()
        }
    }
}

private struct FallbackGlassOrb: View {
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(RadialGradient(colors: [
                Color(red: 0.62, green: 0.95, blue: 1),
                Color(red: 0.18, green: 0.45, blue: 1),
                Color(red: 0.05, green: 0.08, blue: 0.45),
            ], center: .topLeading, startRadius: 0, endRadius: size))
            .overlay(Circle().stroke(.white.opacity(0.45), lineWidth: max(1, size * 0.015)))
            .overlay(
                Image(systemName: "waveform")
                    .font(.system(size: size * 0.34, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
            )
            .frame(width: size, height: size)
    }
}

// MARK: - Mobile Dive voice interface bridges (Apache-2.0 / MIT notices in Licenses/)

/// Mobile Dive's VoiceOrb driven by our on-device microphone meter.
struct LiveVoiceOrb: View {
    @ObservedObject var meter: LevelMeter
    var live = true

    var body: some View {
        VoiceOrb(level: Double(meter.levels.last ?? 0), live: live, paused: false)
    }
}

/// Mobile Dive's bottom voice wash driven by our microphone meter.
struct LiveVoiceEdge: View {
    @ObservedObject var meter: LevelMeter

    var body: some View {
        VoiceEdge(level: Double(meter.levels.last ?? 0), paused: false)
    }
}
