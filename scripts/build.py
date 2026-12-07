#!/usr/bin/env python3
"""构建、签名并安装 Lucida · 明室（arm64 原生应用 + Lightroom 极薄桥接插件）。"""
import os
import pathlib
import plistlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
DIST = ROOT / "dist"
APP = DIST / "Lucida.app"
HELPER_APP = DIST / "LucidaPhotosHelper.app"
INSTALL_APP = pathlib.Path.home() / "Applications" / "Lucida.app"
INSTALL_HELPER_APP = pathlib.Path.home() / "Library/Application Support/Lucida/LucidaPhotosHelper.app"
INSTALL_PLUGIN = pathlib.Path.home() / "Library/Application Support/Adobe/Lightroom/Modules/Lucida.lrplugin"
SRC_PLUGIN = ROOT / "LightroomPlugin" / "Lucida.lrplugin"
VERSION = "1.0.5"
BUILD = "6"
BUNDLE_ID = os.environ.get("LUCIDA_BUNDLE_ID", "io.github.taolar.Lucida")
HELPER_BUNDLE_ID = "com.photofinish.NativePhotosHelper"
HELPER_CERT_FINGERPRINT = os.environ.get("LUCIDA_HELPER_CERT_SHA1", "").strip()


def run(args):
    subprocess.run(args, cwd=ROOT, check=True)


def has_helper_cert() -> bool:
    if not HELPER_CERT_FINGERPRINT:
        return False
    keychain = str(pathlib.Path.home() / "Library/Keychains/login.keychain-db")
    res = subprocess.run(
        ["security", "find-certificate", "-a", "-Z", "-c", "PhotoFinish Local Code Signing", keychain],
        capture_output=True,
        text=True,
    )
    return res.returncode == 0 and HELPER_CERT_FINGERPRINT.upper() in res.stdout.upper()


def build_photos_helper(bin_dir: pathlib.Path):
    if HELPER_APP.exists():
        shutil.rmtree(HELPER_APP)
    macos = HELPER_APP / "Contents/MacOS"
    macos.mkdir(parents=True)
    shutil.copy2(bin_dir / "LucidaPhotosHelper", macos / "LucidaPhotosHelper")

    helper_info = {
        "CFBundleIdentifier": HELPER_BUNDLE_ID,
        "CFBundleName": "Lucida Photos Helper",
        "CFBundleDisplayName": "Lucida Photos Helper",
        "CFBundleExecutable": "LucidaPhotosHelper",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": VERSION,
        "CFBundleVersion": BUILD,
        "LSMinimumSystemVersion": "14.0",
        "LSUIElement": True,
        "NSPrincipalClass": "NSApplication",
    }
    with (HELPER_APP / "Contents/Info.plist").open("wb") as f:
        plistlib.dump(helper_info, f)

    keychain = str(pathlib.Path.home() / "Library/Keychains/login.keychain-db")
    if has_helper_cert():
        req = f'identifier "{HELPER_BUNDLE_ID}" and certificate leaf = H"{HELPER_CERT_FINGERPRINT.lower()}"'
        run([
            "codesign", "--force", "--sign", HELPER_CERT_FINGERPRINT,
            "--keychain", keychain, "--timestamp=none",
            f"-r=designated => {req}",
            str(HELPER_APP),
        ])
        run(["codesign", "--verify", "--strict", f"-R={req}", str(HELPER_APP)])
    else:
        run([
            "codesign", "--force", "--sign", "-",
            "--identifier", HELPER_BUNDLE_ID,
            "--requirements", f'=designated => identifier "{HELPER_BUNDLE_ID}"',
            str(HELPER_APP),
        ])
        run(["codesign", "--verify", "--strict", str(HELPER_APP)])


def main():
    install_mode = "--install" in sys.argv
    run(["swift", "build", "-c", "release", "--arch", "arm64"])
    bin_dir = pathlib.Path(
        subprocess.check_output(
            ["swift", "build", "-c", "release", "--arch", "arm64", "--show-bin-path"],
            cwd=ROOT,
            text=True,
        ).strip()
    )

    DIST.mkdir(parents=True, exist_ok=True)
    if APP.exists():
        shutil.rmtree(APP)
    macos = APP / "Contents/MacOS"
    resources = APP / "Contents/Resources"
    macos.mkdir(parents=True)
    resources.mkdir()

    shutil.copy2(bin_dir / "Lucida", macos / "Lucida")

    info = {
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleName": "Lucida",
        "CFBundleDisplayName": "Lucida",
        "CFBundleExecutable": "Lucida",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": VERSION,
        "CFBundleVersion": BUILD,
        "CFBundleIconFile": "AppIcon",
        "LSMinimumSystemVersion": "14.0",
        "NSHighResolutionCapable": True,
        "NSPrincipalClass": "NSApplication",
        "NSPhotoLibraryUsageDescription": "用于在导入成片后，按拍摄日期正序自动归入苹果「照片」的 imports/YYYYMMDD-场次 相簿。",
        "NSPhotoLibraryAddUsageDescription": "用于将导出的摄影成片归入对应场次相簿。",
        "NSAppleEventsUsageDescription": "用于调用苹果「照片」独立批次导入与 Adobe Photoshop 后台无感显影。",
    }
    with (APP / "Contents/Info.plist").open("wb") as f:
        plistlib.dump(info, f)

    iconset = DIST / "AppIcon.iconset"
    run(["swift", str(ROOT / "scripts/generate-icon.swift"), str(iconset)])
    run(["iconutil", "-c", "icns", str(iconset), "-o", str(resources / "AppIcon.icns")])
    shutil.rmtree(iconset, ignore_errors=True)

    run([
        "codesign", "--force", "--sign", "-",
        "--identifier", BUNDLE_ID,
        "--requirements", f'=designated => identifier "{BUNDLE_ID}"',
        str(APP),
    ])
    run(["codesign", "--verify", "--deep", "--strict", str(APP)])
    build_photos_helper(bin_dir)

    archive = DIST / f"Lucida-{VERSION}-Mac.zip"
    if archive.exists():
        archive.unlink()
    run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(APP), str(archive)])

    if install_mode:
        INSTALL_APP.parent.mkdir(parents=True, exist_ok=True)
        if INSTALL_APP.exists():
            shutil.rmtree(INSTALL_APP)
        shutil.copytree(APP, INSTALL_APP, symlinks=True)
        run(["codesign", "--verify", "--deep", "--strict", str(INSTALL_APP)])

        INSTALL_HELPER_APP.parent.mkdir(parents=True, exist_ok=True)
        if INSTALL_HELPER_APP.exists():
            shutil.rmtree(INSTALL_HELPER_APP)
        shutil.copytree(HELPER_APP, INSTALL_HELPER_APP, symlinks=True)
        run(["codesign", "--verify", "--strict", str(INSTALL_HELPER_APP)])

        INSTALL_PLUGIN.parent.mkdir(parents=True, exist_ok=True)
        if INSTALL_PLUGIN.exists():
            shutil.rmtree(INSTALL_PLUGIN)
        shutil.copytree(SRC_PLUGIN, INSTALL_PLUGIN)
        print(f"INSTALLED_APP: {INSTALL_APP}")
        print(f"INSTALLED_HELPER: {INSTALL_HELPER_APP}")
        print(f"INSTALLED_PLUGIN: {INSTALL_PLUGIN}")

    print(f"BUILT_APP: {APP}\nBUILT_HELPER: {HELPER_APP}\nBUILT_ZIP: {archive}")


if __name__ == "__main__":
    main()
