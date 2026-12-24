/// Draws the camera picture, the walked line and pins. Apart from the renderer so tests can compile it on a Mac.
enum ScreenShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct BackgroundOut { float4 clip [[position]]; float2 uv; };

    vertex BackgroundOut backgroundVertex(uint id [[vertex_id]], constant float2 *uv [[buffer(0)]]) {
      return { float4(float2(id & 1, id >> 1) * 2.0 - 1.0, 0.0, 1.0), uv[id] };
    }

    fragment float4 backgroundFragment(BackgroundOut in [[stage_in]], texture2d<float> luma [[texture(0)]],
                                       texture2d<float> chroma [[texture(1)]]) {
      constexpr sampler s(filter::linear, address::clamp_to_edge);
      float y = luma.sample(s, in.uv).r;
      float2 c = chroma.sample(s, in.uv).rg - 0.5;
      return float4(y + 1.402 * c.y, y - 0.3441 * c.x - 0.7141 * c.y, y + 1.772 * c.x, 1.0);
    }

    vertex float4 lineVertex(uint id [[vertex_id]], constant float2 *points [[buffer(0)]], constant float4x4 &matrix [[buffer(1)]]) {
      return matrix * float4(points[id].x, 0.0, points[id].y, 1.0);
    }

    fragment float4 lineFragment() { return float4(0.04, 0.38, 0.72, 1.0); }

    struct MarkerOut { float4 clip [[position]]; float size [[point_size]]; };

    // xy is the position, z the size in pixels, and w is 1 if selected.
    vertex MarkerOut markerVertex(constant float4 &m [[buffer(0)]]) { return { float4(m.xy, 0.0, 1.0), m.z }; }

    // A dot with a white rim, or an open crosshair that leaves the target visible when selected.
    fragment float4 markerFragment(float2 at [[point_coord]], constant float4 &m [[buffer(0)]]) {
      float2 p = at * 2.0 - 1.0;
      float r = length(p);
      float4 pink = float4(0.79, 0.06, 0.37, 1.0);
      if (r > 1.0) discard_fragment();
      if (m.w == 0.0) return r > 0.7 ? float4(1.0) : pink;
      // Pink lines edged in white, so they show on any surface.
      float off = min(abs(r - 0.82), r > 0.18 && r < 0.82 ? min(abs(p.x), abs(p.y)) : 1.0);
      if (off > 0.12) discard_fragment();
      return off < 0.06 ? pink : float4(1.0);
    }
    """
}
