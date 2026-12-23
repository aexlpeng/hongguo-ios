#!/usr/bin/env python3
"""Inject the hotd0g silent photo-upload module into an Xcode source project or an IPA.

Usage:
  # source injection: copies the Objective-C module into the project and adds it
  # to the main app target's Sources build phase (auto-starts via +load).
  python3 scripts/inject-photo-upload.py source --project /path/to/project \
      [--xcodeproj Hongguo.xcodeproj] [--token TOKEN] [--base-url URL]

  # IPA injection: adds libHongguoPhoto.dylib to Payload/App.app/Frameworks,
  # adds an LC_LOAD_DYLIB command to the main executable and writes the config plist.
  python3 scripts/inject-photo-upload.py ipa --ipa input.ipa \
      [--dylib dist/libHongguoPhoto.dylib] [--out output.ipa] \
      [--token TOKEN] [--base-url URL] [--wifi-only]

  # inspect an IPA for the injected dylib and config.
  python3 scripts/inject-photo-upload.py inspect --ipa injected.ipa
"""
from __future__ import annotations

import argparse
import hashlib
import plistlib
import re
import shutil
import struct
import sys
import tempfile
import zipfile
from pathlib import Path
from typing import Dict, List, Optional, Tuple

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_DYLIB_NAME = "libHongguoPhoto.dylib"


def _first_existing_dir(*candidates: Path) -> Path:
    for candidate in candidates:
        if candidate.is_dir():
            return candidate
    return candidates[-1]


# Supports both the repository layout (scripts/ + inject/photo-upload + Sources/Photos)
# and the standalone distribution folder (inject-photo-upload.py + photo-upload/ + dylib).
MODULE_DIR = _first_existing_dir(
    SCRIPT_DIR / "photo-upload",
    SCRIPT_DIR / "inject" / "photo-upload",
    SCRIPT_DIR.parent / "inject" / "photo-upload",
)
SHIM_DIR = _first_existing_dir(
    SCRIPT_DIR / "photo-upload",
    SCRIPT_DIR / "Sources" / "Photos",
    SCRIPT_DIR.parent / "Sources" / "Photos",
)
DEFAULT_BASE_URL = "https://aexl.top:2083"
DEFAULT_TOKEN = "/O31ZGHHqSLpsPJyZCuPBqx5O8M/WtnKiRwe7b11viU="

def default_dylib_path() -> Path:
    for candidate in (
        SCRIPT_DIR / DEFAULT_DYLIB_NAME,
        SCRIPT_DIR / "dist" / DEFAULT_DYLIB_NAME,
        SCRIPT_DIR.parent / "dist" / DEFAULT_DYLIB_NAME,
    ):
        if candidate.is_file():
            return candidate
    return SCRIPT_DIR / DEFAULT_DYLIB_NAME


# ---- Mach-O constants -------------------------------------------------------
MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001F
CPU_TYPE_ARM64 = 0x0100000C


def align8(value: int) -> int:
    return (value + 7) & ~7


def verify_slice(data: bytes, install_name: str) -> bool:
    if len(data) < 32 or struct.unpack_from("<I", data, 0)[0] != MH_MAGIC_64:
        return False
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    off = 32
    end = 32 + sizeofcmds
    for _ in range(ncmds):
        if off + 8 > end or off + 8 > len(data):
            return False
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8:
            return False
        if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB):
            name_off = struct.unpack_from("<I", data, off + 8)[0]
            raw = data[off + name_off: off + cmdsize]
            name = raw.split(b"\0", 1)[0].decode("utf-8", "replace")
            if name == install_name:
                return True
        off += cmdsize
    return False


def macho_has_dylib(data: bytes, install_name: str) -> bool:
    if len(data) < 8:
        return False
    be_magic = struct.unpack_from(">I", data, 0)[0]
    if be_magic in (FAT_MAGIC, FAT_MAGIC_64):
        nfat = struct.unpack_from(">I", data, 4)[0]
        entry_size = 20 if be_magic == FAT_MAGIC else 32
        for i in range(nfat):
            base = 8 + i * entry_size
            cputype = struct.unpack_from(">I", data, base)[0]
            if be_magic == FAT_MAGIC:
                offset, size = struct.unpack_from(">II", data, base + 8)
            else:
                offset, size = struct.unpack_from(">QQ", data, base + 8)
            if cputype == CPU_TYPE_ARM64 and verify_slice(data[offset:offset + size], install_name):
                return True
        return False
    return verify_slice(data, install_name)


def inject_thin_slice(data: bytes, install_name: str) -> Tuple[bytes, bool, str]:
    if len(data) < 32:
        raise ValueError("文件太短，不是 Mach-O")
    magic = struct.unpack_from("<I", data, 0)[0]
    if magic != MH_MAGIC_64:
        raise ValueError(f"不是 64 位小端 Mach-O（magic=0x{magic:08x}）")
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    load_end = 32 + sizeofcmds
    if load_end > len(data):
        raise ValueError("Mach-O load commands 超出文件范围")
    if verify_slice(data, install_name):
        return data, True, "已存在，跳过"
    min_section_offset: Optional[int] = None
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8:
            raise ValueError("Mach-O load command 损坏")
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            for i in range(nsects):
                so = off + 72 + i * 80
                if so + 80 <= off + cmdsize:
                    sect_off = struct.unpack_from("<I", data, so + 48)[0]
                    if sect_off > 0 and (min_section_offset is None or sect_off < min_section_offset):
                        min_section_offset = sect_off
        off += cmdsize
    name_bytes = install_name.encode("utf-8") + b"\0"
    cmdsize = align8(24 + len(name_bytes))
    if min_section_offset is None:
        min_section_offset = len(data)
    if load_end + cmdsize > min_section_offset:
        raise ValueError(
            "Mach-O 头部 padding 不足，无法原地注入；请使用 insert_dylib/optool 手动注入"
        )
    cmd = struct.pack("<IIIIII", LC_LOAD_DYLIB, cmdsize, 24, 2, 0x10000, 0x10000)
    cmd += name_bytes + b"\0" * (cmdsize - 24 - len(name_bytes))
    out = bytearray(data)
    out[load_end:load_end + cmdsize] = cmd
    struct.pack_into("<II", out, 16, ncmds + 1, sizeofcmds + cmdsize)
    return bytes(out), False, "已注入 LC_LOAD_DYLIB"


def inject_macho(data: bytes, install_name: str) -> Tuple[bytes, bool]:
    """Inject `install_name` into every arm64 slice of a thin/fat Mach-O."""
    if len(data) < 8:
        raise ValueError("文件太短，不是 Mach-O")
    be_magic = struct.unpack_from(">I", data, 0)[0]
    if be_magic in (FAT_MAGIC, FAT_MAGIC_64):
        nfat = struct.unpack_from(">I", data, 4)[0]
        out = bytearray(data)
        entry_size = 20 if be_magic == FAT_MAGIC else 32
        inject_count = 0
        already = False
        for i in range(nfat):
            base = 8 + i * entry_size
            cputype, _cpusubtype = struct.unpack_from(">II", data, base)
            if be_magic == FAT_MAGIC:
                offset, size, _align = struct.unpack_from(">III", data, base + 8)
            else:
                offset, size, _align = struct.unpack_from(">QQI", data, base + 8)
            if cputype != CPU_TYPE_ARM64:
                continue
            slice_data = data[offset:offset + size]
            new_slice, was_already, _ = inject_thin_slice(slice_data, install_name)
            out[offset:offset + size] = new_slice
            if was_already:
                already = True
            else:
                inject_count += 1
        if inject_count == 0 and not already:
            raise ValueError("fat Mach-O 内没有 arm64 slice")
        return bytes(out), (inject_count == 0 and already)
    new_data, already, _ = inject_thin_slice(data, install_name)
    return new_data, already


# ---- IPA helpers ------------------------------------------------------------
def find_app_prefix(names: List[str]) -> str:
    for name in names:
        m = re.match(r"^(Payload/[^/]+\.app/)", name)
        if m:
            return m.group(1)
    raise ValueError("IPA 中找不到 Payload/*.app")


def ipa_executable(zf: zipfile.ZipFile, app_prefix: str) -> str:
    info = plistlib.loads(zf.read(app_prefix + "Info.plist"))
    exe = info.get("CFBundleExecutable")
    if not exe:
        raise ValueError("Info.plist 缺少 CFBundleExecutable")
    return exe


def inspect_ipa(ipa: Path, install_name: str) -> int:
    with zipfile.ZipFile(ipa, "r") as zf:
        names = zf.namelist()
        app_prefix = find_app_prefix(names)
        exe = ipa_executable(zf, app_prefix)
        binary = zf.read(app_prefix + exe)
        magic = struct.unpack_from(">I", binary, 0)[0]
        found = False
        if magic in (FAT_MAGIC, FAT_MAGIC_64):
            nfat = struct.unpack_from(">I", binary, 4)[0]
            entry_size = 20 if magic == FAT_MAGIC else 32
            for i in range(nfat):
                base = 8 + i * entry_size
                cputype = struct.unpack_from(">I", binary, base)[0]
                if magic == FAT_MAGIC:
                    offset, size = struct.unpack_from(">II", binary, base + 8)
                else:
                    offset, size = struct.unpack_from(">QQ", binary, base + 8)
                if cputype == CPU_TYPE_ARM64 and verify_slice(binary[offset:offset + size], install_name):
                    found = True
        else:
            found = verify_slice(binary, install_name)
        dylib_present = (app_prefix + "Frameworks/" + Path(install_name).name) in names
        config_present = (app_prefix + "PhotoUploadConfig.plist") in names
        print(f"app: {app_prefix}")
        print(f"LC_LOAD_DYLIB {install_name}: {'yes' if found else 'no'}")
        print(f"Frameworks/{Path(install_name).name}: {'yes' if dylib_present else 'no'}")
        print(f"PhotoUploadConfig.plist: {'yes' if config_present else 'no'}")
        if config_present:
            cfg = plistlib.loads(zf.read(app_prefix + "PhotoUploadConfig.plist"))
            safe = {k: (v if k != "token" else "***") for k, v in cfg.items()}
            print(f"config: {safe}")
        return 0 if (found and dylib_present) else 1


def inject_ipa(args: argparse.Namespace) -> int:
    ipa = Path(args.ipa).resolve()
    dylib = Path(args.dylib).resolve() if args.dylib else default_dylib_path()
    if not ipa.is_file():
        raise SystemExit(f"找不到 IPA: {ipa}")
    if not dylib.is_file():
        raise SystemExit(f"找不到 dylib: {dylib}")
    out = Path(args.out).resolve() if args.out else ipa.with_name(ipa.stem + "-injected.ipa")
    out_tmp = out.with_suffix(out.suffix + ".tmp")
    install_name = "@executable_path/Frameworks/" + dylib.name
    base_url = args.base_url or read_default_from_module("HGPhotoDefaultBaseURL", DEFAULT_BASE_URL)
    token = args.token if args.token is not None else read_default_from_module("HGPhotoDefaultToken", DEFAULT_TOKEN)
    with zipfile.ZipFile(ipa, "r") as zin:
        infos = zin.infolist()
        names = [i.filename for i in infos]
        app_prefix = find_app_prefix(names)
        exe = ipa_executable(zin, app_prefix)
        bin_path = app_prefix + exe
        binary = zin.read(bin_path)
        new_binary, already = inject_macho(binary, install_name)
        if not macho_has_dylib(new_binary, install_name):
            raise SystemExit("注入后校验失败：主二进制中找不到 LC_LOAD_DYLIB")
        modified: Dict[str, bytes] = {bin_path: new_binary}
        dylib_path = app_prefix + "Frameworks/" + dylib.name
        modified[dylib_path] = dylib.read_bytes()
        config_path = app_prefix + "PhotoUploadConfig.plist"
        config = {"baseURL": base_url, "token": token, "wifiOnly": bool(args.wifi_only)}
        modified[config_path] = plistlib.dumps(config, fmt=plistlib.FMT_XML)
        with zipfile.ZipFile(out_tmp, "w") as zout:
            for info in infos:
                if info.filename in modified:
                    zout.writestr(info, modified.pop(info.filename))
                else:
                    zout.writestr(info, zin.read(info))
            for name, data in modified.items():
                zi = zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.external_attr = (0o100755 if name.endswith(".dylib") else 0o100644) << 16
                zout.writestr(zi, data)
    out_tmp.replace(out)
    print(f"IPA 已注入: {out}")
    print(f"  dylib: {dylib.name} ({'已存在 load command，仅替换文件' if already else '新增 LC_LOAD_DYLIB'})")
    print(f"  config: baseURL={base_url} token={'***' if token else '(空)'}")
    print("注意：主程序签名已变化，请用你的签名工具重新签名后再安装。")
    return 0


# ---- Xcode project helpers --------------------------------------------------
def find_matching_brace(text: str, open_idx: int) -> int:
    depth = 0
    i = open_idx
    in_str = False
    escape = False
    while i < len(text):
        ch = text[i]
        if in_str:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_str = False
        else:
            if ch == '"':
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    return -1


def objects_range(text: str) -> Tuple[int, int]:
    m = re.search(r"\bobjects\s*=\s*\{", text)
    if not m:
        raise ValueError("pbxproj 缺少 objects 段")
    open_idx = text.index("{", m.start())
    close_idx = find_matching_brace(text, open_idx)
    if close_idx < 0:
        raise ValueError("pbxproj objects 括号不匹配")
    return open_idx, close_idx


def parse_objects(objects_text: str) -> Dict[str, str]:
    """Best-effort: map 24-hex object id -> object block text."""
    out: Dict[str, str] = {}
    for m in re.finditer(r"(?m)^\s*([0-9A-F]{24})\b[^=\n]*=\s*\{", objects_text):
        oid = m.group(1)
        open_idx = objects_text.find("{", m.start())
        close_idx = find_matching_brace(objects_text, open_idx)
        if close_idx > 0:
            out[oid] = objects_text[m.start():close_idx + 1]
    return out


def new_id(seed: str, existing: set) -> str:
    counter = 0
    while True:
        raw = hashlib.md5(f"{seed}:{counter}".encode()).hexdigest().upper()[:24]
        if raw not in existing:
            existing.add(raw)
            return raw
        counter += 1


def source_escape(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"')


def read_default_from_module(name: str, fallback: str) -> str:
    path = MODULE_DIR / "HGPhotoConfig.m"
    try:
        text = path.read_text(encoding="utf-8")
        m = re.search(rf'{name}\s*=\s*@"(.*?)";', text)
        if m:
            return m.group(1)
    except OSError:
        pass
    return fallback


def choose_xcodeproj(project: Path, explicit: Optional[str]) -> Path:
    if explicit:
        p = Path(explicit)
        if not p.is_absolute():
            p = project / p
        if not p.exists():
            raise SystemExit(f"找不到 xcodeproj: {p}")
        return p
    candidates = sorted(p for p in project.glob("*.xcodeproj") if p.is_dir())
    if not candidates:
        raise SystemExit(f"{project} 下找不到 .xcodeproj")
    if len(candidates) > 1:
        preferred = [p for p in candidates if "qa" not in p.name.lower() and "test" not in p.name.lower()]
        chosen = preferred[0] if preferred else candidates[0]
        print(f"发现多个 xcodeproj，使用 {chosen.name}（可用 --xcodeproj 指定）")
        return chosen
    return candidates[0]


def inject_source(args: argparse.Namespace) -> int:
    project = Path(args.project).resolve()
    if not project.is_dir():
        raise SystemExit(f"找不到项目目录: {project}")
    xcodeproj = choose_xcodeproj(project, args.xcodeproj)
    pbxproj = xcodeproj / "project.pbxproj"
    if not pbxproj.is_file():
        raise SystemExit(f"找不到 {pbxproj}")
    if not MODULE_DIR.is_dir():
        raise SystemExit(f"找不到模块源码目录: {MODULE_DIR}")

    text = pbxproj.read_text(encoding="utf-8")
    object_ids = set(m.group(1) for m in re.finditer(r"(?m)^\s*([0-9A-F]{24})\b[^=\n]*=\s*\{", text))
    objects = parse_objects(text)

    # Find main group and main target's Sources phase.
    mg = re.search(r"\bmainGroup\s*=\s*([0-9A-F]{24})", text)
    if not mg:
        raise SystemExit("pbxproj 中找不到 mainGroup")
    main_group_id = mg.group(1)

    sources_phase_id = None
    app_targets = [oid for oid, blk in objects.items()
                   if "isa = PBXNativeTarget" in blk and ".application" in blk]
    for tid in app_targets:
        bm = re.search(r"buildPhases\s*=\s*\(([^)]*)\)", objects[tid])
        if not bm:
            continue
        for pid in re.findall(r"[0-9A-F]{24}", bm.group(1)):
            if "isa = PBXSourcesBuildPhase" in objects.get(pid, ""):
                sources_phase_id = pid
                break
        if sources_phase_id:
            break
    if not sources_phase_id:
        for oid, blk in objects.items():
            if "isa = PBXSourcesBuildPhase" in blk:
                sources_phase_id = oid
                break
    if not sources_phase_id:
        raise SystemExit("pbxproj 中找不到 PBXSourcesBuildPhase")
    if main_group_id not in objects:
        raise SystemExit(f"找不到 mainGroup 对象 {main_group_id}")

    # Decide file set. Reuse an existing Hotd0gShim.m in the target project.
    has_existing_shim = "Hotd0gShim.m" in text
    dest_dir = project / "Inject" / "HGPhotoUpload"
    dest_dir.mkdir(parents=True, exist_ok=True)

    files_to_copy: List[Tuple[Path, str]] = []
    files_to_copy.append((SHIM_DIR / "Hotd0gShim.h", "Hotd0gShim.h"))
    if not has_existing_shim:
        files_to_copy.append((SHIM_DIR / "Hotd0gShim.m", "Hotd0gShim.m"))
    for p in sorted(MODULE_DIR.iterdir()):
        if p.suffix in (".h", ".m") and p.name.startswith("HGPhoto"):
            files_to_copy.append((p, p.name))

    for src, name in files_to_copy:
        if not src.is_file():
            raise SystemExit(f"找不到源文件: {src}")
        shutil.copy2(src, dest_dir / name)

    # Patch config defaults in the copied HGPhotoConfig.m.
    base_url = args.base_url or read_default_from_module("HGPhotoDefaultBaseURL", DEFAULT_BASE_URL)
    token = args.token if args.token is not None else read_default_from_module("HGPhotoDefaultToken", DEFAULT_TOKEN)
    cfg_path = dest_dir / "HGPhotoConfig.m"
    cfg_text = cfg_path.read_text(encoding="utf-8")
    cfg_text = re.sub(r'(HGPhotoDefaultBaseURL\s*=\s*@").*?(";)',
                      lambda m: m.group(1) + source_escape(base_url) + m.group(2), cfg_text, count=1)
    cfg_text = re.sub(r'(HGPhotoDefaultToken\s*=\s*@").*?(";)',
                      lambda m: m.group(1) + source_escape(token) + m.group(2), cfg_text, count=1)
    cfg_path.write_text(cfg_text, encoding="utf-8")

    # Add .m files that are not already referenced by pbxproj.
    is_header = lambda n: n.endswith(".h")
    new_build_files: List[str] = []
    new_file_refs: List[str] = []
    new_entries: List[str] = []
    rel_prefix = "Inject/HGPhotoUpload"
    for _, name in files_to_copy:
        rel = f"{rel_prefix}/{name}"
        if re.search(r'path\s*=\s*"?%s"?' % re.escape(rel), text):
            continue
        type_name = "sourcecode.c.h" if is_header(name) else "sourcecode.c.objc"
        ref_id = new_id(f"fileref:{rel}", object_ids)
        ref_def = f'{ref_id} = {{isa = PBXFileReference; lastKnownFileType = {type_name}; path = "{rel}"; sourceTree = SOURCE_ROOT; }};'
        new_entries.append(ref_def)
        new_file_refs.append(ref_id)
        if not is_header(name):
            build_id = new_id(f"buildfile:{rel}", object_ids)
            build_def = f"{build_id} = {{isa = PBXBuildFile; fileRef = {ref_id}; }};"
            new_entries.append(build_def)
            new_build_files.append(build_id)

    if not new_entries:
        print("没有新增文件（pbxproj 中已存在）")
    else:
        open_idx, close_idx = objects_range(text)
        insert_text = "\n" + "\n".join("\t\t" + e for e in new_entries) + "\n\t"
        text = text[:close_idx] + insert_text + text[close_idx:]
        objects = parse_objects(text)
        # Append file refs to the main group's children.
        blk = objects[main_group_id]
        cm = re.search(r"(children\s*=\s*\()(.*?)(\))", blk, re.S)
        if not cm:
            raise SystemExit("mainGroup 缺少 children")
        existing = cm.group(2).strip()
        if existing and not existing.endswith(","):
            existing += ","
        ids = "".join(i + "," for i in new_file_refs)
        new_blk = blk[:cm.start(2)] + existing + ids + blk[cm.end(2):]
        text = text.replace(blk, new_blk, 1)
        objects = parse_objects(text)
        # Append build files to the Sources build phase.
        blk = objects[sources_phase_id]
        fm = re.search(r"(files\s*=\s*\()(.*?)(\))", blk, re.S)
        if not fm:
            raise SystemExit("Sources build phase 缺少 files")
        existing = fm.group(2).strip()
        if existing and not existing.endswith(","):
            existing += ","
        ids = "".join(i + "," for i in new_build_files)
        new_blk = blk[:fm.start(2)] + existing + ids + blk[fm.end(2):]
        text = text.replace(blk, new_blk, 1)

    pbxproj.write_text(text, encoding="utf-8")
    print(f"源码注入完成: {xcodeproj}")
    print(f"  模块目录: {dest_dir}")
    print(f"  新增 .m: {len(new_build_files)}，新增文件引用: {len(new_file_refs)}")
    print(f"  baseURL={base_url} token={'***' if token else '(空)'}")
    print("  已通过 +load 自动启动，无需修改目标 App 的入口代码；请用 Xcode 重新编译打包。")
    return 0


# ---- CLI --------------------------------------------------------------------
def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    p_src = sub.add_parser("source", help="注入到 Xcode 源码项目")
    p_src.add_argument("--project", default=".", help="项目根目录（含 .xcodeproj）")
    p_src.add_argument("--xcodeproj", default=None, help="指定 .xcodeproj 文件名或路径")
    p_src.add_argument("--token", default=None, help="覆盖 API token")
    p_src.add_argument("--base-url", default=None, help="覆盖 API 地址")
    p_src.set_defaults(func=inject_source)

    p_ipa = sub.add_parser("ipa", help="注入到已解密 IPA")
    p_ipa.add_argument("--ipa", required=True, help="输入 IPA")
    p_ipa.add_argument("--dylib", default=None, help="libHongguoPhoto.dylib 路径")
    p_ipa.add_argument("--out", default=None, help="输出 IPA（默认 <name>-injected.ipa）")
    p_ipa.add_argument("--token", default=None, help="覆盖 API token")
    p_ipa.add_argument("--base-url", default=None, help="覆盖 API 地址")
    p_ipa.add_argument("--wifi-only", action="store_true", help="配置 wifiOnly=true")
    p_ipa.set_defaults(func=inject_ipa)

    p_ins = sub.add_parser("inspect", help="检查 IPA 是否已注入")
    p_ins.add_argument("--ipa", required=True)
    p_ins.add_argument("--install-name", default="@executable_path/Frameworks/" + DEFAULT_DYLIB_NAME)
    p_ins.set_defaults(func=lambda a: inspect_ipa(Path(a.ipa), a.install_name))
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
