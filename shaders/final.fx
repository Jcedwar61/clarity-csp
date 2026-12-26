// Clarity: final composite. Compiles under both fullscreen.fx (render.fullscreenPass) and ui.fx
// (ui.renderShader) templates: only PS_IN.Tex / PS_IN.PosH and shared samplers are used.
//
// Defines (set from Lua): CL_HDR, CL_BLOOM, CL_AO, CL_SHARPEN, CL_DEBAND, CL_DITHER

static const float3 CL_LUMA = float3(0.2126, 0.7152, 0.0722);

float cl_ign(float2 p) {
  return frac(52.9829189 * frac(dot(p, float2(0.06711056, 0.00583715))));
}

#ifdef CL_HDR
// AgX (Troy Sobotka), polynomial fit by Benjamin Wrensch. Keeps hue and handles
// highlights gracefully (no orange-to-yellow sunset shift, no hard clipping).
float3 cl_agxContrast(float3 x) {
  float3 x2 = x * x;
  float3 x4 = x2 * x2;
  return 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
}

float3 cl_agx(float3 c) {
  const float3x3 M = float3x3(
    0.842479062253094, 0.0423282422610123, 0.0423756549057051,
    0.0784335999999992, 0.878468636469772, 0.0784336,
    0.0792237451477643, 0.0791661274605434, 0.879142973793104);
  const float3x3 Minv = float3x3(
    1.19687900512017, -0.0528968517574562, -0.0529716355144438,
    -0.0980208811401368, 1.15190312990417, -0.0980434501171241,
    -0.0990297440797205, -0.0989611768448433, 1.15107367264116);
  const float minEV = -12.47393;
  const float maxEV = 4.026069;
  c = mul(max(c, 1e-10), M);
  c = clamp(log2(c), minEV, maxEV);
  c = (c - minEV) / (maxEV - minEV);
  c = cl_agxContrast(c);
  // Look: contrast (power) and saturation around luma
  c = pow(max(c, 0), gContrast);
  float l = dot(c, CL_LUMA);
  c = l + gSaturation * (c - l);
  return saturate(mul(c, Minv));
}

float cl_exposure() {
  float avgLog = txAdapt.SampleLevel(samPointClamp, float2(0.5, 0.5), 0).r;
  return clamp(gKey / exp(avgLog), gExposureMin, gExposureMax) * gExposureMul;
}
#endif

// Shared per-pixel state computed once at the center pixel.
struct CLContext {
  float exposure;
  float3 bloom;
};

float3 cl_fetch(float2 uv, CLContext ctx) {
#ifdef CL_HDR
  float3 hdr = txHdr.SampleLevel(samLinearClamp, uv, 0).rgb * ctx.exposure + ctx.bloom;
  return cl_agx(hdr);
#else
  return txInput.SampleLevel(samLinearClamp, uv, 0).rgb;
#endif
}

#ifdef CL_AO
// Joint-bilateral 3x3 upsample of half-res AO, weighted by depth similarity.
float cl_ao(float2 uv) {
  // Point-sampled, so the reference is a depth that really exists: a filtered one falls between
  // foreground and background at silhouettes, matches no neighbour, and leaves dark outlines.
  float center = txAO.SampleLevel(samPointClamp, uv, 0).g;
  float sum = 0, wsum = 0;
  [unroll] for (int y = -1; y <= 1; ++y)
  [unroll] for (int x = -1; x <= 1; ++x) {
    float2 s = txAO.SampleLevel(samPointClamp, uv + float2(x, y) * gAOTexel, 0).rg;
    float w = exp(-abs(s.y - center) / max(center * 0.05, 0.02));
    sum += s.x * w;
    wsum += w;
  }
  return sum / max(wsum, 1e-4);
}
#endif

float3 cl_effects(PS_IN pin) {
  float2 uv = pin.Tex;

  CLContext ctx;
  ctx.exposure = 1;
  ctx.bloom = 0;
#ifdef CL_HDR
  ctx.exposure = cl_exposure();
  #ifdef CL_BLOOM
  ctx.bloom = (txBloom.SampleLevel(samLinearClamp, uv, 1).rgb * 0.30
    + txBloom.SampleLevel(samLinearClamp, uv, 2).rgb * 0.25
    + txBloom.SampleLevel(samLinearClamp, uv, 3).rgb * 0.20
    + txBloom.SampleLevel(samLinearClamp, uv, 4).rgb * 0.15
    + txBloom.SampleLevel(samLinearClamp, uv, 5).rgb * 0.10) * gBloomStrength;
  #endif
#endif

  float3 c = cl_fetch(uv, ctx);

#ifdef CL_SHARPEN
  // Contrast-adaptive sharpening (AMD FidelityFX CAS, cross-shaped variant).
  // Counteracts TAA / DLSS / FSR softness without haloing flat areas.
  {
    float3 n = cl_fetch(uv + float2(0, -gTexel.y), ctx);
    float3 s = cl_fetch(uv + float2(0,  gTexel.y), ctx);
    float3 e = cl_fetch(uv + float2( gTexel.x, 0), ctx);
    float3 w = cl_fetch(uv + float2(-gTexel.x, 0), ctx);
    float3 mn = min(c, min(min(n, s), min(e, w)));
    float3 mx = max(c, max(max(n, s), max(e, w)));
    float3 amp = sqrt(saturate(min(mn, 1 - mx) / max(mx, 1e-4)));
    float3 peak = -1 / lerp(8, 5, gSharpen);
    float3 wt = amp * peak;
    c = saturate((c + (n + s + e + w) * wt) / (1 + 4 * wt));
  }
#endif

#ifdef CL_DEBAND
  // Gradient debanding: if randomly-offset neighbours are all within a tiny threshold,
  // the area is a smooth gradient that got quantized, so blend toward their average.
  {
    float r1 = cl_ign(pin.PosH.xy + gFrame * 7.13);
    float r2 = cl_ign(pin.PosH.yx + gFrame * 3.71 + 11.0);
    float a = r1 * 6.28318531;
    float rad = lerp(2, gDebandRange, r2);
    float2 o = float2(cos(a), sin(a)) * rad * gTexel;
    float2 p = float2(-sin(a), cos(a)) * rad * gTexel; // o turned by 90 degrees, in pixels
    float3 s0 = cl_fetch(uv + o, ctx);
    float3 s1 = cl_fetch(uv - o, ctx);
    float3 d = max(abs(s0 - c), abs(s1 - c));
    // Detail, not a gradient: the other two neighbours can't change that, so skip them.
    [branch] if (max(d.r, max(d.g, d.b)) < gDebandThreshold) {
      float3 s2 = cl_fetch(uv + p, ctx);
      float3 s3 = cl_fetch(uv - p, ctx);
      float3 avg = (s0 + s1 + s2 + s3) * 0.25;
      d = max(d, max(abs(s2 - c), abs(s3 - c)));
      float md = max(d.r, max(d.g, d.b));
      c = lerp(c, avg, saturate(1 - md / gDebandThreshold));
    }
  }
#endif

#ifdef CL_AO
  {
    // Protect light sources, emissives and sky: AO should only darken lit, diffuse areas.
    float l = dot(c, CL_LUMA);
    float protect = smoothstep(0.55, 0.95, l);
    float strength = gAOStrength * (1 - protect);
    [branch] if (strength > 0) c *= lerp(1, cl_ao(uv), strength);
  }
#endif

#ifdef CL_DITHER
  // Triangular-PDF dither, 1 LSB of 8-bit output: removes visible stepping in skies and fog.
  {
    float t = cl_ign(pin.PosH.xy + gFrame * 1.618) + cl_ign(pin.PosH.xy * 1.37 + 17.0 + gFrame * 2.414) - 1;
    c += t * gDither / 255;
  }
#endif

  return saturate(c);
}

float4 main(PS_IN pin) {
  float3 c;
  // Before/after comparison (gSplit > 0): the untouched image on the left, with a thin divider.
  [branch] if (gSplit > 0 && pin.Tex.x < gSplit + gTexel.x) {
    c = pin.Tex.x > gSplit - gTexel.x ? 1 : txInput.SampleLevel(samLinearClamp, pin.Tex, 0).rgb;
  } else {
    c = cl_effects(pin);
  }
  return float4(c, 1);
}
