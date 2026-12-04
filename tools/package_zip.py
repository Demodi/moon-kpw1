#!/usr/bin/env python3
"""不依赖 rsync/luajit 的插件打包器，规则与 tools/package.sh 一致。

用法: python tools/package_zip.py <VERSION> <OUT_ZIP> [PLUGIN_DIR]
"""
import os
import sys
from pathlib import Path
from zipfile import ZipFile, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parent.parent
version = sys.argv[1]
out = Path(sys.argv[2]).resolve()
src = Path(sys.argv[3]).resolve() if len(sys.argv) > 3 else ROOT / "book.koplugin"
name = src.name

EXCLUDED_DIRS = {".git", "types", "demo"}
files = []
for path in src.rglob("*"):
    rel = path.relative_to(src)
    parts = rel.parts
    if any(p in EXCLUDED_DIRS for p in parts[:-1]):
        continue
    if "demo" in parts[:2] and len(parts) >= 2 and parts[:2] == ("features", "demo"):
        continue
    if not path.is_file():
        continue
    if path.suffix == ".md" or path.name == ".DS_Store" or path.name.endswith("~"):
        continue
    # 版本文件由参数注入，避免 zip 里出现重复 entry
    if name == "book.koplugin" and len(parts) == 1 and path.name == "bookversion.lua":
        continue
    files.append((rel, path))

def normalized(rel):
    s = str(rel).replace(os.sep, "/")
    if s.endswith(".lua"):
        s = s[:-4]
    if s.endswith("/init"):
        s = s[:-5]
    return s

lua_rels = sorted({normalized(rel) for rel, _ in files if rel.suffix == ".lua"})
manifest = "\n".join(m for m in lua_rels if m not in ("main", "_meta")) + "\n"

out.parent.mkdir(parents=True, exist_ok=True)
with ZipFile(out, "w", ZIP_DEFLATED, compresslevel=6) as zf:
    for rel, path in files:
        zf.write(path, f"{name}/{rel.as_posix()}")
    zf.writestr(f"{name}/bookversion.lua", f'return "{version}"\n')
    zf.writestr(f"{name}/manifest.txt", manifest)

print(f"Packaged {out} (version {version}, {len(files)} files)")
