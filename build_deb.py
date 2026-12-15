#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
纯 Python 打包 Roothide 兼容 .deb（无需 dpkg/Theos）
安装目标（位于 Roothide .jbroot 内部）：
  Library/ControlCenter/Bundles/HotspotCC.bundle/
"""
import gzip
import io
import lzma
import math
import os
import tarfile
import time

VERSION = "1.0.5"
PKG_ID = "com.custom.hotspotcc"
PKG_NAME = "HotspotCC 个人热点开关"
BIN_PATH = "build/HotspotCC"
RES_DIR = "Resources"
OUT_DEB = f"build/HotspotCC_v{VERSION}_roothide.deb"
BUNDLE_ROOT = "Library/ControlCenter/Bundles/HotspotCC.bundle"

def add_dir(tf, path, mtime):
    ti = tarfile.TarInfo(path)
    ti.type = tarfile.DIRTYPE
    ti.mode = 0o755
    ti.uid = 0
    ti.gid = 0
    ti.uname = "root"
    ti.gname = "wheel"
    ti.mtime = mtime
    tf.addfile(ti)

def add_file(tf, arcname, content, mode, mtime):
    ti = tarfile.TarInfo(arcname)
    ti.type = tarfile.REGTYPE
    ti.mode = mode
    ti.uid = 0
    ti.gid = 0
    ti.uname = "root"
    ti.gname = "wheel"
    ti.size = len(content)
    ti.mtime = mtime
    tf.addfile(ti, io.BytesIO(content))

def make_ar_entry(name, content, mtime):
    name_f = f"{name:<16}".encode("ascii")
    mtime_f = f"{mtime:<12}".encode("ascii")
    uid_f = b"0     "
    gid_f = b"0     "
    mode_f = b"100644  "
    size_f = f"{len(content):<10}".encode("ascii")
    hdr = name_f + mtime_f + uid_f + gid_f + mode_f + size_f + b"`\n"
    assert len(hdr) == 60
    out = bytearray(hdr)
    out.extend(content)
    if len(content) % 2 == 1:
        out.extend(b"\n")
    return bytes(out)

def collect_resources(res_dir):
    dirs = []
    files = []
    for root, subdirs, filenames in os.walk(res_dir):
        subdirs.sort()
        filenames.sort()
        rel_root = os.path.relpath(root, res_dir).replace("\\", "/")
        if rel_root != ".":
            dirs.append(rel_root)
        for fn in filenames:
            if fn.startswith("."):
                continue
            full = os.path.join(root, fn)
            rel_file = fn if rel_root == "." else f"{rel_root}/{fn}"
            with open(full, "rb") as f:
                files.append((rel_file, f.read()))
    return dirs, files

def main():
    mtime = int(time.time())
    with open(BIN_PATH, "rb") as f:
        bin_bytes = f.read()

    res_dirs, res_files = collect_resources(RES_DIR)
    total_size = len(bin_bytes) + sum(len(c) for _, c in res_files)
    installed_kb = max(16, math.ceil(total_size / 1024))

    control_text = (
        f"Package: {PKG_ID}\n"
        f"Name: {PKG_NAME}\n"
        f"Version: {VERSION}\n"
        f"Architecture: iphoneos-arm64e\n"
        f"Description: 控制中心独立个人热点开关：单击直接开关个人热点，长按直达个人热点设置页（适配 iOS 15-16 Roothide，需 CCSupport）\n"
        f"Maintainer: User\n"
        f"Author: User\n"
        f"Section: Control Center (Modules)\n"
        f"Depends: firmware (>= 15.0), com.opa334.ccsupport\n"
        f"Installed-Size: {installed_kb}\n"
    ).encode("utf-8")

    # 1. control.tar.gz
    ctrl_tar_buf = io.BytesIO()
    with tarfile.open(fileobj=ctrl_tar_buf, mode="w", format=tarfile.USTAR_FORMAT) as tf:
        add_dir(tf, ".", mtime)
        add_file(tf, "./control", control_text, 0o644, mtime)
    ctrl_gz = gzip.compress(ctrl_tar_buf.getvalue(), mtime=mtime)

    # 2. data.tar.lzma
    data_tar_buf = io.BytesIO()
    with tarfile.open(fileobj=data_tar_buf, mode="w", format=tarfile.USTAR_FORMAT) as tf:
        add_dir(tf, ".", mtime)
        add_dir(tf, "Library", mtime)
        add_dir(tf, "Library/ControlCenter", mtime)
        add_dir(tf, "Library/ControlCenter/Bundles", mtime)
        add_dir(tf, BUNDLE_ROOT, mtime)
        for d in res_dirs:
            add_dir(tf, f"{BUNDLE_ROOT}/{d}", mtime)
        add_file(tf, f"{BUNDLE_ROOT}/HotspotCC", bin_bytes, 0o755, mtime)
        for rel_file, content in res_files:
            add_file(tf, f"{BUNDLE_ROOT}/{rel_file}", content, 0o644, mtime)
    data_lzma = lzma.compress(data_tar_buf.getvalue(), format=lzma.FORMAT_ALONE)

    # 3. 拼装标准 ar (.deb)
    deb_buf = bytearray(b"!<arch>\n")
    deb_buf.extend(make_ar_entry("debian-binary", b"2.0\n", mtime))
    deb_buf.extend(make_ar_entry("control.tar.gz", ctrl_gz, mtime))
    deb_buf.extend(make_ar_entry("data.tar.lzma", data_lzma, mtime))

    os.makedirs(os.path.dirname(OUT_DEB), exist_ok=True)
    with open(OUT_DEB, "wb") as f:
        f.write(deb_buf)

    print(f"[OK] Built {OUT_DEB} ({len(deb_buf)} bytes, binary={len(bin_bytes)} bytes, resources={len(res_files)} files)")

if __name__ == "__main__":
    main()
