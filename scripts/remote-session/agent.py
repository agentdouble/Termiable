#!/usr/bin/env python3
"""Keep a real agent PTY and forward its terminal metadata through tmux."""
import errno
import fcntl
import os
import pty
import select
import shutil
import signal
import sys
import termios
import tty

ESC = b'\x1b'
STATUS_CAPABILITIES = ESC + b']7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x07'


class MetadataStream:
    def __init__(self, state_path=None, reply=None, in_tmux=True):
        self.pending = b''
        self.state = {}
        self.state_path = state_path
        self.reply = reply
        self.in_tmux = in_tmux

    def wrap(self, sequence):
        if self.in_tmux:
            return ESC + b'Ptmux;' + sequence.replace(ESC, ESC + ESC) + ESC + b'\\'
        return sequence

    def save(self):
        if not self.state_path:
            return
        temporary = self.state_path + '.tmp'
        with open(temporary, 'wb') as handle:
            handle.write(b''.join(self.state.values()))
        os.replace(temporary, self.state_path)

    def feed(self, data):
        self.pending += data
        output = bytearray()
        while self.pending:
            start = self.pending.find(ESC + b']')
            if start < 0:
                keep = 1 if self.pending.endswith(ESC) else 0
                output.extend(self.pending[:-keep] if keep else self.pending)
                self.pending = self.pending[-keep:] if keep else b''
                break
            output.extend(self.pending[:start])
            self.pending = self.pending[start:]
            endings = [(self.pending.find(b'\x07', 2), 1), (self.pending.find(ESC + b'\\', 2), 2)]
            endings = [(offset, length) for offset, length in endings if offset >= 0]
            if not endings:
                if len(self.pending) > 65536:
                    output.extend(self.pending)
                    self.pending = b''
                break
            end, length = min(endings)
            sequence, self.pending = self.pending[:end + length], self.pending[end + length:]
            payload = sequence[2:-length]
            code = payload.split(b';', 1)[0]
            if payload == b'7501;?':
                if self.reply is not None:
                    self.reply(STATUS_CAPABILITIES)
            elif code in (b'7501', b'0', b'2') or (code == b'777' and payload.startswith(b'777;termia;')):
                self.state[b'title' if code in (b'0', b'2') else code] = sequence
                self.save()
                output.extend(self.wrap(sequence))
            else:
                output.extend(sequence)
        return bytes(output)


def main():
    app, *arguments = sys.argv[1:]
    root = os.path.dirname(os.path.realpath(__file__))
    wrapper = os.path.join(root, 'bin')
    search = os.pathsep.join(p for p in os.environ.get('PATH', '').split(os.pathsep)
                             if os.path.realpath(p) != wrapper)
    executable = shutil.which(app, path=search)
    if not executable:
        raise SystemExit(app + ' is not installed on this machine.')
    if not os.isatty(0) or not os.isatty(1):
        os.execv(executable, [executable, *arguments])
    if app == 'codex':
        arguments = ['-c', 'tui.terminal_title=["app-name","thread"]', *arguments]
    elif app == 'claude':
        arguments = ['--plugin-dir', os.path.join(root, 'ClaudeCode'), *arguments]
    pid, descriptor = pty.fork()
    if pid == 0:
        os.execv(executable, [executable, *arguments])
    reply = (lambda data: os.write(descriptor, data)) if app == 'agy' else None
    stream = MetadataStream(os.environ.get('TERMISH_STATUS_PATH'), reply=reply, in_tmux=bool(os.environ.get('TMUX')))
    def resize(*_):
        try:
            size = fcntl.ioctl(0, termios.TIOCGWINSZ, b'\0' * 8)
            fcntl.ioctl(descriptor, termios.TIOCSWINSZ, size)
        except OSError:
            pass
    previous = termios.tcgetattr(0)
    resize()
    signal.signal(signal.SIGWINCH, resize)
    try:
        tty.setraw(0)
        while True:
            readable, _, _ = select.select([0, descriptor], [], [])
            if descriptor in readable:
                try:
                    chunk = os.read(descriptor, 65536)
                except OSError as error:
                    if error.errno == errno.EIO: break
                    raise
                if not chunk: break
                data = stream.feed(chunk)
                while data:
                    data = data[os.write(1, data):]
            if 0 in readable:
                data = os.read(0, 65536)
                if not data: break
                try:
                    while data:
                        data = data[os.write(descriptor, data):]
                except OSError as error:
                    if error.errno == errno.EIO: break
                    raise
    finally:
        signal.signal(signal.SIGWINCH, signal.SIG_DFL)
        termios.tcsetattr(0, termios.TCSADRAIN, previous)
        os.close(descriptor)
        stream.state = {}
        stream.save()
        for name in (b'codex', b'claude', b'claude-code', b'antigravity'):
            clear = ESC + b']7501;app=' + name + b':state=clear\x07'
            os.write(1, stream.wrap(clear))
    _, status = os.waitpid(pid, 0)
    return os.waitstatus_to_exitcode(status)


if __name__ == '__main__':
    sys.exit(main())
