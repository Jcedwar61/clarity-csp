// Clarity: log-luminance of the HDR scene into a small canvas (mips give the average).

float4 main(PS_IN pin) {
  // A 4x4 grid across this texel's part of the screen. The canvas is far smaller than the screen,
  // so with only a few taps a small bright light is hit one frame and missed the next, and the
  // exposure flickers.
  const float3 W = float3(0.2126, 0.7152, 0.0722);
  float l = 0;
  [unroll] for (int y = 0; y < 4; ++y)
  [unroll] for (int x = 0; x < 4; ++x) {
    float2 o = (float2(x, y) - 1.5) * 0.25 * gTexel;
    // The upper limit keeps one infinite pixel from blowing up the average of the whole screen.
    l += log(clamp(dot(txHdr.SampleLevel(samLinearClamp, pin.Tex + o, 0).rgb, W), 1e-4, 65504));
  }
  l /= 16;
  // Center-weighted metering: the middle of the screen matters more.
  float2 d = pin.Tex * 2 - 1;
  float w = lerp(1, 0.25, saturate(dot(d, d)));
  return float4(l * w, w, 0, 1);
}
