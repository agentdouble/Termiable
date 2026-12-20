import os, sys, json, hashlib, shutil, tempfile, subprocess, uuid
action, path, extra = sys.argv[1:]
path = os.path.abspath(os.path.expanduser(path))
limit = 10 * 1024 * 1024
def safe_is_dir(entry):
    try:
        return entry.is_dir()
    except OSError:
        return False
def list_entries(directory):
    with os.scandir(directory) as entries:
        return [{'path': e.path, 'name': e.name, 'directory': safe_is_dir(e), 'symbolicLink': e.is_symlink()}
                for e in entries if e.name not in ('.git', '.DS_Store')]
def read():
    if not os.path.isfile(path): raise RuntimeError('This item is not a regular file.')
    with open(path, 'rb') as f: data = f.read(limit + 1)
    if len(data) > limit: raise RuntimeError('This file is larger than 10 MB.')
    return data
try:
    if action == 'list':
        print(json.dumps(list_entries(path)))
    elif action == 'list-directories':
        listings = []
        for directory in json.load(sys.stdin):
            try:
                listings.append({'entries': list_entries(os.path.abspath(os.path.expanduser(directory)))})
            except OSError as error:
                listings.append({'error': str(error)})
        print(json.dumps(listings))
    elif action == 'read': sys.stdout.buffer.write(read())
    elif action == 'write':
        if hashlib.sha256(read()).hexdigest() != extra: raise RuntimeError('The file changed on disk. Your edits are kept; reopen the disk version before saving.')
        target = os.path.realpath(path)
        mode = os.stat(target).st_mode & 0o777
        fd, temporary = tempfile.mkstemp(dir=os.path.dirname(target))
        try:
            with os.fdopen(fd, 'wb') as f: f.write(sys.stdin.buffer.read())
            os.chmod(temporary, mode)
            os.replace(temporary, target)
        finally:
            if os.path.exists(temporary): os.unlink(temporary)
    elif action == 'mkdir': os.mkdir(path)
    elif action == 'create':
        with open(path, 'xb'): pass
    elif action == 'move':
        if os.path.lexists(extra):
            same_entry = False
            try:
                same_entry = os.path.samefile(path, extra)
            except OSError:
                same_entry = False
            if not same_entry:
                raise RuntimeError('The destination already exists.')
        os.rename(path, extra)
    elif action == 'trash':
        trash = os.path.expanduser('~/.local/share/Trash/files')
        os.makedirs(trash, mode=0o700, exist_ok=True)
        shutil.move(path, os.path.join(trash, os.path.basename(path) + '-' + uuid.uuid4().hex))
    elif action == 'roots':
        roots = []
        for pane in extra.split(','):
            result = subprocess.run(['tmux', '-L', 'termish', 'display-message', '-p', '-t', 'termish-' + pane, '#{pane_current_path}'], capture_output=True, text=True)
            value = result.stdout.strip() if result.returncode == 0 else path
            if value and value not in roots: roots.append(value)
        print(json.dumps(roots or [path]))
except Exception as error:
    print(str(error), file=sys.stderr)
    sys.exit(1)
