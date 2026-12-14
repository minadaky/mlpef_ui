#!/usr/bin/env python3
"""Install the unmodified MLPerf Client release outside the UI sources."""

import argparse
import concurrent.futures
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import shutil
import sys
import tempfile
import urllib.request
import zipfile

MANIFEST_PATH = Path(__file__).resolve().parents[1] / "Sources/MLPerfRunner/Resources/runtime.json"
MANIFEST = json.loads(MANIFEST_PATH.read_text())
VERSION = MANIFEST["version"]
# Immutable source snapshot of the public v2.5 config catalog. Mac configs used
# for execution always come from the binary's own release archive instead.
CATALOG_REVISION = MANIFEST["catalogRevision"]
PREFIX = MANIFEST["catalogPrefix"]
ASSETS = MANIFEST["assets"]


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "MLPerfRunner-setup"})
    with urllib.request.urlopen(request, timeout=120) as response:
        return response.read()


def install(target, destination):
    destination.parent.mkdir(parents=True, exist_ok=True)
    if os.name == "posix":
        import fcntl
        with (destination.parent / f".{target}-install.lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise RuntimeError("Another installation is in progress. Wait, then retry.") from error
            _install(target, destination)
    else:
        _install(target, destination)


def _install(target, destination):
    if destination.exists():
        raise RuntimeError(f"{destination} already exists. Move it aside before reinstalling.")
    url = ASSETS[target]["url"]
    digest = ASSETS[target]["sha256"]
    asset = url.rsplit("/", 1)[-1]
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="mlperf-setup-", dir=destination.parent) as temp:
        stage = Path(temp)
        print(f"Downloading {asset}...", flush=True)
        archive = fetch(url)
        if hashlib.sha256(archive).hexdigest() != digest:
            raise RuntimeError("Release archive SHA-256 does not match the pinned GitHub digest.")
        runtime = stage / "runtime"
        runtime.mkdir()
        with zipfile.ZipFile(io.BytesIO(archive)) as bundle:
            for entry in bundle.infolist():
                path = Path(entry.filename)
                if path.is_absolute() or ".." in path.parts or "\\" in entry.filename:
                    raise RuntimeError(f"Unsafe archive path: {entry.filename}")
            bundle.extractall(runtime)

        executable = "mlperf-mac" if target == "macos" else "mlperf-windows.exe"
        if not (runtime / executable).is_file():
            raise RuntimeError(f"Release archive is missing {executable}.")
        (runtime / executable).chmod(0o755)
        packaged = sorted(
            str(p.relative_to(runtime)) for p in runtime.rglob("*.json")
            if p.parts[len(runtime.parts)] in ("llm", "agentic", "image-gen", "vlm")
        )
        if not packaged:
            raise RuntimeError("Release archive contains no runnable configurations.")

        print("Downloading the full upstream configuration catalog...", flush=True)
        tree_url = f"https://api.github.com/repos/mlcommons/mlperf_client/git/trees/{CATALOG_REVISION}?recursive=1"
        tree = json.loads(fetch(tree_url))
        if tree.get("truncated"):
            raise RuntimeError("GitHub returned an incomplete source tree.")
        entries = [
            item for item in tree["tree"]
            if item["type"] == "blob" and item["path"].startswith(PREFIX)
            and item["path"].endswith(".json")
        ]
        if not entries:
            raise RuntimeError("No configurations found in the pinned catalog.")
        catalog = runtime / "catalog"
        catalog.mkdir()

        def download_config(item):
            relative = Path(item["path"][len(PREFIX):])
            if relative.is_absolute() or ".." in relative.parts:
                raise RuntimeError("Unsafe catalog path.")
            content = fetch(
                f"https://raw.githubusercontent.com/mlcommons/mlperf_client/{CATALOG_REVISION}/{item['path']}"
            )
            blob = b"blob " + str(len(content)).encode() + b"\0" + content
            if hashlib.sha1(blob).hexdigest() != item["sha"]:
                raise RuntimeError(f"Catalog integrity check failed: {relative}")
            json.loads(content)
            output = catalog / relative
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_bytes(content)

        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(download_config, entries))
        # Preserve the exact bundled configs, even if the public tag has moved.
        for relative in packaged:
            output = catalog / relative
            output.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(runtime / relative, output)
        manifest = {
            "version": VERSION,
            "platform": target,
            "asset": url,
            "sha256": digest,
            "catalogRevision": CATALOG_REVISION,
            "packagedConfigs": packaged,
        }
        (runtime / "installation.json").write_text(json.dumps(manifest, indent=2) + "\n")
        os.rename(runtime, destination)
    print(f"Installed at {destination}\nModels and execution-provider dependencies download only when requested.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    default = "macos" if sys.platform == "darwin" else (
        "windows-arm64" if platform.machine().lower() in ("arm64", "aarch64") else "windows-x64"
    )
    parser.add_argument("--platform", choices=ASSETS, default=default)
    parser.add_argument("--destination", type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    default_destination = (
        Path.home() / "Library/Application Support/MLPerf Runner/Runtime" / VERSION / "macos"
        if args.platform == "macos"
        else root / ".runtime" / f"mlperf-{VERSION}" / args.platform
    )
    destination = args.destination or default_destination
    try:
        install(args.platform, destination.resolve())
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile) as error:
        print(f"Setup failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
