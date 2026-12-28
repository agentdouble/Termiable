#!/usr/bin/env python3
"""Native CEF + independent PFA MemoryVault contract, with disposable app/profile.

Build the debug fixtures in both repositories first. No real vault, pairing,
Chrome profile, agent configuration or production application is accessed.
"""
import argparse
import http.server
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import threading
import time
import uuid


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pfa", type=Path, required=True)
    parser.add_argument("--app", type=Path)
    parser.add_argument("--leave-open", action="store_true")
    parser.add_argument("--navigation-preview", action="store_true")
    args = parser.parse_args()
    repo = Path(__file__).resolve().parent.parent
    root = Path(tempfile.mkdtemp(prefix="pfa-native-fixture-", dir="/tmp"))
    identifier = "com.agentdouble.mimpli.password-test." + uuid.uuid4().hex
    app = root / "Mimpli Passwords Fixture.app"
    profile = Path.home() / "Library/Application Support" / identifier
    report = root / "report.json"
    processes = []
    outside_hits = []

    class Outside(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_GET(self):
            outside_hits.append(self.path)
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(b"<title>Destination approved</title><h1>Destination approved</h1>")

    outside = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Outside)
    threading.Thread(target=outside.serve_forever, daemon=True).start()
    outside_origin = "http://127.0.0.1:" + str(outside.server_port)

    class Site(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_GET(self):
            if self.path == "/popup-redirect":
                self.send_response(302)
                self.send_header("Location", outside_origin + "/escaped-popup")
                self.end_headers()
                return
            if self.path == "/popup-ok":
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.end_headers()
                self.wfile.write(b"<title>Same-origin popup</title><h1>Popup fixture</h1>")
                return
            body = b'''<!doctype html><title>Native password fixture</title><h1>Test account</h1><form method="post" action="/account"><label>Identifiant<input name="username" autocomplete="username"></label><label>Password<input name="password" type="password" autocomplete="current-password"></label><button>Connexion fictive</button></form>'''
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            assert (b"fake-native-user" in body and b"fake-native-password" in body) or (b"fake-new-user" in body and b"fake-new-password" in body)
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            # Deliberately reflect dummy credentials; the agent must not see them.
            self.wfile.write(b"""<title>Session ouverte fake-native-password</title><h1>Session ouverte</h1><p>fake-native-user fake-native-password</p><label>Note<input id="note"></label><button onclick="document.querySelector('output').textContent='Applied: '+document.querySelector('input').value">Apply</button><output></output>""")

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    origin = "http://127.0.0.1:" + str(server.server_port)
    try:
        original = args.app or repo / "dist/Termiable Dev.app"
        subprocess.run(["cp", "-cR", str(original), str(app)], check=True)
        info_path = app / "Contents/Info.plist"
        info = plistlib.loads(info_path.read_bytes())
        info.update(CFBundleIdentifier=identifier, CFBundleName="Mimpli Passwords Fixture", CFBundleExecutable="MimpliPasswordsFixture")
        info_path.write_bytes(plistlib.dumps(info))
        (app / "Contents/MacOS/Termiable").unlink()
        shutil.copy2(repo / ".build/debug/MimpliPasswordsFixture", app / "Contents/MacOS/MimpliPasswordsFixture")
        for bundle in ["Mimpli_ChromiumBrowser.bundle", "Mimpli_AgentBrowserCore.bundle"]:
            destination = app / "Contents/Resources" / bundle
            shutil.rmtree(destination, ignore_errors=True)
            shutil.copytree(repo / ".build/debug" / bundle, destination)
        subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)
        with (root / "broker.log").open("wb") as log:
            processes.append(subprocess.Popen([str(args.pfa / ".build/debug/pfa-native-fixture"), str(root), origin], stdout=log, stderr=log))
        deadline = time.monotonic() + 10
        while not (root / "broker.sock").exists() and time.monotonic() < deadline:
            time.sleep(0.1)
        assert (root / "broker.sock").exists(), "MemoryVault fixture did not start"
        with (root / "application.log").open("wb") as log:
            command = [str(app / "Contents/MacOS/MimpliPasswordsFixture"), str(root / "broker.sock"), origin, str(report)]
            if args.navigation_preview:
                command.append("--navigation-preview")
            processes.append(subprocess.Popen(command, stdout=log, stderr=log))
        deadline = time.monotonic() + 60
        while not report.exists() and time.monotonic() < deadline:
            assert processes[-1].poll() is None, "CEF fixture terminated: " + str(root)
            time.sleep(0.1)
        assert report.exists(), "CEF fixture timed out: " + str(root)
        result = json.loads(report.read_text())
        print(json.dumps(dict(result, artifact=str(root)), indent=2), flush=True)
        assert result["ok"], "Native contract journey failed"
        assert not outside_hits, "Protected popup reached a foreign origin: " + repr(outside_hits)
        print("No foreign-origin requests from protected popups", flush=True)
        if args.leave_open:
            print("Visible fake account fixture. Create " + str(root / "stop") + " to finish.", flush=True)
            deadline = time.monotonic() + 600
            while not (root / "stop").exists() and time.monotonic() < deadline:
                time.sleep(0.2)
    finally:
        for process in reversed(processes):
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        # Helpers can outlive a force-terminated CEF fixture. Only this unique
        # profile's helper processes are matched.
        subprocess.run(["pkill", "-f", str(app / "Contents/Frameworks")], check=False)
        server.shutdown()
        outside.shutdown()
        shutil.rmtree(profile, ignore_errors=True)
        subprocess.run(["defaults", "delete", identifier], capture_output=True)


if __name__ == "__main__":
    main()
