"""Interactive macOS test. Run python3 Scripts/test_sparkle.py after Scripts/build-app.sh.

In a logged-in desktop session choose Install Update, then Install and Relaunch.
Quit the fixture before aborting. No production app, feed, signing identity or
Keychain entry is used. This exercises Sparkle installation, not Gatekeeper.
"""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
FRAMEWORK = ROOT / "build/Magic Mount.app/Contents/Frameworks/Sparkle.framework"


def run(*args):
    subprocess.run(args, check=True)


def exercise(root, feed, base):
    identifier = "local.magicmount.test.x" + uuid.uuid4().hex
    source = ROOT / "Sources/MagicMount/Updater.swift"
    driver = ROOT / "Scripts/SparkleTest.swift"
    binary = root / "SparkleTest"
    run("xcrun", "swiftc", "-parse-as-library", source, driver, "-F", FRAMEWORK.parent,
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        "-Xlinker", "-rpath", "-Xlinker", FRAMEWORK.parent, "-o", binary)
    key = root / "key"
    public = subprocess.check_output([binary, "--key", key], text=True).strip()

    def bundle(folder, build):
        app = folder / "Sparkle Test.app"
        contents = app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        run("ditto", binary, contents / "MacOS/SparkleTest")
        run("ditto", FRAMEWORK, contents / "Frameworks/Sparkle.framework")
        info = dict(CFBundleIdentifier=identifier, CFBundleExecutable="SparkleTest",
                    CFBundlePackageType="APPL", CFBundleName="Sparkle Test",
                    CFBundleVersion=str(build), CFBundleShortVersionString=f"1.0.{build}",
                    SUPublicEDKey=public, SUFeedURL=base + "/appcast.xml",
                    SUEnableAutomaticChecks=False,
                    NSAppTransportSecurity=dict(NSAllowsLocalNetworking=True))
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        run("codesign", "--force", "--sign", "-", app)
        return app

    installed = bundle(root, 1)
    candidate = bundle(root / "candidate", 2)
    archive = feed / "update.zip"
    run("ditto", "-c", "-k", "--keepParent", candidate, archive)
    signer = next((ROOT / ".build/artifacts").rglob("bin/sign_update"))
    signature = subprocess.check_output(
        [signer, "--ed-key-file", key, "-p", archive], text=True).strip()
    key.unlink()
    (feed / "appcast.xml").write_text(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel><title>Sparkle Test</title><item>
    <title>1.0.2</title>
    <sparkle:version>2</sparkle:version>
    <sparkle:shortVersionString>1.0.2</sparkle:shortVersionString>
    <enclosure url="{base}/update.zip" length="{archive.stat().st_size}"
               type="application/octet-stream" sparkle:edSignature="{signature}"/>
  </item></channel>
</rss>
""")
    print("Choose Install Update, then Install and Relaunch.", flush=True)
    run("open", "-n", installed)
    marker = root / "relaunched"
    deadline = time.monotonic() + 300
    while not marker.exists():
        if time.monotonic() >= deadline:
            raise TimeoutError("Build 2 did not relaunch within five minutes")
        time.sleep(0.5)
    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    if (info["CFBundleIdentifier"], info["CFBundleVersion"], info["CFBundleShortVersionString"]) != (
            identifier, "2", "1.0.2"):
        raise RuntimeError("Unexpected installed bundle")
    run("codesign", "--verify", "--deep", "--strict", installed)
    print("PASS: Sparkle installed and relaunched 1.0.2 (2) over 1.0.1 (1)")


def main():
    if sys.platform != "darwin" or not FRAMEWORK.is_dir():
        sys.exit("Requires macOS and an app built with Scripts/build-app.sh")
    with tempfile.TemporaryDirectory(prefix="sparkle-test-") as temp:
        root = Path(temp).resolve()
        feed = root / "feed"
        feed.mkdir()
        handler = partial(SimpleHTTPRequestHandler, directory=str(feed))
        with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                exercise(root, feed, f"http://127.0.0.1:{server.server_port}")
            finally:
                server.shutdown()


if __name__ == "__main__":
    main()
