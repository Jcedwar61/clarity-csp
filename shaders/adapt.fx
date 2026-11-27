// Clarity: temporal eye adaptation. 1x1 canvas, ping-ponged between frames.
// Asymmetric speed: eyes adapt to darkness slower than to brightness (tunnels, cockpit transitions).

float4 main(PS_IN pin) {
  float2 m = txLum.SampleLevel(samLinearClamp, float2(0.5, 0.5), gLumMip).rg;
  float current = m.x / max(m.y, 1e-4);
  float previous = txPrev.SampleLevel(samPointClamp, float2(0.5, 0.5), 0).r;
  if (gReset > 0.5 || !(abs(previous) < 1e4)) return float4(current, 0, 0, 1);
  float speed = current > previous ? gSpeedUp : gSpeedDown;
  float k = 1 - exp(-gDt * speed);
  return float4(lerp(previous, current, k), 0, 0, 1);
}
