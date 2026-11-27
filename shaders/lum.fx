// Clarity: log-luminance of the HDR scene into a small canvas (mips give the average).

float4 main(PS_IN pin) {
  float2 o = gTexel * 0.25;
  float3 c0 = txHdr.SampleLevel(samLinearClamp, pin.Tex + float2(-o.x, -o.y), 0).rgb;
  float3 c1 = txHdr.SampleLevel(samLinearClamp, pin.Tex + float2( o.x, -o.y), 0).rgb;
  float3 c2 = txHdr.SampleLevel(samLinearClamp, pin.Tex + float2(-o.x,  o.y), 0).rgb;
  float3 c3 = txHdr.SampleLevel(samLinearClamp, pin.Tex + float2( o.x,  o.y), 0).rgb;
  const float3 W = float3(0.2126, 0.7152, 0.0722);
  float l = (log(max(dot(c0, W), 1e-4)) + log(max(dot(c1, W), 1e-4))
    + log(max(dot(c2, W), 1e-4)) + log(max(dot(c3, W), 1e-4))) * 0.25;
  // Center-weighted metering: the middle of the screen matters more.
  float2 d = pin.Tex * 2 - 1;
  float w = lerp(1, 0.25, saturate(dot(d, d)));
  return float4(l * w, w, 0, 1);
}
