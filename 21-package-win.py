#!/usr/bin/env python3
"""Stage, Authenticode-sign (osslsigncode), and publish a Windows Pearmium build.

Reads file layout from Chromium's chrome/installer/mini_installer/chrome.release,
bundles windows/ updater scripts, signs unsigned PEs, emits a signed manifest envelope,
and updates PearmiumSetup.exe / install.ps1 / nginx 302 redirects.

Usage:
  PEAR_SRC=... python3 21-package-win.py [--cpu x64|arm64] [--out-dir OUT] [--no-publish]
"""

import argparse
import base64
import configparser
import datetime
import fnmatch
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import zipfile

PEAR_ROOT = os.environ.get("PEAR_ROOT") or os.path.dirname(os.path.abspath(__file__))
PEAR_SRC = os.environ.get("PEAR_SRC") or os.path.join(PEAR_ROOT, "chromium", "src-trivalent")
PEAR_WINDOWS = os.environ.get("PEAR_WINDOWS_DIR") or os.path.join(PEAR_ROOT, "windows")
PEAR_SIGNING = os.environ.get("PEAR_WIN_SIGNING_DIR") or os.path.join(PEAR_ROOT, "signing", "win")
SECTIONS = ("GENERAL", "HIDPI", "FFMPEG", "SNAPSHOTBLOB", "DXC")
REQUIRED = ("chrome.exe", "chrome.dll", "chrome_elf.dll", "elevation_service.exe",
            "resources.pak", "icudtl.dat", "snapshot_blob.bin",
            "d3dcompiler_47.dll", "libEGL.dll", "libGLESv2.dll")
# Shipped with the browser. pear-updater.ps1 copies updater/ into
# Program Files\Pearmium\Updater after an install, so the updater updates itself
# through the same verified path as the browser.
UPDATER_FILES = ("pear-updater.ps1", "pear-notify.ps1", "install.ps1", "pear-manager.ps1")
LAUNCH_EXE = "pear-launch.exe"
INSTALL_CMD = "Install Pearmium.cmd"
CPUS = ("x64", "arm64")
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$")


def chrome_version():
    v = {}
    for line in open(os.path.join(PEAR_SRC, "chrome", "VERSION")):
        k, _, val = line.strip().partition("=")
        v[k] = val
    return "%s.%s.%s.%s" % (v["MAJOR"], v["MINOR"], v["BUILD"], v["PATCH"])


def brand():
    for line in open(os.path.join(PEAR_SRC, "chrome", "app", "theme", "chromium", "BRANDING")):
        if line.startswith("PRODUCT_FULLNAME="):
            return line.split("=", 1)[1].strip()
    raise SystemExit("FATAL: PRODUCT_FULLNAME missing from BRANDING")


def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def pe_has_signature(p):
    """True when the PE's certificate table (data directory 4) is non-empty."""
    with open(p, "rb") as f:
        dos = f.read(64)
        if len(dos) < 64 or dos[:2] != b"MZ":
            raise SystemExit("FATAL: %s is not a PE" % p)
        pe = struct.unpack_from("<I", dos, 0x3C)[0]
        f.seek(pe)
        hdr = f.read(24 + 112 + 40)
    if len(hdr) < 24 + 96 + 40 or hdr[:4] != b"PE\0\0":
        raise SystemExit("FATAL: %s has no PE header" % p)
    opt = 24
    magic = struct.unpack_from("<H", hdr, opt)[0]
    if magic not in (0x10B, 0x20B):
        raise SystemExit("FATAL: %s has unsupported PE magic 0x%x" % (p, magic))
    dirs = opt + {0x10B: 96, 0x20B: 112}[magic]
    if len(hdr) < dirs + 5 * 8:
        raise SystemExit("FATAL: %s truncated PE optional header" % p)
    _, size = struct.unpack_from("<II", hdr, dirs + 4 * 8)
    if size == 0:
        return False
    # Verify the existing signature cryptographically against system CAs first
    # (e.g. Google Widevine via DigiCert), then against the pinned Microsoft Root
    # CA 2010 PEM (absent from Fedora's TLS bundle) for Microsoft PEs.
    ms_ca = os.path.join(PEAR_SIGNING, "microsoft-root-ca-2010.pem")
    res = subprocess.run(
        ["osslsigncode", "verify", "-in", p],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    if res.returncode == 0:
        return True
    if not os.path.isfile(ms_ca):
        raise SystemExit(
            "FATAL: missing pinned Microsoft Root CA PEM at %s; refusing unverified Authenticode fallback on %s"
            % (ms_ca, p)
        )
    res_ms = subprocess.run(
        ["osslsigncode", "verify", "-CAfile", ms_ca, "-in", p],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    if res_ms.returncode == 0:
        return True
    raise SystemExit("FATAL: existing Authenticode signature failed verification on %s:\n%s\n%s" % (p, res.stdout, res_ms.stdout))


def load_signer():
    from cryptography import x509
    from cryptography.hazmat.primitives import serialization
    key_path = os.path.join(PEAR_SIGNING, "pearmium-win.key")
    st = os.stat(key_path)
    if (st.st_mode & 0o077) != 0 or st.st_uid != os.getuid():
        raise SystemExit(
            "FATAL: %s must be owned by uid %d with mode 0600 or 0400 (got %o)"
            % (key_path, os.getuid(), st.st_mode & 0o777)
        )
    with open(key_path, "rb") as kf:
        key = serialization.load_pem_private_key(kf.read(), password=None)
    crt_path = os.path.join(PEAR_SIGNING, "pearmium-win.crt")
    with open(crt_path, "rb") as cf:
        cert = x509.load_pem_x509_certificate(cf.read())
    pub = serialization.PublicFormat.SubjectPublicKeyInfo
    if key.public_key().public_bytes(serialization.Encoding.DER, pub) != \
       cert.public_key().public_bytes(serialization.Encoding.DER, pub):
        raise SystemExit("FATAL: signing key does not match %s" % crt_path)
    der_b64 = base64.b64encode(cert.public_bytes(serialization.Encoding.DER)).decode()
    return key, crt_path, der_b64


def resolve_baseurl():
    url = None
    if os.environ.get("PEAR_BASEURL"):
        url = os.environ["PEAR_BASEURL"].rstrip("/")
    else:
        lib_common = os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib", "common.sh")
        if os.path.isfile(lib_common):
            r = subprocess.run(["bash", "-c", '. "$1" && printf "%s" "$PEAR_BASEURL"', "_", lib_common],
                               capture_output=True, text=True, check=False)
            if r.returncode == 0 and r.stdout.strip():
                url = r.stdout.strip().rstrip("/")
    if not url:
        url = "https://pearmium.blobfox.org"
    if not re.fullmatch(r"https://[A-Za-z0-9.-]+(?::[0-9]+)?", url):
        raise SystemExit(f"FATAL: PEAR_BASEURL must be an https:// origin without path/metacharacters (got {url!r})")
    return url


def render_ps1(src_path, der_b64, baseurl):
    text = open(src_path, "rb").read().decode("ascii")
    if "@PEAR_WIN_SIGNER_CERT@" in text:
        text = text.replace("@PEAR_WIN_SIGNER_CERT@", der_b64)
    if "@PEAR_BASEURL@" in text:
        text = text.replace("@PEAR_BASEURL@", baseurl)
    leftover = re.findall(r"@PEAR_[A-Z0-9_]+@", text)
    if leftover:
        raise SystemExit("FATAL: unrendered placeholder(s) in %s: %s" % (src_path, ", ".join(leftover)))
    return text


def build_setup(work, key_path, crt_path, der_b64, baseurl):
    """PearmiumSetup.exe: bootstrap.ps1 compiled in (windows/setup/setup.c).

    Built with the tree's own pinned clang-cl, lld-link and rc.py, against the
    same xwin sysroot as the browser. x64 only: it also runs on ARM64 Windows,
    and the script picks the cpu.
    """
    bin_dir = os.path.join(PEAR_SRC, "third_party", "llvm-build", "Release+Asserts", "bin")
    sysroot = json.load(open(os.path.join(PEAR_SRC, "build", "win_toolchain.json")))["path"]
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(PEAR_WINDOWS, "setup"), work)
    pear_ico = os.path.join(PEAR_ROOT, "assets", "pearmium.ico")
    if os.path.isfile(pear_ico):
        shutil.copyfile(pear_ico, os.path.join(work, "pearmium.ico"))
    else:
        raise SystemExit("FATAL: missing %s" % pear_ico)
    script = render_ps1(os.path.join(PEAR_WINDOWS, "bootstrap.ps1"), der_b64, baseurl)
    # Sign install.ps1 first so both the standalone web script and the RCDATA
    # copy embedded inside PearmiumSetup.exe carry the same Authenticode
    # signature (avoids -EncodedCommand / stdin-pipe heuristics and removes
    # the 32 KiB CreateProcessW command-line ceiling).
    ps1 = os.path.join(work, "install.ps1")
    with open(ps1, "wb") as f:
        f.write(script.encode("ascii"))
    authenticode(ps1, key_path, crt_path)
    env = dict(os.environ, PATH=bin_dir + os.pathsep + os.environ.get("PATH", ""))
    run = lambda *a: subprocess.run(a, cwd=work, env=env, check=True, stdout=subprocess.DEVNULL)
    run("python3", os.path.join(PEAR_SRC, "build", "toolchain", "win", "rc", "rc.py"), "/fosetup.res", "setup.rc")
    run(os.path.join(bin_dir, "clang-cl"), "--target=x86_64-pc-windows-msvc", "/winsysroot", sysroot,
        "/O2", "/MT", "/W3", "/WX", "/c", "setup.c", "/Fosetup.obj")
    run(os.path.join(bin_dir, "lld-link"), "/winsysroot:" + sysroot, "/machine:x64", "/subsystem:console",
        "/out:PearmiumSetup.exe", "setup.obj", "setup.res", "advapi32.lib")
    exe = os.path.join(work, "PearmiumSetup.exe")
    if b"requireAdministrator" not in open(exe, "rb").read():
        raise SystemExit("FATAL: PearmiumSetup.exe has no requireAdministrator manifest")
    authenticode(exe, key_path, crt_path)
    return exe, ps1


def build_launch_exe(work, out_exe, cpu):
    """Compile windows/setup/launch.c -> /SUBSYSTEM:WINDOWS pear-launch.exe.

    Signed alongside browser binaries in stage/updater so Task Scheduler and
    protocol activations never flash a console window.
    """
    bin_dir = os.path.join(PEAR_SRC, "third_party", "llvm-build", "Release+Asserts", "bin")
    sysroot = json.load(open(os.path.join(PEAR_SRC, "build", "win_toolchain.json")))["path"]
    target, machine = {
        "x64": ("--target=x86_64-pc-windows-msvc", "/machine:x64"),
        "arm64": ("--target=aarch64-pc-windows-msvc", "/machine:arm64"),
    }[cpu]
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work, exist_ok=True)
    src = os.path.join(PEAR_WINDOWS, "setup", "launch.c")
    obj = os.path.join(work, "launch.obj")
    env = dict(os.environ, PATH=bin_dir + os.pathsep + os.environ.get("PATH", ""))
    run = lambda *a: subprocess.run(a, cwd=work, env=env, check=True, stdout=subprocess.DEVNULL)
    run(os.path.join(bin_dir, "clang-cl"), target, "/winsysroot", sysroot,
        "/O2", "/MT", "/W3", "/WX", "/c", src, "/Fo" + obj)
    run(os.path.join(bin_dir, "lld-link"), "/winsysroot:" + sysroot, machine,
        "/subsystem:windows", "/out:" + out_exe, obj, "shell32.lib", "advapi32.lib")


def authenticode(path, key_path, crt_path):
    tmp = path + ".pear-signed"
    subprocess.run(["osslsigncode", "sign", "-certs", crt_path, "-key", key_path,
                    "-h", "sha256", "-n", "Pearmium", "-in", path, "-out", tmp],
                   check=True, stdout=subprocess.DEVNULL)
    shutil.copystat(path, tmp)
    os.replace(tmp, path)
    r = subprocess.run(["osslsigncode", "verify", "-CAfile", crt_path, "-in", path],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit("FATAL: signature on %s does not verify:\n%s" % (path, r.stdout[-800:]))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cpu", default="x64", choices=CPUS)
    ap.add_argument("--out-dir", default=None)
    ap.add_argument("--dist", default=os.path.join(PEAR_ROOT, "dist-win"))
    ap.add_argument("--no-publish", action="store_true",
                    help="stage, sign and zip, but do not touch dist-win/pub")
    args = ap.parse_args()

    out_dir = args.out_dir or os.path.join(PEAR_SRC, "out", "PearWin_%s" % args.cpu)
    version, name = chrome_version(), brand()
    if not VERSION_RE.match(version):
        raise SystemExit("FATAL: unparseable version %r" % version)
    release = os.path.join(PEAR_SRC, "chrome", "installer", "mini_installer", "chrome.release")
    key, crt_path, der_b64 = load_signer()
    key_path = os.path.join(PEAR_SIGNING, "pearmium-win.key")
    baseurl = resolve_baseurl()

    cp = configparser.ConfigParser(delimiters=(":",), interpolation=None)
    cp.optionxform = str  # keys are file names: keep their case
    cp.read(release)

    stage_name = "%s-%s-win-%s" % (name, version, args.cpu)
    stage = os.path.join(args.dist, stage_name)
    shutil.rmtree(stage, ignore_errors=True)
    os.makedirs(stage)

    print("=== [1/5] stage from chrome.release ===")
    copied, missing = 0, []
    release_items = [(sec, k, v) for sec in SECTIONS if cp.has_section(sec) for k, v in cp.items(sec)]
    # Pull WidevineCdm and elevation_service.exe from [GOOGLE_CHROME] in chrome.release.
    if cp.has_section("GOOGLE_CHROME"):
        release_items += [("GOOGLE_CHROME", k, v) for k, v in cp.items("GOOGLE_CHROME")
                          if k.replace("\\", "/").startswith("WidevineCdm/")
                          or k.replace("\\", "/") == "elevation_service.exe"]
    for sec, src_pat, dst in release_items:
        dst = dst.strip().replace("%(ChromeDir)s", "").replace(
            "%(VersionDir)s", version).replace("\\", "/").strip("/")
        src_pat = src_pat.replace("\\", "/")
        src_dir = os.path.join(out_dir, os.path.dirname(src_pat))
        pattern = os.path.basename(src_pat)
        hits = []
        if os.path.isdir(src_dir):
            hits = [f for f in sorted(os.listdir(src_dir))
                    if fnmatch.fnmatch(f.lower(), pattern.lower())
                    and os.path.isfile(os.path.join(src_dir, f))]
        if not hits:
            if not src_pat.startswith("WidevineCdm/"):
                missing.append(src_pat)
            continue
        stage_real = os.path.realpath(stage)
        for f in hits:
            d = os.path.join(stage, dst)
            d_real = os.path.realpath(d)
            if not (d_real == stage_real or d_real.startswith(stage_real + os.sep)):
                sys.exit(f"REFUSED: chrome.release dst escapes stage dir: {dst}")
            os.makedirs(d_real, exist_ok=True)
            shutil.copy2(os.path.join(src_dir, f), os.path.join(d_real, f))
            copied += 1

    for m in missing:
        print("  skipped (not built in this config): %s" % m)
    have = {f.lower() for _, _, fs in os.walk(stage) for f in fs}
    have_rel = {os.path.relpath(os.path.join(dp, f), stage).replace(os.sep, "/").lower()
                for dp, _, fs in os.walk(stage) for f in fs}
    hard = [r for r in REQUIRED if r.lower() not in have]
    if hard or not any(f.endswith(".pak") for f in os.listdir(os.path.join(stage, version, "Locales"))):
        raise SystemExit("FATAL: required file(s) missing: %s" % (", ".join(hard) or "Locales/*.pak"))
    wv_req = [
        "%s/widevinecdm/manifest.json" % version.lower(),
        "%s/widevinecdm/license" % version.lower(),
        "%s/widevinecdm/_platform_specific/win_%s/widevinecdm.dll" % (version.lower(), args.cpu),
        "%s/widevinecdm/_platform_specific/win_%s/widevinecdm.dll.sig" % (version.lower(), args.cpu),
    ]
    wv_missing = [r for r in wv_req if r not in have_rel]
    if wv_missing:
        raise SystemExit("FATAL: WidevineCdm missing from %s (run 24-fetch-win-widevine.sh): %s"
                         % (out_dir, ", ".join(wv_missing)))
    print("  staged %d files (Widevine win_%s present)" % (copied, args.cpu))

    print("=== [2/5] add the updater ===")
    os.makedirs(os.path.join(stage, "updater"))
    for f in UPDATER_FILES:
        src = os.path.join(PEAR_WINDOWS, f)
        dst = os.path.join(stage, "updater", f)
        with open(dst, "wb") as fh:
            fh.write(render_ps1(src, der_b64, baseurl).encode("ascii"))
    build_launch_exe(os.path.join(args.dist, "launch-build-" + args.cpu),
                     os.path.join(stage, "updater", LAUNCH_EXE), args.cpu)
    shutil.copy2(os.path.join(PEAR_WINDOWS, INSTALL_CMD), os.path.join(stage, INSTALL_CMD))
    # Windows PowerShell 5.1 reads a BOM-less script as the ANSI code page, so a
    # stray non-ASCII character turns into mojibake inside a string or, worse,
    # a parse error on the family PC. Fail here instead.
    for f in UPDATER_FILES:
        try:
            open(os.path.join(stage, "updater", f), "rb").read().decode("ascii")
        except UnicodeDecodeError as e:
            raise SystemExit("FATAL: updater/%s is not pure ASCII (%s)" % (f, e))

    print("=== [3/5] Authenticode ===")
    signed = kept = 0
    for dp, _, fs in os.walk(stage):
        for f in sorted(fs):
            p = os.path.join(dp, f)
            if f.lower().endswith((".exe", ".dll")):
                if pe_has_signature(p):
                    print("  already signed, left alone: %s" % os.path.relpath(p, stage))
                    kept += 1
                    continue
                authenticode(p, key_path, crt_path)
                signed += 1
            elif f.lower().endswith(".ps1"):
                authenticode(p, key_path, crt_path)
                signed += 1
    print("  signed %d, kept %d existing signature(s)" % (signed, kept))

    print("=== [4/5] zip + signed manifest ===")
    files = {}
    for dp, _, fs in os.walk(stage):
        for f in fs:
            p = os.path.join(dp, f)
            files[os.path.relpath(p, stage).replace(os.sep, "/")] = sha256_file(p)
    zip_name = stage_name + ".zip"
    zip_path = os.path.join(args.dist, zip_name)
    with zipfile.ZipFile(zip_path + ".tmp", "w", zipfile.ZIP_DEFLATED) as z:
        for rel in sorted(files):
            z.write(os.path.join(stage, rel), stage_name + "/" + rel)
    os.replace(zip_path + ".tmp", zip_path)
    zip_sha = sha256_file(zip_path)
    now_utc = datetime.datetime.now(datetime.timezone.utc)
    payload = {
        "schema": 1,
        "platform": "win",
        "cpu": args.cpu,
        "version": version,
        "filename": zip_name,
        "top": stage_name,
        "sha256": zip_sha,
        "size_bytes": os.path.getsize(zip_path),
        "widevine": True,
        "built_at": now_utc.isoformat(timespec="seconds"),
        "expires_at": (now_utc + datetime.timedelta(days=30)).isoformat(timespec="seconds"),
        "files": dict(sorted(files.items())),
    }
    payload_bytes = json.dumps(payload, indent=1).encode()
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import padding
    sig = key.sign(payload_bytes, padding.PKCS1v15(), hashes.SHA256())
    envelope = {
        "schema": 1,
        "version": version,
        "payload": base64.b64encode(payload_bytes).decode(),
        "signature": base64.b64encode(sig).decode(),
    }
    setup_exe, setup_ps1 = build_setup(os.path.join(args.dist, "setup-build"), key_path, crt_path, der_b64, baseurl)
    print("  PearmiumSetup.exe %d KB, install.ps1 signed" % (os.path.getsize(setup_exe) >> 10))
    env_path = os.path.join(args.dist, stage_name + ".manifest.json")
    with open(env_path + ".tmp", "w") as f:
        json.dump(envelope, f, indent=1)
        f.write("\n")
    os.replace(env_path + ".tmp", env_path)
    print("  %s (%d MB) sha256 %s, %d files" % (zip_path, os.path.getsize(zip_path) >> 20, zip_sha, len(files)))
    print("  %s" % env_path)

    if args.no_publish:
        print("=== [5/5] publish: skipped (--no-publish) ===")
        return 0

    print("=== [5/5] publish to dist-win/pub/%s ===" % args.cpu)
    pub = os.path.join(args.dist, "pub", args.cpu)
    os.makedirs(pub, exist_ok=True)
    # Artifact first, manifest last: a client that sees the new manifest must be
    # able to fetch what it names.
    shutil.copy2(zip_path, os.path.join(pub, zip_name + ".tmp"))
    os.replace(os.path.join(pub, zip_name + ".tmp"), os.path.join(pub, zip_name))
    shutil.copyfile(env_path, os.path.join(pub, "manifest.json.tmp"))
    os.replace(os.path.join(pub, "manifest.json.tmp"), os.path.join(pub, "manifest.json"))
    # The front doors, shared by every cpu (dist-win/pub/, i.e. /win/). Published
    # after the manifest, so a fresh installer can never find no manifest.
    for src, pub_name in ((setup_exe, "PearmiumSetup.exe"), (setup_ps1, "install.ps1")):
        shutil.copy2(src, os.path.join(args.dist, "pub", pub_name + ".tmp"))
        os.replace(os.path.join(args.dist, "pub", pub_name + ".tmp"), os.path.join(args.dist, "pub", pub_name))
    # Keep the current zip and ONE previous. The current one is excluded by name
    # BEFORE ordering by mtime, so a surprising mtime can never select it.
    others = sorted((f for f in os.listdir(pub) if f.endswith(".zip") and f != zip_name),
                    key=lambda f: os.path.getmtime(os.path.join(pub, f)), reverse=True)
    for f in others[1:]:
        os.remove(os.path.join(pub, f))
        print("  pruned %s" % f)
    # The local staging copies are rebuildable; keep only this version's.
    for f in os.listdir(args.dist):
        p = os.path.join(args.dist, f)
        if f.startswith(name + "-") and ("-win-%s" % args.cpu) in f and not f.startswith(stage_name):
            shutil.rmtree(p) if os.path.isdir(p) else os.remove(p)
    print("  published %s %s" % (version, zip_name))
    nginx_script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "18-setup-nginx.sh")
    if os.path.isfile(nginx_script):
        rc = subprocess.run(["bash", nginx_script, "--update-redirects"], check=False).returncode
        if rc != 0:
            print("  WARN: 18-setup-nginx.sh --update-redirects exited %d" % rc)
    return 0


if __name__ == "__main__":
    sys.exit(main())
