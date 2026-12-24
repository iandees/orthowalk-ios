import Foundation
import Metal
import simd

/// Camera pixels on the GPU: either ARKit's two YCbCr planes, or one RGBA texture for a saved photo.
struct CameraImage {
    var luma: MTLTexture
    var chroma: MTLTexture?
    /// Whatever must outlive the GPU's use of the textures.
    var keepAlive: [AnyObject] = []
}

/// The mosaic: ground tiles held as GPU textures. Alpha stores view quality, and a depth buffer
/// holding (1 - quality) makes the GPU keep the best-ever view of every pixel. Not thread safe.
final class Mosaic {
    private final class Tile {
        let color: MTLTexture, depth: MTLTexture
        var dirty = false
        init(_ color: MTLTexture, _ depth: MTLTexture) { self.color = color; self.depth = depth }
    }

    private struct CaptureUniforms {
        var rotation: simd_float3x3
        var position: SIMD3<Float>
        var plane: SIMD3<Float>
        var k: SIMD4<Float>
        var size: SIMD2<Float>
        var minCos: Float
    }

    private struct ViewUniforms {
        var matrix: simd_float4x4
        var plane: SIMD3<Float>
        var tint: UInt32
    }

    static let maxTiles = 128 // about 240 MB
    private static let cell: Float = 0.1

    let queue: MTLCommandQueue
    private let device: MTLDevice
    private let live: MTLRenderPipelineState, photo: MTLRenderPipelineState
    private let restore: MTLRenderPipelineState, view: MTLRenderPipelineState
    private let keepBest: MTLDepthStencilState
    private var tiles: [TileKey: Tile] = [:]
    private var cells = Set<SIMD2<Int32>>()
    private var last: MTLCommandBuffer?

    var coveredSquareMeters: Float { Float(cells.count) * Self.cell * Self.cell }

    init(queue: MTLCommandQueue) throws {
        self.queue = queue
        device = queue.device
        let library = try device.makeLibrary(source: Self.shaders, options: nil)
        func capture(isLive: Bool) throws -> MTLRenderPipelineState {
            let constants = MTLFunctionConstantValues()
            var isLive = isLive
            constants.setConstantValue(&isLive, type: .bool, index: 0)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "captureVertex")
            d.fragmentFunction = try library.makeFunction(name: "captureFragment", constantValues: constants)
            d.colorAttachments[0].pixelFormat = .rgba8Unorm
            d.depthAttachmentPixelFormat = .depth16Unorm
            return try queue.device.makeRenderPipelineState(descriptor: d)
        }
        live = try capture(isLive: true)
        photo = try capture(isLive: false)
        let r = MTLRenderPipelineDescriptor()
        r.vertexFunction = library.makeFunction(name: "restoreVertex")
        r.fragmentFunction = library.makeFunction(name: "restoreFragment")
        r.depthAttachmentPixelFormat = .depth16Unorm
        restore = try device.makeRenderPipelineState(descriptor: r)
        view = try device.makeRenderPipelineState(descriptor: .screen(library, "viewVertex", "viewFragment"))
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = .less
        depth.isDepthWriteEnabled = true
        guard let state = device.makeDepthStencilState(descriptor: depth) else { throw Failure("Out of graphics memory") }
        keepBest = state
    }

    func add(_ shot: Shot, _ mesh: SurfaceMesh, _ image: CameraImage, _ store: CaptureStore) throws {
        var touched = Set<TileKey>()
        var lastCell: SIMD2<Int32>?, lastKey: TileKey?
        for (i, p) in mesh.vertices.enumerated() where mesh.used[i] {
            let cell = SIMD2(Int32((p.x / Self.cell).rounded(.down)), Int32((p.z / Self.cell).rounded(.down)))
            if cell != lastCell { cells.insert(cell); lastCell = cell }
            let key = TileKey(i: TileKey.index(p.x), j: TileKey.index(p.z))
            if key != lastKey { touched.insert(key); lastKey = key }
        }
        if touched.isEmpty { return }
        let targets = try touched.map { ($0, try tiles[$0] ?? load($0, store)) }

        guard let commands = queue.makeCommandBuffer(),
              let vertices = device.makeBuffer(bytes: mesh.vertices, length: mesh.vertices.count * MemoryLayout<SIMD3<Float>>.stride),
              let indices = device.makeBuffer(bytes: mesh.indices, length: mesh.indices.count * 4)
        else { throw Failure("Out of graphics memory") }
        var u = CaptureUniforms(
            rotation: shot.rotation, position: shot.position, plane: SIMD3(shot.ground.a, shot.ground.b, shot.ground.c),
            k: SIMD4(shot.fx, shot.fy, shot.cx, shot.cy), size: SIMD2(shot.width, shot.height), minCos: Shot.minCos
        )
        for (key, tile) in targets {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = tile.color
            pass.colorAttachments[0].loadAction = .load
            pass.colorAttachments[0].storeAction = .store
            pass.depthAttachment.texture = tile.depth
            pass.depthAttachment.loadAction = .load
            pass.depthAttachment.storeAction = .store
            guard let e = commands.makeRenderCommandEncoder(descriptor: pass) else { throw Failure("Out of graphics memory") }
            e.setRenderPipelineState(image.chroma == nil ? photo : live)
            e.setDepthStencilState(keepBest)
            e.setVertexBuffer(vertices, offset: 0, index: 0)
            e.setVertexBytes(&u, length: MemoryLayout<CaptureUniforms>.stride, index: 1)
            var at = Self.origin(key)
            e.setVertexBytes(&at, length: MemoryLayout<SIMD3<Float>>.stride, index: 2)
            e.setFragmentBytes(&u, length: MemoryLayout<CaptureUniforms>.stride, index: 1)
            e.setFragmentTexture(image.luma, index: 0)
            if let chroma = image.chroma { e.setFragmentTexture(chroma, index: 1) }
            e.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indices.count, indexType: .uint32, indexBuffer: indices, indexBufferOffset: 0)
            e.endEncoding()
            tile.dirty = true
        }
        if let blit = commands.makeBlitCommandEncoder() {
            for (_, tile) in targets { blit.generateMipmaps(for: tile.color) }
            blit.endEncoding()
        }
        commands.addCompletedHandler { _ in withExtendedLifetime(image) {} }
        commands.commit()
        last = commands
        try evict(around: shot.position, keep: touched, store)
    }

    /// Draws all resident tiles on the ground; `tint` shows quality (orange to green) instead of pixels.
    func draw(_ e: MTLRenderCommandEncoder, _ matrix: simd_float4x4, ground: Plane, tint: Bool) {
        if tiles.isEmpty { return }
        e.setRenderPipelineState(view)
        var u = ViewUniforms(matrix: matrix, plane: SIMD3(ground.a, ground.b, ground.c), tint: tint ? 1 : 0)
        e.setVertexBytes(&u, length: MemoryLayout<ViewUniforms>.stride, index: 1)
        e.setFragmentBytes(&u, length: MemoryLayout<ViewUniforms>.stride, index: 1)
        for (key, tile) in tiles {
            var at = Self.origin(key)
            e.setVertexBytes(&at, length: MemoryLayout<SIMD3<Float>>.stride, index: 2)
            e.setFragmentTexture(tile.color, index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }

    /// Hands every changed tile to the store.
    func flush(_ store: CaptureStore) throws {
        try finishDrawing()
        for (key, tile) in tiles { save(key, tile, store) }
    }

    func clear() {
        tiles.removeAll()
        cells.removeAll()
    }

    private static func origin(_ k: TileKey) -> SIMD3<Float> {
        SIMD3(Float(k.i) * TileKey.meters, Float(k.j) * TileKey.meters, TileKey.meters)
    }

    private func finishDrawing() throws {
        last?.waitUntilCompleted()
        let error = last?.error
        last = nil
        if let error { throw error }
    }

    /// Only after `finishDrawing()`.
    private func save(_ key: TileKey, _ tile: Tile, _ store: CaptureStore) {
        if !tile.dirty { return }
        var data = [UInt8](repeating: 0, count: TileKey.bytes)
        let all = MTLRegionMake2D(0, 0, TileKey.px, TileKey.px)
        tile.color.getBytes(&data, bytesPerRow: TileKey.px * 4, from: all, mipmapLevel: 0)
        store.saveTile(key, data)
        tile.dirty = false
    }

    private func evict(around p: SIMD3<Float>, keep: Set<TileKey>, _ store: CaptureStore) throws {
        let extra = tiles.count - Self.maxTiles
        if extra <= 0 { return }
        func distance(_ k: TileKey) -> Float {
            hypot((Float(k.i) + 0.5) * TileKey.meters - p.x, (Float(k.j) + 0.5) * TileKey.meters - p.z)
        }
        try finishDrawing()
        for key in tiles.keys.filter({ !keep.contains($0) }).sorted(by: { distance($0) > distance($1) }).prefix(extra) {
            if let tile = tiles.removeValue(forKey: key) { save(key, tile, store) }
        }
    }

    private func load(_ key: TileKey, _ store: CaptureStore) throws -> Tile {
        let c = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: TileKey.px, height: TileKey.px, mipmapped: true)
        c.mipmapLevelCount = 7
        c.usage = [.renderTarget, .shaderRead]
        c.storageMode = .shared // read back when saving
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth16Unorm, width: TileKey.px, height: TileKey.px, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .private
        guard let color = device.makeTexture(descriptor: c), let depth = device.makeTexture(descriptor: d),
              let commands = queue.makeCommandBuffer()
        else { throw Failure("Out of graphics memory") }
        let data = store.loadTile(key) ?? [UInt8](repeating: 0, count: TileKey.bytes)
        color.replace(region: MTLRegionMake2D(0, 0, TileKey.px, TileKey.px), mipmapLevel: 0, withBytes: data, bytesPerRow: TileKey.px * 4)

        // Rebuild depth from the saved quality.
        let pass = MTLRenderPassDescriptor()
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .store
        guard let e = commands.makeRenderCommandEncoder(descriptor: pass) else { throw Failure("Out of graphics memory") }
        e.setRenderPipelineState(restore)
        e.setDepthStencilState(keepBest)
        e.setFragmentTexture(color, index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        e.endEncoding()
        commands.commit()
        let tile = Tile(color, depth)
        tiles[key] = tile
        return tile
    }

    private static let shaders = """
    #include <metal_stdlib>
    using namespace metal;

    constant bool isLive [[function_constant(0)]];
    constexpr sampler smooth(filter::linear, address::clamp_to_edge);

    struct Capture { float3x3 rotation; float3 position; float3 plane; float4 k; float2 size; float minCos; };
    struct CaptureOut { float4 clip [[position]]; float3 pos; float height; };

    // Looks straight down on the mesh, with row 0 at the tile's minimum z. pos is relative to the
    // camera to keep float precision.
    vertex CaptureOut captureVertex(uint id [[vertex_id]], constant float3 *vertices [[buffer(0)]],
                                    constant Capture &u [[buffer(1)]], constant float3 &tile [[buffer(2)]]) {
      float3 p = vertices[id];
      float2 at = (p.xz - tile.xy) / tile.z * 2.0 - 1.0;
      return { float4(at.x, -at.y, 0.0, 1.0), p - u.position, p.y - (u.plane.x * p.x + u.plane.y * p.z + u.plane.z) };
    }

    static float2 project(constant Capture &u, float3 d, thread float &depth) {
      float3 c = u.rotation * d;
      depth = -c.z;
      return float2(u.k.z + u.k.x * c.x / depth, u.k.w - u.k.y * c.y / depth);
    }

    struct CaptureResult { float4 color [[color(0)]]; float depth [[depth(any)]]; };

    // The camera sees ~1 mm of ground per pixel, so average 4x4 samples per 1 cm mosaic pixel.
    // Raised surfaces get a quality bonus: from above, a bench seat hides the ground under it.
    fragment CaptureResult captureFragment(CaptureOut in [[stage_in]], constant Capture &u [[buffer(1)]],
                                           texture2d<float> image [[texture(0)]],
                                           texture2d<float> chroma [[texture(1), function_constant(isLive)]]) {
      float3 across = dfdx(in.pos), along = dfdy(in.pos);
      float depth;
      float2 p = project(u, in.pos, depth);
      if (depth < 0.1) discard_fragment();
      float2 edge = min(p, u.size - p) / u.size;
      float border = min(edge.x, edge.y);
      float c = -in.pos.y / length(in.pos);
      if (border < 0.01 || c < u.minCos) discard_fragment();
      float bonus = 1.0 + 0.7 * smoothstep(0.06, 0.15, in.height);
      float q = clamp(c * c * c * (0.6 + 0.4 * smoothstep(0.0, 0.15, border)) * bonus, 0.02, 1.0);
      float3 sum = 0.0;
      for (int i = 0; i < 16; i++) {
        float2 o = (float2(i & 3, i >> 2) - 1.5) / 4.0;
        float unused;
        float2 uv = project(u, in.pos + o.x * across + o.y * along, unused) / u.size;
        if (isLive) {
          // Full-range BT.601, which is what ARKit delivers.
          float y = image.sample(smooth, uv).r;
          float2 cbcr = chroma.sample(smooth, uv).rg - 0.5;
          sum += saturate(float3(y + 1.402 * cbcr.y, y - 0.3441 * cbcr.x - 0.7141 * cbcr.y, y + 1.772 * cbcr.x));
        } else {
          sum += image.sample(smooth, uv).rgb;
        }
      }
      return { float4(sum / 16.0, q), 1.0 - q };
    }

    vertex float4 restoreVertex(uint id [[vertex_id]]) {
      return float4(float2(id & 1, id >> 1) * 2.0 - 1.0, 0.0, 1.0);
    }

    struct DepthOnly { float depth [[depth(any)]]; };

    fragment DepthOnly restoreFragment(float4 at [[position]], texture2d<float> saved [[texture(0)]]) {
      float q = saved.read(uint2(at.xy)).a;
      if (q == 0.0) discard_fragment();
      return { 1.0 - q };
    }

    struct View { float4x4 matrix; float3 plane; uint tint; };
    struct ViewOut { float4 clip [[position]]; float2 uv; };

    vertex ViewOut viewVertex(uint id [[vertex_id]], constant View &u [[buffer(1)]], constant float3 &tile [[buffer(2)]]) {
      float2 uv = float2(id & 1, id >> 1);
      float2 g = tile.xy + uv * tile.z;
      return { u.matrix * float4(g.x, u.plane.x * g.x + u.plane.y * g.y + u.plane.z, g.y, 1.0), uv };
    }

    fragment float4 viewFragment(ViewOut in [[stage_in]], constant View &u [[buffer(1)]], texture2d<float> tile [[texture(0)]]) {
      constexpr sampler mip(filter::linear, mip_filter::linear, address::clamp_to_edge);
      float4 t = tile.sample(mip, in.uv);
      if (t.a < 0.01) discard_fragment();
      return u.tint == 1
        ? float4(mix(float3(1.0, 0.55, 0.1), float3(0.2, 0.9, 0.45), smoothstep(0.1, 0.5, t.a)), 0.35)
        : float4(t.rgb, 1.0);
    }
    """
}

extension MTLRenderPipelineDescriptor {
    /// Draws to the screen with ordinary alpha blending.
    static func screen(_ library: MTLLibrary, _ vertex: String, _ fragment: String) -> MTLRenderPipelineDescriptor {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: vertex)
        d.fragmentFunction = library.makeFunction(name: fragment)
        let c = d.colorAttachments[0]!
        c.pixelFormat = .bgra8Unorm
        c.isBlendingEnabled = true
        c.sourceRGBBlendFactor = .sourceAlpha
        c.destinationRGBBlendFactor = .oneMinusSourceAlpha
        c.sourceAlphaBlendFactor = .one
        c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return d
    }
}
