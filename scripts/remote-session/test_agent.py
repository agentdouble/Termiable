import importlib.util
import os
import pathlib
import stat
import subprocess
import tempfile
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


if __name__ == '__main__':
    unittest.main()
