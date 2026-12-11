#!/usr/bin/env python3
"""Developer-only packager. Portable releases do not require Python."""
import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import shutil
import tarfile
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
VERSION = "10.34.2"
TOOL_VERSION = "0.2.1"
PROJECT_SLUG = "download-diagnostics"
AZCOPY_LICENSE_URL = "https://raw.githubusercontent.com/Azure/azure-storage-azcopy/c3ca337678889b4c58b1e588eda4d15db0ddaf72/LICENSE"
AZCOPY_LICENSE_SHA256 = "e9ca6f8518c969a4d3bb98030581771975a90730a27d294123855c90a31eddcc"
AZURESPEED_LICENSE_SHA256 = "6031f185880bb760492d86187de183d706b9c1182a0363e52274c0fd5cb61389"
LICENSE_FILES = {
    "AZCOPY-LICENSE.txt": AZCOPY_LICENSE_SHA256,
    "AZURESPEED-LICENSE.txt": AZURESPEED_LICENSE_SHA256,
}
SOURCE_FILES = (
    "README.md", "CONTRIBUTING.md", "LICENSE", "THIRD_PARTY_NOTICES.md",
    "docs/user-guide.md", "docs/source-providers.md",
    "run.sh", "run.ps1", "Run-macOS.command", "Run-Windows.cmd",
)
ASSET_FILES = (
    "azure-regions.tsv", "azure-test-url.awk", "azure-test.ps1", "azure-test.sh",
    "diagnose-failure.ps1", "failure-messages.tsv", "network-findings.awk",
    "network-findings.ps1", "network-findings.tsv", "network-probe.awk",
    "network-probe.ps1", "network-probe.sh", "parse-azcopy.awk", "report.html",
    "self-test.ndjson", "terminal.ps1", "terminal.sh",
)
ASSETS = {
    "darwin-arm64": ("zip", "f00e3e51ac85ea260f7f1765904acdeff7e9ce0d14495fe619389ef697b69ae8"),
    "darwin-amd64": ("zip", "6b8c0bb95e6b1c7ea9b1e49a9302c41bf8183c067d8a8de11d3559335a471f68"),
    "linux-arm64": ("tar.gz", "feb9f59e8a7ce701d2ec9521b85176a243a095525bebab34d7bc240e76620fcc"),
    "linux-amd64": ("tar.gz", "36c875841adf5122fced85a1e6d2cf7ba6ea9a44897226bd4121609b57dd16b9"),
    "windows-arm64": ("zip", "faa356c03ac8996d977037fbcca9d81b4e859c695e26017117ac4f0b86e1f930"),
    "windows-amd64": ("zip", "7102d4451319f73cdc2722f3ba1d2b151003ab674fac39baa73116a15d7bf5ba"),
}


def sha256(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def install_file(source, target, mode):
    """Never truncate an executable that another process may be running."""
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(dir=target.parent, prefix=f".{target.name}.", delete=False) as output:
            temporary = Path(output.name)
            shutil.copyfileobj(source, output)
        if target.exists() and sha256(target) == sha256(temporary):
            return  # Rebuilding unchanged binaries must not touch their inode or mtime.
        temporary.chmod(mode)
        os.replace(temporary, target)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def build(platform):
    extension, expected = ASSETS[platform]
    filename = f"azcopy_{platform.replace('-', '_')}_{VERSION}.{extension}"
    url = f"https://github.com/Azure/azure-storage-azcopy/releases/download/v{VERSION}/{filename}"
    cache = ROOT / "vendor" / "downloads" / filename
    cache.parent.mkdir(parents=True, exist_ok=True)
    if not cache.exists() or sha256(cache) != expected:
        print(f"Downloading {platform}", flush=True)
        request = urllib.request.Request(url, headers={"User-Agent": PROJECT_SLUG + "-build"})
        with urllib.request.urlopen(request, timeout=120) as response, cache.open("wb") as dest:
            shutil.copyfileobj(response, dest)
    if sha256(cache) != expected:
        raise ValueError(f"SHA-256 mismatch for {platform}")
    vendor = ROOT / "vendor" / platform
    vendor.mkdir(parents=True, exist_ok=True)
    binary = "azcopy.exe" if platform.startswith("windows") else "azcopy"
    wanted = {binary, "NOTICE.txt"}
    # Extract only known files; never use paths supplied by an archive.
    if extension == "zip":
        with zipfile.ZipFile(cache) as archive:
            for entry in archive.infolist():
                name = Path(entry.filename).name
                if name in wanted:
                    with archive.open(entry) as source:
                        install_file(source, vendor / name, 0o755 if name == binary else 0o644)
    else:
        with tarfile.open(cache) as archive:
            for entry in archive.getmembers():
                name = Path(entry.name).name
                if entry.isfile() and name in wanted:
                    with archive.extractfile(entry) as source:
                        install_file(source, vendor / name, 0o755 if name == binary else 0o644)
    if not all((vendor / name).is_file() for name in wanted):
        raise ValueError(f"Expected binary or notices missing for {platform}")
    if (vendor / binary).stat().st_mode & 0o777 != 0o755:
        (vendor / binary).chmod(0o755)
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    stage = dist / "staging" / platform / PROJECT_SLUG
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir(parents=True)
    # Ship only reviewed project files; local URL files, reports, caches and
    # unrelated vendor files must never enter a public release archive.
    license_file = ROOT / "licenses" / "AZCOPY-LICENSE.txt"
    for name, license_hash in LICENSE_FILES.items():
        pinned_license = ROOT / "licenses" / name
        if not pinned_license.is_file() or sha256(pinned_license) != license_hash:
            raise ValueError(f"Pinned third-party license missing or changed: {name}")
    for name in SOURCE_FILES:
        destination = stage / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / name, destination)
    (stage / "assets").mkdir()
    for name in ASSET_FILES:
        shutil.copy2(ROOT / "assets" / name, stage / "assets" / name)
    shipped_vendor = stage / "vendor" / platform
    shipped_vendor.mkdir(parents=True)
    for name in sorted(wanted):
        shutil.copy2(vendor / name, shipped_vendor / name)
    shutil.copy2(license_file, shipped_vendor / "LICENSE.txt")
    (stage / "licenses").mkdir()
    for name in LICENSE_FILES:
        shutil.copy2(ROOT / "licenses" / name, stage / "licenses" / name)
    provenance = {"azcopy_version": VERSION, "platform": platform, "source_url": url,
                  "archive_sha256": expected, "binary_sha256": sha256(vendor / binary),
                  "notice_sha256": sha256(vendor / "NOTICE.txt"),
                  "license_source_url": AZCOPY_LICENSE_URL,
                  "license_sha256": AZCOPY_LICENSE_SHA256}
    (stage / "AZCOPY-PROVENANCE.json").write_text(json.dumps(provenance, indent=2) + "\n")
    output_base = dist / f"{PROJECT_SLUG}-{TOOL_VERSION}-{platform}"
    output = Path(shutil.make_archive(str(output_base), "gztar" if platform.startswith("linux") else "zip", stage.parent, stage.name))
    print(f"Built {output.name} ({output.stat().st_size / 1e6:.1f} MB)", flush=True)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platforms", nargs="*", help="Platforms to package; omitted means all six")
    args = parser.parse_args()
    platforms = args.platforms or list(ASSETS)
    if any(p not in ASSETS for p in platforms):
        parser.error("Platforms: " + ", ".join(ASSETS))
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        outputs = list(pool.map(build, platforms))
    checksums = ROOT / "dist" / "SHA256SUMS.txt"
    checksums.write_text("".join(f"{sha256(p)}  {p.name}\n" for p in sorted(outputs)))


if __name__ == "__main__":
    main()
