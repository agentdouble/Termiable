#!/usr/bin/env python3
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

RPC_DIR = Path(__file__).resolve().parent / "rpc"


class RemoteRPCSuite(unittest.TestCase):
    def run_rpc(self, script_name, args=None, stdin_bytes=b""):
        proc = subprocess.run(
            [sys.executable, str(RPC_DIR / script_name), *(args or [])],
            input=stdin_bytes,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        return proc

    def test_fs_rpc_create_read_write_and_list(self):
        with tempfile.TemporaryDirectory() as tmp:
            file_path = os.path.join(tmp, "note.txt")
            res = self.run_rpc("fs.py", ["create", file_path, ""])
            self.assertEqual(res.returncode, 0, res.stderr.decode())

            empty_sha = hashlib.sha256(b"").hexdigest()
            res = self.run_rpc("fs.py", ["write", file_path, empty_sha], stdin_bytes=b"hello modular")
            self.assertEqual(res.returncode, 0, res.stderr.decode())

            res = self.run_rpc("fs.py", ["read", file_path, ""])
            self.assertEqual(res.returncode, 0)
            self.assertEqual(res.stdout, b"hello modular")

            res = self.run_rpc("fs.py", ["list", tmp, ""])
            self.assertEqual(res.returncode, 0)
            items = json.loads(res.stdout.decode())
            self.assertEqual([i["name"] for i in items], ["note.txt"])

    def test_git_diff_rpc_status_and_stage(self):
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.check_call(["git", "-C", tmp, "init", "-b", "dev"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            file_path = os.path.join(tmp, "app.swift")
            Path(file_path).write_text("let x = 1\n", encoding="utf-8")
            subprocess.check_call(["git", "-C", tmp, "add", "app.swift"])
            subprocess.check_call(
                ["git", "-C", tmp, "-c", "user.name=Test", "-c", "user.email=t@e.invalid", "commit", "-m", "init"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            Path(file_path).write_text("let x = 2\n", encoding="utf-8")

            res = self.run_rpc(
                "git_diff.py",
                ["snapshot", tmp, ""],
                stdin_bytes=json.dumps({"directories": [tmp], "scope": "unstaged"}).encode(),
            )
            self.assertEqual(res.returncode, 0, res.stderr.decode())
            payload = json.loads(res.stdout.decode())
            self.assertEqual(payload["branch"], "dev")
            self.assertIn("app.swift", payload["diff"])


if __name__ == "__main__":
    unittest.main()
