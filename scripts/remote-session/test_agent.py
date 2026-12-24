import fcntl
import importlib.util
import os
import pathlib
import pty
import select
import shutil
import stat
import struct
import subprocess
import tempfile
import termios
import time
import unittest

spec = importlib.util.spec_from_file_location('agent_bridge', pathlib.Path(__file__).with_name('agent.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class MetadataTests(unittest.TestCase):
    def test_split_sequences_are_forwarded_and_saved_for_reconnection(self):
        with tempfile.TemporaryDirectory() as root:
            path = pathlib.Path(root) / 'status'
            stream = module.MetadataStream(str(path))
            sequence = b'\x1b]7501;app=codex:state=working\x07'
            output = b''.join(stream.feed(bytes([byte])) for byte in b'hello' + sequence + b'world')
            self.assertEqual(output, b'hello\x1bPtmux;\x1b' + sequence + b'\x1b\\world')
            self.assertEqual(path.read_bytes(), sequence)

    def test_st_terminated_titles_and_unrelated_osc(self):
        stream = module.MetadataStream()
        title = b'\x1b]0;codex | Remote project\x1b\\'
        unrelated = b'\x1b]8;;https://example.com\x07'
        output = stream.feed(title + unrelated)
        self.assertTrue(output.startswith(b'\x1bPtmux;'))
        self.assertTrue(output.endswith(unrelated))
        self.assertEqual(stream.state[b'title'], title)

    def test_agy_capabilities_are_answered_inside_tmux_and_not_replayed(self):
        replies = []
        stream = module.MetadataStream(reply=replies.append)
        query = b'\x1b]7501;?\x1b\\'
        output = b''.join(stream.feed(bytes([byte])) for byte in query)
        self.assertEqual(output, b'')
        self.assertEqual(replies, [module.STATUS_CAPABILITIES])
        self.assertEqual(stream.state, {})
        status = b'\x1b]7501;state=idle:app=antigravity\x07'
        self.assertEqual(stream.feed(status), b'\x1bPtmux;\x1b' + status + b'\x1b\\')
        self.assertEqual(stream.state[b'7501'], status)

    def test_plain_output_does_not_accumulate(self):
        stream = module.MetadataStream()
        data = b'x' * 100000
        self.assertEqual(stream.feed(data), data)
        self.assertEqual(stream.pending, b'')

    def test_query_without_reply_and_non_termia_777_are_not_saved(self):
        stream = module.MetadataStream(reply=None)
        self.assertEqual(stream.feed(b'\x1b]7501;?\x07'), b'')
        self.assertEqual(stream.state, {})
        notify = b'\x1b]777;notify;Title;Body\x07'
        self.assertEqual(stream.feed(notify), notify)
        self.assertEqual(stream.state, {})
        termia = b'\x1b]777;termia;app=claude:state=working\x07'
        self.assertEqual(stream.feed(termia), b'\x1bPtmux;\x1b' + termia + b'\x1b\\')
        self.assertEqual(stream.state[b'777'], termia)
        # Non-tmux mode passes through without tmux wrapping
        plain_stream = module.MetadataStream(in_tmux=False)
        self.assertEqual(plain_stream.feed(termia), termia)


class SessionScriptTests(unittest.TestCase):
    def _run_session_with_fake_tmux(self, has_session_after_attach: bool, attach_exit: int = 0) -> int:
        script = pathlib.Path(__file__).with_name('session.sh')
        with tempfile.TemporaryDirectory() as root:
            root_path = pathlib.Path(root)
            fake_bin = root_path / 'bin'
            fake_bin.mkdir()
            state_file = root_path / 'attached'
            fake_tmux = fake_bin / 'tmux'
            after_code = '0' if has_session_after_attach else '1'
            fake_tmux.write_text(
                f"""#!/bin/sh
# Skip -L termish (and optional -f /dev/null)
while [ $# -gt 0 ]; do
    case "$1" in
        -L|-f) shift 2 ;;
        *) break ;;
    esac
done
cmd="$1"
case "$cmd" in
    has-session)
        if [ -f "{state_file}" ]; then exit {after_code}; fi
        exit 0
        ;;
    set-option|bind-key)
        exit 0
        ;;
    attach-session)
        touch "{state_file}"
        exit {attach_exit}
        ;;
    *)
        exit 0
        ;;
esac
""",
                encoding='utf-8',
            )
            fake_tmux.chmod(stat.S_IRWXU)
            env = os.environ.copy()
            env['HOME'] = str(root_path)
            env['PATH'] = f"{fake_bin}:{env.get('PATH', '')}"
            proc = subprocess.run(
                ['/bin/sh', str(script), 'pane-1234', str(root_path)],
                env=env,
                capture_output=True,
                check=False,
            )
            return proc.returncode

    def test_session_returns_75_when_tmux_still_alive_after_clean_detach(self):
        self.assertEqual(self._run_session_with_fake_tmux(has_session_after_attach=True, attach_exit=0), 75)

    def test_session_returns_0_when_tmux_ended_cleanly(self):
        self.assertEqual(self._run_session_with_fake_tmux(has_session_after_attach=False, attach_exit=0), 0)

    def test_session_preserves_nonzero_attach_exit_status(self):
        self.assertEqual(self._run_session_with_fake_tmux(has_session_after_attach=True, attach_exit=129), 129)

    def test_session_configures_real_tmux_wheel_scrolling_and_history_limit(self):
        real_tmux = shutil.which('tmux')
        if not real_tmux:
            self.skipTest('tmux not installed')

        script_dir = pathlib.Path(__file__).parent
        script = script_dir / 'session.sh'
        socket_name = f'termish-test-{os.getpid()}'
        pane_id = 'scrolltest'
        session_name = f'termish-{pane_id}'

        def run_tmux(*args: str) -> subprocess.CompletedProcess:
            return subprocess.run([real_tmux, '-L', socket_name, *args], capture_output=True, text=True)

        with tempfile.TemporaryDirectory() as root:
            root_path = pathlib.Path(root)
            ssh_root = root_path / '.local' / 'share' / 'termish' / 'ssh-v1'
            ssh_root.mkdir(parents=True)
            # Minimal shell script so the pane starts /bin/sh directly inside the temp HOME.
            shell_sh = ssh_root / 'shell.sh'
            shell_sh.write_text('#!/bin/sh\nexec /bin/sh\n', encoding='utf-8')
            shell_sh.chmod(stat.S_IRWXU)

            # Shim tmux to redirect `-L termish` to an isolated test socket while running real tmux.
            shim_bin = root_path / 'bin'
            shim_bin.mkdir()
            tmux_shim = shim_bin / 'tmux'
            tmux_shim.write_text(
                f"""#!/bin/sh
if [ "${{1:-}}" = "-L" ] && [ "${{2:-}}" = "termish" ]; then
    shift 2
    exec "{real_tmux}" -L "{socket_name}" "$@"
fi
exec "{real_tmux}" "$@"
""",
                encoding='utf-8',
            )
            tmux_shim.chmod(stat.S_IRWXU)

            env = os.environ.copy()
            env['HOME'] = str(root_path)
            env['PATH'] = f"{shim_bin}:{env.get('PATH', '')}"
            env['TERM'] = 'xterm-256color'

            master, slave = pty.openpty()
            proc = None
            try:
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 20, 80, 0, 0))
                proc = subprocess.Popen(
                    ['/bin/sh', str(script), pane_id, str(root_path)],
                    stdin=slave,
                    stdout=slave,
                    stderr=slave,
                    env=env,
                    close_fds=True,
                )
                os.close(slave)
                slave = -1

                # Wait for session.sh to create and attach the tmux session.
                deadline = time.monotonic() + 5.0
                while time.monotonic() < deadline:
                    if run_tmux('has-session', '-t', session_name).returncode == 0:
                        attached = run_tmux('display-message', '-p', '-t', session_name, '#{session_attached}').stdout.strip()
                        if attached == '1':
                            break
                    time.sleep(0.05)

                # Verify copy-mode and copy-mode-vi wheel bindings are compound commands, not bare select-pane.
                for table in ('copy-mode', 'copy-mode-vi'):
                    keys = run_tmux('list-keys', '-T', table).stdout
                    self.assertRegex(keys, r'WheelUpPane\s+select-pane \\; send-keys -X -N 1 scroll-up')
                    self.assertRegex(keys, r'WheelDownPane\s+select-pane \\; send-keys -X -N 1 scroll-down')

                # Verify the created pane inherited history-limit 10000.
                limit = run_tmux('list-panes', '-t', session_name, '-F', '#{history_limit}').stdout.strip()
                self.assertEqual(limit, '10000')

                # Produce scrollback lines in the pane.
                run_tmux('send-keys', '-t', session_name, 'i=1; while [ $i -le 80 ]; do echo LINE_$i; i=$((i+1)); done', 'Enter')
                deadline = time.monotonic() + 5.0
                while time.monotonic() < deadline:
                    while select.select([master], [], [], 0.02)[0]:
                        os.read(master, 65536)
                    hist = int(run_tmux('list-panes', '-t', session_name, '-F', '#{history_size}').stdout.strip() or '0')
                    if hist >= 50:
                        break
                    time.sleep(0.05)
                self.assertGreaterEqual(hist, 50)

                # Send 5 SGR wheel-up events: 1st enters copy-mode, next 4 scroll up 1 line each.
                for _ in range(5):
                    os.write(master, b'\x1b[<64;5;5M')
                    time.sleep(0.03)
                time.sleep(0.15)
                state_up = run_tmux('display-message', '-p', '-t', session_name, '#{pane_in_mode}:#{scroll_position}').stdout.strip()
                self.assertEqual(state_up, '1:4')

                # Send 2 SGR wheel-down events: scroll back down 2 lines.
                for _ in range(2):
                    os.write(master, b'\x1b[<65;5;5M')
                    time.sleep(0.03)
                time.sleep(0.15)
                state_down = run_tmux('display-message', '-p', '-t', session_name, '#{pane_in_mode}:#{scroll_position}').stdout.strip()
                self.assertEqual(state_down, '1:2')

                # Send 4 more wheel-down events: reaches bottom and exits copy-mode.
                for _ in range(4):
                    os.write(master, b'\x1b[<65;5;5M')
                    time.sleep(0.03)
                time.sleep(0.15)
                in_mode = run_tmux('display-message', '-p', '-t', session_name, '#{pane_in_mode}').stdout.strip()
                self.assertEqual(in_mode, '0')
            finally:
                if proc is not None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                if slave >= 0:
                    os.close(slave)
                os.close(master)
                run_tmux('kill-server')


if __name__ == '__main__':
    unittest.main()
