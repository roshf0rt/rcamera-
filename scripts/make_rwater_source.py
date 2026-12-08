#!/usr/bin/env python3
"""Create a Feather/AltStore source from the IPA that Xcode actually built."""

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import plistlib
import re
from urllib.parse import quote
import zipfile


def make_source(ipa: Path, repository: str, tag: str, asset_name: str, date: str | None = None) -> dict:
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise ValueError("Expected GitHub repository owner/name")
    if Path(asset_name).name != asset_name or not asset_name.endswith(".ipa"):
        raise ValueError("Expected a release asset filename ending in .ipa")
    with zipfile.ZipFile(ipa) as archive:
        infos = [name for name in archive.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", name)]
        if len(infos) != 1:
            raise ValueError("IPA must contain exactly one main application")
        info = plistlib.loads(archive.read(infos[0]))
        if info.get("CFBundleIdentifier") != "com.rcamera.rwater":
            raise ValueError("This IPA is not RWater")
        executable = info.get("CFBundleExecutable")
        binary = infos[0].removesuffix("Info.plist") + str(executable)
        if not executable or binary not in archive.namelist():
            raise ValueError("IPA has no application executable")
        if info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]:
            raise ValueError("Expected an iPhone device build, not a simulator build")
    version = info.get("CFBundleShortVersionString")
    if not isinstance(version, str) or not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise ValueError("IPA must have a numeric three-part marketing version")
    base = f"https://github.com/{repository}/releases/download/{quote(tag, safe='')}"
    source_url = f"{base}/rwater.json"
    icon_url = f"{base}/RWater.png"
    return {
        "name": "RWater",
        "identifier": "com.rcamera.rwater.source",
        "subtitle": "Underwater camera · automatic exposure and focus",
        "sourceURL": source_url,
        "iconURL": icon_url,
        "apps": [{
            "name": "RWater",
            "bundleIdentifier": info["CFBundleIdentifier"],
            "developerName": repository.split("/")[0],
            "subtitle": "Photo, video and seven LUTs for an underwater housing",
            "localizedDescription": "Automatic exposure and continuous autofocus, housing buttons, HEVC bitrate/FPS and Cinematic stabilization. Original photo/video capture, Natural Rec.709 video preview and a separate LUT editor: Natural, Clear, JaneSu, Velvet, Solstice, Film 03 and Sanda. Video LUT export is optional. Unsigned IPA: sign with your certificate in Feather.",
            "version": version,
            "versionDate": date or datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
            "downloadURL": f"{base}/{quote(asset_name, safe='')}",
            "size": ipa.stat().st_size,
            "iconURL": icon_url,
            "minOSVersion": info.get("MinimumOSVersion", "17.0"),
        }],
        "news": [],
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ipa", required=True, type=Path)
    parser.add_argument("--repository", required=True)
    parser.add_argument("--tag", default="rwater-latest")
    parser.add_argument("--asset-name", required=True)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    source = make_source(args.ipa, args.repository, args.tag, args.asset_name)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(source, ensure_ascii=False, indent=2) + "\n")
    print(f"RWater {source['apps'][0]['version']}: {source['apps'][0]['size']} bytes")


if __name__ == "__main__":
    main()
