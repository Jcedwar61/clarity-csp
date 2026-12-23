"""Compiles every Clarity shader variant against the installed CSP's own templates with fxc
(Windows SDK), the way CSP does at runtime. Exit code 1: a shader failed; 3: the check could not run. A shader that fails to compile in game stops the
whole filter, so run this after touching shaders/ or the values core/main.lua passes to them.

    python tools/tests/check_shaders.py [path to assettocorsa]
"""
import glob, os, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

repo = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))

def find_ac():
    if len(sys.argv) > 1: return sys.argv[1]
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam") as k:
            steam = winreg.QueryValueEx(k, "SteamPath")[0]
        libs = [steam] + re.findall(r'"path"\s+"([^"]+)"', open(os.path.join(steam, "steamapps", "libraryfolders.vdf"), encoding="utf-8").read())
        for lib in libs:
            p = os.path.join(lib.replace("\\\\", "/"), "steamapps", "common", "assettocorsa")
            if os.path.isdir(p): return p
    except OSError:
        pass
    print("Shaders not checked: Assetto Corsa not found (pass its folder as the first argument)"); sys.exit(3)

fxcs = sorted(glob.glob(r"C:/Program Files (x86)/Windows Kits/10/bin/*/x64/fxc.exe"))
if not fxcs: print("Shaders not checked: fxc.exe not found (install the Windows SDK)"); sys.exit(3)
FXC = fxcs[-1]
TPL = os.path.join(find_ac(), "extension", "internal", "shader-tpl") + os.sep
out = tempfile.mkdtemp(prefix="clarity-fx-")
tpl = {n: open(TPL + n + ".fx", encoding="utf-8", errors="replace").read() for n in ("fullscreen", "ui")}
def build(t, code, tex, vals, defs=()):
    s = tpl[t]
    s = s.replace("$DEFINES", "\n".join("#define %s 1" % d for d in defs))
    s = s.replace("$TEXTURES", "\n".join("Texture2D %s;" % x for x in tex))
    s = s.replace("$VALUES", "\n".join("%s %s;" % (ty, n) for n, ty in vals))
    return s.replace("$CODE", code)
def src(n): return open(os.path.join(repo, "shaders", n), encoding="utf-8").read()
f, f2 = "float", "float2"
jobs = []
jobs.append(("ao", build("fullscreen", src("ao.fx"), ["txSceneDepth"], [("gTanHalfFov", f2), ("gTexel", f2), ("gJitter", f2), ("gRadius", f), ("gBias", f), ("gIntensity", f), ("gMaxDistance", f), ("gFrame", f)])))
jobs.append(("lum", build("ui", src("lum.fx"), ["txHdr"], [("gTexel", f2)])))
jobs.append(("adapt", build("ui", src("adapt.fx"), ["txLum", "txPrev"], [(n, f) for n in ("gLumMip", "gDt", "gSpeedUp", "gSpeedDown", "gReset")])))
jobs.append(("bloom", build("ui", src("bloom.fx"), ["txHdr", "txAdapt"], [("gTexel", f2)] + [(n, f) for n in ("gKey", "gExposureMin", "gExposureMax", "gExposureMul", "gThreshold")])))
# Values and textures exactly as core/main.lua passes them
lua = open(os.path.join(repo, "core", "main.lua"), encoding="utf-8").read()
blk = lua[lua.index("local function finalParamsFor"):lua.index("shader = SRC.final")]
vals = [(n, f2 if v.startswith("vec2") else f) for n, v in re.findall(r"(g\w+) = (vec2\([^)]*\)|[-\d.]+)", blk[blk.index("values = {"):])]
tex = re.findall(r"(tx\w+) = ", blk[blk.index("textures = {"):blk.index("values = {")])
D = ["CL_HDR", "CL_BLOOM", "CL_AO", "CL_SHARPEN", "CL_DEBAND", "CL_DITHER"]
for t in ("fullscreen", "ui"):
    for mask in range(64):
        defs = [d for i, d in enumerate(D) if mask >> i & 1]
        jobs.append(("final_%s_%02d" % (t, mask), build(t, src("final.fx"), tex, vals, defs)))
bypass = 'float4 main(PS_IN pin) { return float4(txInput.SampleLevel(samLinearClamp, pin.Tex, 0).rgb, 1); }'
for t in ("fullscreen", "ui"): jobs.append(("bypass_" + t, build(t, bypass, ["txInput"], [])))
def run(j):
    name, code = j
    p = os.path.join(out, name + ".hlsl")
    open(p, "w", encoding="utf-8").write(code)
    r = subprocess.run([FXC, "/nologo", "/T", "ps_5_0", "/E", "entryPoint", "/Fo", os.path.join(out, name + ".cso"), p], capture_output=True, text=True)
    return name, r.returncode, (r.stdout + r.stderr)
bad = 0; warns = set()
with ThreadPoolExecutor(8) as ex:
    for name, rc, log in ex.map(run, jobs):
        for l in log.splitlines():
            if "warning" in l: warns.add(re.sub(r"^.*?\): ", "", l))
        if rc: bad += 1; print("FAIL", name, "\n", log[:1500])
print("compiled %d shaders, %d failed" % (len(jobs), bad))
for w in sorted(warns): print("warn:", w)
sys.exit(1 if bad else 0)
