#!/usr/bin/env python3
"""Fetch the macOS-gated DEPS entries that the official source tarball omits.

The chromium-<version>.tar.xz release tarball is generated from a checkout
without checkout_mac, so CIPD/GCS deps conditioned on `checkout_mac` are
absent. The first casualty is ui/gl/resources/angle-metal
(gpu_shader_cache.bin), which chrome_framework_resources needs.

Rather than run `gclient sync` -- which with a non-git src/ tree risks
clobbering the vendored third_party dirs the tarball gave us -- this evaluates
DEPS conditions directly and fetches ONLY missing cipd/gcs artifacts.

The same gap exists for Windows (checkout_win), so --target-os selects which
platform's deps to fetch. The default stays mac, so existing callers are
unchanged. Git deps are never fetched here; a missing one gated on the target is
reported, because it needs a different mechanism.

Usage:
  python3 fetch_mac_deps.py [--dry-run] [--target-os mac|win]
"""

import argparse
import hashlib
import os
import shutil
import ssl
import subprocess
import sys
import tarfile
import urllib.request
import zipfile

PEAR_ROOT = os.environ.get("PEAR_ROOT") or os.path.dirname(os.path.abspath(__file__))
PEAR_SRC = os.environ.get("PEAR_SRC") or os.path.join(PEAR_ROOT, "chromium", "src-trivalent")
PEAR_DEPOT = os.path.join(PEAR_ROOT, "depot_tools")

sys.path.insert(0, PEAR_DEPOT)
import gclient_eval  # noqa: E402

# Variables controlling condition evaluation. We want mac target deps, built on
# a linux x64 host, with no Google-internal / PGO / telemetry extras.
PEAR_VARS = {
    "checkout_mac": True,
    "checkout_ios": False,
    "checkout_linux": False,
    "checkout_win": False,
    "checkout_android": False,
    "checkout_chromeos": False,
    "checkout_fuchsia": False,
    "checkout_src_internal": False,
    "checkout_pgo_profiles": False,
    "checkout_telemetry_dependencies": False,
    "checkout_soda": False,
    "checkout_clang_coverage_tools": False,
    "checkout_openxr": False,
    "non_git_source": True,
}
PEAR_BUILTIN = {
    "host_os": "linux",
    "host_cpu": "x64",
    "checkout_ios": False,
}


def pear_log(msg):
    print(msg, flush=True)


def pear_dir_has_content(path):
    if not os.path.isdir(path):
        return False
    for _root, _dirs, files in os.walk(path):
        if files:
            return True
    return False


def pear_fetch_cipd(dep_path, packages, dry_run):
    """cipd ensure the given packages into dep_path."""
    abs_path = os.path.join(PEAR_SRC, dep_path)
    ensure_lines = ["$ParanoidMode CheckPresence", ""]
    for pkg in packages:
        ensure_lines.append("%s %s" % (pkg["package"], pkg["version"]))
    ensure_text = "\n".join(ensure_lines) + "\n"

    pear_log("    cipd ensure ->")
    for line in ensure_lines[2:]:
        pear_log("      %s" % line)
    if dry_run:
        return True

    os.makedirs(abs_path, exist_ok=True)
    ensure_file = os.path.join(abs_path, ".pear_ensure")
    with open(ensure_file, "w") as fh:
        fh.write(ensure_text)
    try:
        env = dict(os.environ)
        env["PATH"] = PEAR_DEPOT + os.pathsep + env.get("PATH", "")
        res = subprocess.run(
            [os.path.join(PEAR_DEPOT, "cipd"), "ensure",
             "-ensure-file", ensure_file, "-root", abs_path],
            capture_output=True, text=True, env=env, timeout=1800)
        if res.returncode != 0:
            pear_log("    CIPD FAILED rc=%d" % res.returncode)
            pear_log("    stdout: %s" % res.stdout[-800:])
            pear_log("    stderr: %s" % res.stderr[-800:])
            return False
        pear_log("    cipd OK")
        return True
    finally:
        if os.path.exists(ensure_file):
            os.remove(ensure_file)


def pear_fetch_gcs(dep_path, bucket, objects, dry_run):
    """Download (and extract) GCS objects into dep_path."""
    abs_path = os.path.join(PEAR_SRC, dep_path)
    ok = True
    for obj in objects:
        object_name = obj["object_name"]
        output_file = obj.get("output_file") or os.path.basename(object_name)
        url = "https://storage.googleapis.com/%s/%s" % (bucket, object_name)
        dest = os.path.join(abs_path, output_file)
        pear_log("    gcs %s -> %s" % (url, output_file))
        if dry_run:
            continue
        want = obj.get("sha256sum")
        if not want:
            pear_log("    REFUSED: missing sha256sum for %s" % output_file)
            ok = False
            continue
        os.makedirs(abs_path, exist_ok=True)
        src_real = os.path.realpath(PEAR_SRC)
        abs_real = os.path.realpath(abs_path)
        dest_real = os.path.realpath(dest)
        if not (abs_real == src_real or abs_real.startswith(src_real + os.sep)) or \
           not dest_real.startswith(abs_real + os.sep):
            pear_log("    REFUSED: output_file escapes dep_path (%s)" % output_file)
            ok = False
            continue
        os.makedirs(os.path.dirname(dest_real), exist_ok=True)
        tmp_dest = dest_real + ".part"
        try:
            ctx = ssl.create_default_context()
            ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            class _HttpsOnlyRedirect(urllib.request.HTTPRedirectHandler):
                def redirect_request(self, req, fp, code, msg, headers, newurl):
                    if not newurl.startswith("https://"):
                        raise ValueError("refusing non-HTTPS redirect: %s" % newurl)
                    return super().redirect_request(req, fp, code, msg, headers, newurl)
            opener = urllib.request.build_opener(
                _HttpsOnlyRedirect(), urllib.request.HTTPSHandler(context=ctx))
            with opener.open(url, timeout=120) as resp, \
                 open(tmp_dest, "wb") as out_fh:
                shutil.copyfileobj(resp, out_fh, length=1 << 20)
        except Exception as exc:  # noqa: BLE001
            pear_log("    GCS DOWNLOAD FAILED: %s" % exc)
            if os.path.exists(tmp_dest):
                os.remove(tmp_dest)
            ok = False
            continue
        h = hashlib.sha256()
        with open(tmp_dest, "rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        if h.hexdigest().lower() != want.lower():
            pear_log("    SHA256 MISMATCH (got %s want %s)"
                     % (h.hexdigest(), want))
            os.remove(tmp_dest)
            ok = False
            continue
        os.replace(tmp_dest, dest)
        # gclient extracts archives in place; enforce path-traversal protection.
        root_real = os.path.realpath(abs_path)
        try:
            if dest.endswith((".tar.gz", ".tgz", ".tar.xz", ".tar.bz2", ".tar")):
                with tarfile.open(dest) as tf:
                    if hasattr(tarfile, "data_filter"):
                        tf.extractall(abs_path, filter="data")
                    else:
                        for member in tf.getmembers():
                            target = os.path.realpath(os.path.join(root_real, member.name))
                            if target != root_real and not target.startswith(root_real + os.sep):
                                raise ValueError("unsafe tar member path: %s" % member.name)
                            if member.issym() or member.islnk():
                                link_target = os.path.realpath(
                                    os.path.join(os.path.dirname(target), member.linkname))
                                if link_target != root_real and not link_target.startswith(root_real + os.sep):
                                    raise ValueError("unsafe tar link target: %s" % member.linkname)
                        tf.extractall(abs_path)
                pear_log("    extracted tar")
            elif dest.endswith(".zip"):
                with zipfile.ZipFile(dest) as zf:
                    for info in zf.infolist():
                        if ((info.external_attr >> 16) & 0o170000) == 0o120000:
                            raise ValueError("unsafe zip symlink entry: %s" % info.filename)
                        target = os.path.realpath(os.path.join(root_real, info.filename))
                        if target != root_real and not target.startswith(root_real + os.sep):
                            raise ValueError("unsafe zip member path: %s" % info.filename)
                    zf.extractall(abs_path)
                pear_log("    extracted zip")
        except Exception as exc:  # noqa: BLE001
            pear_log("    EXTRACT FAILED: %s" % exc)
            ok = False
    return ok


def pear_fetch_git_pinned(dep_path, url_at_rev, dry_run):
    """Shallow-fetch exactly the pinned commit, and verify HEAD is that commit.

    DEPS pins every git dep to a full commit hash, so the hash is the authority:
    whatever the server returns must check out to precisely it.
    """
    url, _, rev = url_at_rev.rpartition("@")
    abs_path = os.path.join(PEAR_SRC, dep_path)
    pear_log("    git %s @ %s" % (url, rev))
    if dry_run:
        return True
    if not url.startswith("https://"):
        pear_log("    REFUSED: non-HTTPS git URL: %s" % url)
        return False
    if len(rev) != 40 or any(c not in "0123456789abcdef" for c in rev):
        pear_log("    REFUSED: pin is not a full commit hash")
        return False
    tmp = abs_path + ".pear-tmp"
    subprocess.run(["rm", "-rf", tmp], check=True)
    os.makedirs(tmp)
    try:
        git = lambda *a: subprocess.run(["git", "-C", tmp] + list(a), check=True,
                                        capture_output=True, text=True, timeout=1800)
        git("init", "-q")
        git("fetch", "-q", "--depth=1", url, rev)
        git("checkout", "-q", "FETCH_HEAD")
        head = git("rev-parse", "HEAD").stdout.strip()
        if head != rev:
            pear_log("    HEAD MISMATCH (got %s)" % head)
            return False
    except subprocess.CalledProcessError as exc:
        pear_log("    GIT FAILED: %s" % (exc.stderr or "")[-400:])
        return False
    if os.path.isdir(abs_path):
        os.rmdir(abs_path)  # only ever an empty placeholder: we checked for content
    os.rename(tmp, abs_path)
    pear_log("    git OK (HEAD verified)")
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--target-os", choices=("mac", "win"), default="mac")
    ap.add_argument("--fetch-git", action="store_true",
                    help="also fetch missing target-gated git deps at their pin")
    args = ap.parse_args()
    PEAR_VARS["checkout_mac"] = args.target_os == "mac"
    PEAR_VARS["checkout_win"] = args.target_os == "win"
    pear_log("target os: %s" % args.target_os)

    deps_file = os.path.join(PEAR_SRC, "DEPS")
    with open(deps_file) as fh:
        content = fh.read()

    parsed = gclient_eval.Parse(content, deps_file,
                                vars_override=None,
                                builtin_vars=PEAR_BUILTIN)

    # Full variable namespace: DEPS' own vars, then our overrides on top.
    variables = dict(parsed.get("vars", {}))
    variables.update(PEAR_BUILTIN)
    variables.update(PEAR_VARS)

    deps = parsed.get("deps", {})
    pear_log("DEPS declares %d entries" % len(deps))

    n_considered = n_fetched = n_present = n_failed = n_git_missing = 0

    for dep_key, dep_val in sorted(deps.items()):
        # NOTE: gclient_eval returns _NodeDict, NOT a plain dict, so an
        # isinstance(dep_val, dict) check silently skips every structured
        # entry. Duck-type on .get() instead.
        if not hasattr(dep_val, "get"):
            continue
        dep_type = dep_val.get("dep_type", "git")
        condition = dep_val.get("condition")
        if dep_type not in ("cipd", "gcs"):
            # Git deps are vendored in the tarball - unless gated on a platform
            # the tarball was not generated for. Report those; do not fetch.
            if (dep_type == "git" and condition
                    and "checkout_%s" % args.target_os in condition):
                try:
                    wanted = gclient_eval.EvaluateCondition(condition, variables)
                except Exception:  # noqa: BLE001
                    wanted = False
                rel = dep_key[len("src/"):] if dep_key.startswith("src/") else dep_key
                if wanted and not pear_dir_has_content(os.path.join(PEAR_SRC, rel)):
                    pear_log("  GIT MISSING %s  (condition: %s)" % (rel, condition))
                    if args.fetch_git and pear_fetch_git_pinned(
                            rel, dep_val.get("url", ""), args.dry_run):
                        n_fetched += 1
                    else:
                        n_git_missing += 1
            continue

        if condition:
            try:
                if not gclient_eval.EvaluateCondition(condition, variables):
                    continue
            except Exception as exc:  # noqa: BLE001
                pear_log("  ?? %s : condition %r not evaluable (%s), skipping"
                         % (dep_key, condition, exc))
                continue

        # Only care about things that are actually mac-relevant AND missing.
        rel = dep_key[len("src/"):] if dep_key.startswith("src/") else dep_key
        abs_path = os.path.join(PEAR_SRC, rel)

        n_considered += 1
        if pear_dir_has_content(abs_path):
            n_present += 1
            continue

        pear_log("")
        pear_log("  MISSING %s  (%s)" % (rel, dep_type))
        pear_log("    condition: %s" % condition)

        if dep_type == "cipd":
            good = pear_fetch_cipd(rel, dep_val.get("packages", []), args.dry_run)
        else:
            good = pear_fetch_gcs(rel, dep_val.get("bucket"),
                                  dep_val.get("objects", []), args.dry_run)
        if good:
            n_fetched += 1
        else:
            n_failed += 1

    pear_log("")
    pear_log("==================================================")
    pear_log("cipd/gcs deps matching our conditions : %d" % n_considered)
    pear_log("already present                       : %d" % n_present)
    pear_log("fetched                               : %d" % n_fetched)
    pear_log("failed                                : %d" % n_failed)
    pear_log("git deps missing (not fetched here)   : %d" % n_git_missing)
    pear_log("==================================================")
    return 1 if (n_failed or n_git_missing) else 0


if __name__ == "__main__":
    sys.exit(main())
