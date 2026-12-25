#!/usr/bin/env python3
"""Copies libmpv and every non-system library it needs into <App>/Contents/Frameworks,
rewrites their references to each other (@loader_path), and signs them, so the app never
depends on Homebrew at runtime. Usage: bundle-mpv.py <path/to/App.app> <signing identity>"""
import os, shutil, subprocess, sys

app, identity = sys.argv[1], sys.argv[2]
fw = os.path.join(app, "Contents", "Frameworks")
os.makedirs(fw, exist_ok=True)
ROOT = "/opt/homebrew/opt/mpv/lib/libmpv.2.dylib"
SEARCH = ["/opt/homebrew/lib"]

def run(*a):
    return subprocess.run(a, check=True, capture_output=True, text=True).stdout

def refs(path):
    lines = run("otool", "-L", path).splitlines()[1:]
    out = [l.strip().split(" (")[0] for l in lines if l.strip()]
    own = run("otool", "-D", path).splitlines()[1:]
    return [r for r in out if not own or r != own[0].strip()]

def rpaths(path):
    out, lines = [], run("otool", "-l", path).splitlines()
    for i, l in enumerate(lines):
        if "LC_RPATH" in l:
            for j in range(i, min(i + 4, len(lines))):
                if lines[j].strip().startswith("path "):
                    out.append(lines[j].strip().split(" ")[1])
    return out

def is_system(ref):
    return ref.startswith("/usr/lib/") or ref.startswith("/System/")

def resolve(ref, loader):
    d = os.path.dirname(loader)
    if ref.startswith("@rpath/"):
        tail = ref[len("@rpath/"):]
        for rp in rpaths(loader) + SEARCH:
            c = os.path.join(rp.replace("@loader_path", d).replace("@executable_path", d), tail)
            if os.path.exists(c):
                return os.path.realpath(c)
        raise SystemExit(f"can't resolve {ref} for {loader}")
    if ref.startswith("@loader_path/"):
        return os.path.realpath(os.path.join(d, ref[len("@loader_path/"):]))
    return os.path.realpath(ref)

names = {}            # real path -> file name inside Frameworks
queue = [(os.path.realpath(ROOT), "libmpv.2.dylib")]
edges = {}            # real path -> [(original ref, dep real path)]
while queue:
    real, name = queue.pop()
    if real in names:
        continue
    if name in names.values():
        name = os.path.basename(real)
    names[real] = name
    edges[real] = []
    for r in refs(real):
        if is_system(r):
            continue
        dep = resolve(r, real)
        edges[real].append((r, dep))
        if dep not in names:
            queue.append((dep, os.path.basename(r)))

for real, name in names.items():
    dst = os.path.join(fw, name)
    if os.path.exists(dst):
        os.chmod(dst, 0o644); os.remove(dst)
    shutil.copy2(real, dst)
    os.chmod(dst, 0o644)
    args = ["install_name_tool", "-id", "@rpath/" + name]
    for ref, dep in edges[real]:
        args += ["-change", ref, "@loader_path/" + names[dep]]
    subprocess.run(args + [dst], check=True, capture_output=True)
    for rp in rpaths(dst):
        subprocess.run(["install_name_tool", "-delete_rpath", rp, dst], capture_output=True)
    subprocess.run(["codesign", "--force", "--sign", identity, "--timestamp=none", "--options", "runtime", dst], check=True, capture_output=True)

# Anything still pointing outside the bundle would break when Homebrew changes.
for name in names.values():
    for r in refs(os.path.join(fw, name)):
        if not (is_system(r) or r.startswith("@loader_path/") or r.startswith("@rpath/")):
            raise SystemExit(f"{name} still references {r}")
total = sum(os.path.getsize(os.path.join(fw, n)) for n in names.values())
print(f"bundled {len(names)} libraries, {total / 1048576:.0f} MB")
