// Clarity: screen-space ambient occlusion from the depth buffer.
// Runs at half resolution via ExtraCanvas:updateSceneWithShader (fullscreen.fx template,
// which provides linearizeDepth() using the scene camera's near/far planes).
// Output: R = AO factor (1 = unoccluded), G = linear depth in meters (for bilateral upsample).

#define CL_SAMPLES 12

float cl_ign(float2 p) {
  return frac(52.9829189 * frac(dot(p, float2(0.06711056, 0.00583715))));
}

float cl_rawDepth(float2 uv) {
  return txSceneDepth.SampleLevel(samPointClamp, uv + gJitter, 0).x;
}

float3 cl_viewPos(float2 uv) {
  float z = linearizeDepth(cl_rawDepth(uv));
  return float3((uv.x * 2 - 1) * gTanHalfFov.x * z, (1 - uv.y * 2) * gTanHalfFov.y * z, z);
}

float4 main(PS_IN pin) {
  float2 uv = pin.Tex;
  float raw = cl_rawDepth(uv);
  float3 P = cl_viewPos(uv);

  // The output is half-float: a distance over 65504 can become infinite, and infinity turns the
  // sky black in the upsample.
  float depth = min(P.z, 60000);
  if (raw >= 0.999999 || P.z > gMaxDistance || P.z <= 0) {
    return float4(1, depth, 0, 1);
  }

  // Normal from depth, picking the side with the smaller depth step to stay sharp at edges.
  // Step by at least one texel of the depth buffer: with DLSS or FSR upscaling it is smaller than
  // the screen, and a one-pixel step would read the same texel twice and flatten the normal.
  float2 depthSize;
  txSceneDepth.GetDimensions(depthSize.x, depthSize.y);
  float2 tap = max(gTexel, 1 / max(depthSize, 1));
  float3 Pr = cl_viewPos(uv + float2(tap.x, 0));
  float3 Pl = cl_viewPos(uv - float2(tap.x, 0));
  float3 Pd = cl_viewPos(uv + float2(0, tap.y));
  float3 Pu = cl_viewPos(uv - float2(0, tap.y));
  float3 dx = abs(Pr.z - P.z) < abs(P.z - Pl.z) ? Pr - P : P - Pl;
  float3 dy = abs(Pd.z - P.z) < abs(P.z - Pu.z) ? Pd - P : P - Pu;
  float3 N = normalize(cross(dx, dy));
  if (dot(N, -P) < 0) N = -N;

  // Project world radius into UV space, clamp to keep cache-friendly.
  float2 radiusUV = gRadius / (2 * gTanHalfFov * P.z);
  radiusUV = min(radiusUV, 0.08);
  if (max(radiusUV.x, radiusUV.y) < gTexel.x * 1.5) {
    return float4(1, depth, 0, 1);
  }

  float noise = cl_ign(pin.PosH.xy + gFrame * 5.588238);
  float r2max = gRadius * gRadius;
  float occlusion = 0;
  // Each sample is the previous direction turned by the golden angle (2.39996323 rad).
  const float2x2 turn = float2x2(-0.73736888, 0.67549029, -0.67549029, -0.73736888);
  float2 dir;
  sincos(noise * 6.28318531, dir.y, dir.x);

  [unroll]
  for (int i = 0; i < CL_SAMPLES; ++i) {
    float t = (i + 0.5) / CL_SAMPLES;
    float2 o = dir * sqrt(t) * radiusUV;
    dir = mul(dir, turn);
    float3 S = cl_viewPos(uv + o);
    float3 v = S - P;
    float d2 = dot(v, v);
    float falloff = saturate(1 - d2 / r2max);
    occlusion += saturate(dot(N, v) * rsqrt(d2 + 1e-6) - gBias) * falloff;
  }

  float ao = saturate(1 - gIntensity * occlusion / CL_SAMPLES);
  ao = lerp(ao, 1, saturate((P.z - gMaxDistance * 0.7) / (gMaxDistance * 0.3)));
  return float4(ao, depth, 0, 1);
}
