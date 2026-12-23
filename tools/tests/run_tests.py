"""Runs Clarity's Lua tests outside the game.  Needs:  pip install lupa

    python tools/tests/run_tests.py
"""
import hashlib
import os
import sys

try:
    from lupa import luajit21 as lupa  # CSP runs LuaJIT
except ImportError:
    import lupa

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")).replace("\\", "/")


def read(path):
    """Lets the tests read the repository's own files, and nothing else."""
    full = os.path.abspath(path).replace("\\", "/")
    if not full.lower().startswith(REPO.lower() + "/") or not os.path.isfile(full):
        return None
    with open(full, "rb") as f:
        return f.read().decode("latin-1")


lua = lupa.LuaRuntime(encoding="latin-1")
host = lua.table(
    repo=REPO,
    read=read,
    sha256=lambda data: hashlib.sha256(data.encode("latin-1")).hexdigest(),
    out=print,
)
sys.exit(1 if lua.eval("dofile(...)", REPO + "/tools/tests/tests.lua")(host) else 0)
