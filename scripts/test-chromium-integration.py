#!/usr/bin/env python3
"""Exercise the bundled browser through real MCP clients in a disposable app.

Uses a separate control discovery file, profile and encryption key. Live Dev,
stable and personal browser data stay independent. Test pages use loopback.
"""
import argparse
import base64
import concurrent.futures
import http.server
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import sqlite3
import struct
import subprocess
import tempfile
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parent.parent


def wait_for(check, description, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError("Timed out: " + description)


def pids(pattern):
    result = subprocess.run(["pgrep", "-f", pattern], capture_output=True, text=True)
    return [int(pid) for pid in result.stdout.split()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=ROOT / "dist/Termiable Dev.app")
    parser.add_argument("--arch", choices=["arm64", "x86_64"], default=os.uname().machine)
    options = parser.parse_args()
    original = options.app.resolve()
    assert plistlib.loads((original / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"] == "com.agentdouble.termish.dev"
    temporary = Path(tempfile.mkdtemp(prefix="mimpli-browser-e2e-"))
    identifier = "com.agentdouble.mimpli.browser-test." + uuid.uuid4().hex
    data = Path.home() / "Library/Application Support" / identifier
    app = temporary / "Mimpli Browser Test.app"
    control_configuration = temporary / "control.json"
    project = temporary / "fixture"
    project.mkdir()
    download_name = "mimpli-browser-check-" + uuid.uuid4().hex + ".txt"
    download = Path.home() / "Downloads" / download_name
    cookie = "mimpli_check_" + uuid.uuid4().hex
    cookie_value = uuid.uuid4().hex
    session_cookie = cookie + "_session"
    application = None
    server = None
    log = (temporary / "application.log").open("wb")

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/download":
                self.send_response(200)
                self.send_header("Content-Disposition", 'attachment; filename="' + download_name + '"')
                self.end_headers()
                self.wfile.write(b"Mimpli browser integration download\n")
                return
            if self.path == "/popup":
                content = """<title>Popup check</title><h1>Popup check</h1><p id="opener"></p><button onclick="opener.document.querySelector('#result').textContent='Popup linked'; window.close()">Complete popup</button><script>document.querySelector('#opener').textContent=opener?'Opener connected':'Missing opener'</script>"""
            elif self.path == "/second":
                content = "<title>Second page</title><h1>Second page</h1>"
            elif self.path == "/persist":
                content = "<title>Persistence check</title><h1>Persistence check</h1><script>document.write(document.cookie)</script>"
            else:
                content = """<title>Mimpli browser check</title><style>body{font:18px system-ui;padding:32px}input,button,a{font-size:18px;margin:10px}</style><h1>Mimpli browser check</h1><label>Name <input aria-label="Name"></label><button onclick="document.querySelector('#result').textContent='Hello '+document.querySelector('input').value">Apply</button><p id="result">Waiting</p><a href="/second">Second page</a><button onclick="window.open('/popup','checkPopup')">Open popup</button><button onclick="setTimeout(()=>window.open('/popup','delayedPopup'),800)">Delayed popup</button><button onclick="document.querySelector('#result').textContent=confirm('Confirm check')?'Confirmed':'Cancelled'">Confirm dialog</button><a href="/download" download>Download check</a><div style="height:1400px"></div><h2>Bottom reached</h2>"""
                content += "<script>document.cookie='" + cookie + "=" + cookie_value + "; max-age=3600; path=/'; document.cookie='" + session_cookie + "=" + cookie_value + "_session; path=/'</script>"
            body = content.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html;charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    try:
        subprocess.run(["cp", "-cR", str(original), str(app)], check=True)
        info = app / "Contents/Info.plist"
        metadata = plistlib.loads(info.read_bytes())
        metadata.update(CFBundleIdentifier=identifier, CFBundleName="Mimpli Browser Test")
        info.write_bytes(plistlib.dumps(metadata))
        subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True, stderr=log)
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        url = "http://127.0.0.1:" + str(server.server_port)
        executable = app / "Contents/MacOS/Termiable"
        control = app / "Contents/MacOS/MimpliControl"
        browser = app / "Contents/MacOS/MimpliBrowser"

        def state():
            response = subprocess.run([str(control), "--config", str(control_configuration), "state", "--full"], capture_output=True, text=True)
            if response.returncode:
                return None
            result = json.loads(response.stdout)
            return result if result["app"] == "Mimpli Browser Test" else None

        def launch():
            environment = os.environ | {"MIMPLI_TEST_CONTROL_CONFIG": str(control_configuration)}
            process = subprocess.Popen(["arch", "-" + options.arch, str(executable), "-agentBrowserEnabled", "YES", "-projectsRoot", str(project)], stdin=subprocess.DEVNULL, stdout=log, stderr=log, env=environment)
            wait_for(state, "test application startup")
            return process

        def cli(action, **arguments):
            result = subprocess.run([str(control), "--config", str(control_configuration), "call", action, json.dumps(arguments)], capture_output=True, text=True, check=True)
            return json.loads(result.stdout)

        def raw(owner, tool, **arguments):
            config = data / "AgentBrowser/Sessions" / (owner + ".json")
            request = dict(jsonrpc="2.0", id=1, method="tools/call", params=dict(name=tool, arguments=arguments))
            result = subprocess.run([str(browser), "mcp", "--config", str(config)], input=json.dumps(request) + "\n", capture_output=True, text=True, check=True, timeout=40)
            return json.loads(result.stdout)["result"]

        def call(owner, tool, **arguments):
            result = raw(owner, tool, **arguments)
            assert not result.get("isError"), result
            content = result["content"][0]
            return content if content["type"] == "image" else json.loads(content["text"])

        def read(owner, tab, text=None):
            last = {}
            def ready():
                nonlocal last
                last = call(owner, "browser_read", tab=tab)
                return last if (text is None or text in last.get("text", "")) else None
            try:
                return wait_for(ready, "page content: " + str(text))
            except AssertionError as error:
                raise AssertionError(str(error) + "; last page: " + json.dumps(last)) from error

        def click(owner, tab, name):
            ref = next(element["ref"] for element in read(owner, tab)["elements"] if element["name"] == name)
            return call(owner, "browser_click", tab=tab, ref=ref)

        application = launch()
        attached = cli("project_attach", path=str(project))
        first = cli("session_create", project_id=attached["id"], name="Browser A")
        second = cli("session_create", project_id=attached["id"], name="Browser B")
        a, b = first["pane_id"], second["pane_id"]
        selection = state()["selection"]
        assert not pids(re.escape(str(app / "Contents/Frameworks")) + ".*MimpliChromiumHelper"), "Chromium started before its first tab"
        tab = call(a, "browser_open", url=url + "/")["id"]
        page = read(a, tab, "Mimpli browser check")
        field = next(element["ref"] for element in page["elements"] if element["name"] == "Name")
        call(a, "browser_fill", tab=tab, ref=field, value="Fixture")
        assert next(element for element in read(a, tab)["elements"] if element["name"] == "Name")["focused"]
        call(a, "browser_key", tab=tab, key="Tab")
        assert next(element for element in read(a, tab)["elements"] if element["name"] == "Apply")["focused"]
        click(a, tab, "Apply")
        read(a, tab, "Hello Fixture")
        assert state()["selection"] == selection, "Agent took the user's selection"
        assert call(b, "browser_tabs") == []
        assert raw(b, "browser_read", tab=tab).get("isError")
        other = call(b, "browser_open", url=url + "/second")["id"]
        read(b, other, "Second page")
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda pair: call(pair[0], "browser_tabs"), [(a, tab), (b, other)]))
        assert [item[0]["id"] for item in results] == [tab, other]
        print("PASS MCP, background input, concurrent agents and ownership", flush=True)
        png = base64.b64decode(call(a, "browser_screenshot", tab=tab)["data"])
        assert png.startswith(b"\x89PNG") and min(struct.unpack(">II", png[16:24])) > 100
        click(a, tab, "Open popup")
        popup = wait_for(lambda: next((item["id"] for item in call(a, "browser_tabs") if item["id"] != tab), None), "owned popup")
        read(a, popup, "Opener connected")
        click(a, popup, "Complete popup")
        read(a, tab, "Popup linked")
        wait_for(lambda: len(call(a, "browser_tabs")) == 1, "popup closed")
        assert state()["selection"] == selection
        # The popup arrives after its initiating MCP call has returned. A page
        # parked in the main window must still leave the user's selection alone.
        click(a, tab, "Delayed popup")
        delayed = wait_for(lambda: next((item["id"] for item in call(a, "browser_tabs") if item["id"] != tab), None), "delayed background popup")
        read(a, delayed, "Opener connected")
        assert state()["selection"] == selection, "Background popup took the user's selection"
        call(a, "browser_close", tab=delayed)
        cli("tab_move", tab_id=tab, target_tab_id=a, position="right")
        cli("select", kind="pane", id=a)
        def current_session():
            project_state = next(item for item in state()["projects"] if item["id"] == attached["id"])
            return next(item for item in project_state["sessions"] if item["id"] == first["id"])

        assert current_session()["selected_tab_id"] == a, "The terminal must be selected next to Chrome"
        click(a, tab, "Delayed popup")
        delayed = wait_for(lambda: next((item["id"] for item in call(a, "browser_tabs") if item["id"] != tab), None), "popup from visible unfocused Chrome")
        read(a, delayed, "Opener connected")
        assert current_session()["selected_tab_id"] == a, "A delayed popup took the terminal selection"
        call(a, "browser_close", tab=delayed)
        dialog_started = time.monotonic()
        result = click(a, tab, "Confirm dialog")
        assert time.monotonic() - dialog_started < 5, "A click waited for the JavaScript dialog instead of returning it"
        assert "dialog" in result
        assert current_session()["selected_tab_id"] == a
        cli("terminal_send", pane_id=a, text="printf '%s%s\\n' mimpli-terminal- ready", submit=True)
        wait_for(lambda: "mimpli-terminal-ready" in cli("terminal_read", pane_id=a, lines=120)["text"],
                 "terminal input while an agent dialog is pending in visible Chrome")
        call(a, "browser_dialog", tab=tab, accept=True)
        read(a, tab, "Confirmed")
        click(a, tab, "Download check")
        wait_for(lambda: download.exists() and download.read_bytes() == b"Mimpli browser integration download\n", "completed download")
        call(a, "browser_scroll", tab=tab, direction="down")
        call(a, "browser_key", tab=tab, key="Home")
        call(a, "browser_navigate", tab=tab, url=url + "/second")
        read(a, tab, "Second page")
        print("PASS screenshot, linked popup, dialogs, download, scroll and navigation", flush=True)
        call(a, "browser_navigate", tab=tab, url=url + "/persist")
        read(a, tab, cookie_value)
        cli("select", kind="tab", id=tab)
        cli("tab_move", tab_id=tab, target_tab_id=a, position="right")
        arranged = next(item for item in state()["projects"] if item["id"] == attached["id"])["sessions"][0]
        assert len(arranged["dock_groups"]) == 2
        read(a, tab, cookie_value)
        cli("tab_move", tab_id=tab, target_tab_id=a, position="bottom")
        arranged_groups = next(item for item in state()["projects"] if item["id"] == attached["id"])["sessions"][0]["dock_groups"]
        old = application
        os.kill(old.pid, signal.SIGTERM)
        old.wait(timeout=15)
        databases = list(data.rglob("Cookies"))
        assert databases, "Chromium did not create its cookie store"
        for database in databases:
            with sqlite3.connect(database) as connection:
                rows = connection.execute("SELECT length(value), length(encrypted_value), is_persistent FROM cookies WHERE name IN (?,?) ORDER BY is_persistent", (cookie, session_cookie)).fetchall()
                assert len(rows) == 2 and all(row[0] == 0 and row[1] > 0 for row in rows), "Cookie store lengths/persistence: " + repr(rows)
                assert [row[2] for row in rows] == [0, 1]
        print("PASS persistent and session cookies encrypted on disk", flush=True)
        application = launch()
        restored = next(item for item in state()["projects"] if item["id"] == attached["id"])["sessions"][0]
        assert restored["selected_tab_id"] == tab
        assert restored["dock_groups"] == arranged_groups, "Restart changed the saved tab groups"
        assert not any(pane["running"] for item in restored["tabs"] for pane in item["panes"]), "Chrome restoration started a shell"
        cli("select", kind="pane", id=a)
        cli("select", kind="tab", id=tab)
        read(a, tab, cookie_value + "_session")
        assert [item["id"] for item in call(a, "browser_tabs")] == [tab]
        call(a, "browser_close", tab=tab)
        assert call(a, "browser_tabs") == [] and state()
        cli("remove", kind="project", id=attached["id"])
        os.kill(application.pid, signal.SIGTERM)
        application.wait(timeout=15)
        application = None
        wait_for(lambda: not pids(re.escape(str(app / "Contents/Frameworks")) + ".*MimpliChromiumHelper"), "all Chromium helpers exited")
        print("PASS encrypted cookies, saved ownership, lazy terminals, tab close and process shutdown", flush=True)
        print("All embedded Chromium integration checks passed.", flush=True)
    finally:
        if application is not None and application.poll() is None:
            application.send_signal(signal.SIGTERM)
            application.wait(timeout=15)
        if server:
            server.shutdown()
        log.close()
        shutil.copy2(temporary / "application.log", "/tmp/mimpli-chromium-e2e-application.log")
        if download.exists():
            download.unlink()
        cef_log = data / "AgentBrowser/EmbeddedChrome/chromium.log"
        if cef_log.exists(): shutil.copy2(cef_log, "/tmp/mimpli-chromium-e2e-cef.log")
        shutil.rmtree(data, ignore_errors=True)
        subprocess.run(["security", "delete-generic-password", "-s", identifier + ".chromium.safe-storage", "-a", identifier], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        subprocess.run(["defaults", "delete", identifier], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        shutil.rmtree(temporary)


if __name__ == "__main__":
    main()
