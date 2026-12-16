import importlib.util
import pathlib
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


if __name__ == '__main__':
    unittest.main()
