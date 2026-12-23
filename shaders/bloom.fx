// Clarity: bloom prefilter. Half-res, exposed, soft-knee threshold. Mips are generated afterwards
// and sampled at several levels in the final pass for a wide, energy-conserving glow.

float4 main(PS_IN pin) {
  float2 o = gTexel * 0.5;
  float3 c = txHdr.SampleLevel(samLinearClamp, pin.Tex + float2(-o.x, -o.y), 0).rgb
    + txHdr.SampleLevel(samLinearClamp, pin.Tex + float2( o.x, -o.y), 0).rgb
    + txHdr.SampleLevel(samLinearClamp, pin.Tex + float2(-o.x,  o.y), 0).rgb
    + txHdr.SampleLevel(samLinearClamp, pin.Tex + float2( o.x,  o.y), 0).rgb;
  // One NaN, infinite or negative pixel would otherwise spread through every mip as a black or
  // white blotch across the screen.
  c = min(max(c * 0.25, 0), 1e4);

  float avgLog = txAdapt.SampleLevel(samPointClamp, float2(0.5, 0.5), 0).r;
  float exposure = clamp(gKey / exp(avgLog), gExposureMin, gExposureMax) * gExposureMul;
  c *= exposure;

  // Firefly suppression (Karis average) so single bright pixels don't sparkle.
  float l = max(c.r, max(c.g, c.b));
  c /= 1 + l * 0.25;
  l = max(c.r, max(c.g, c.b));

  float knee = gThreshold * 0.5;
  float soft = clamp(l - gThreshold + knee, 0, 2 * knee);
  soft = soft * soft / (4 * knee + 1e-5);
  float contribution = max(soft, l - gThreshold) / max(l, 1e-5);
  return float4(c * contribution, 1);
}
