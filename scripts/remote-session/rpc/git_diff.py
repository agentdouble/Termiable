import base64, json, os, shutil, subprocess, sys, threading, uuid

action, repo_root, extra = sys.argv[1:]
base_env = {k: v for k, v in os.environ.items() if k not in (
    'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR',
    'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_PREFIX'
)}
base_env['GIT_TERMINAL_PROMPT'] = '0'

def run_git(cwd, args, optional_locks=False, max_bytes=None):
    env = dict(base_env)
    if not optional_locks:
        env['GIT_OPTIONAL_LOCKS'] = '0'
    proc = subprocess.Popen(['git', '-C', cwd] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    err_chunks = []
    def drain_stderr():
        try:
            while True:
                c = proc.stderr.read(65536)
                if not c:
                    break
                if sum(len(x) for x in err_chunks) < 2 * 1024 * 1024:
                    err_chunks.append(c)
        except Exception:
            pass
    stderr_thread = threading.Thread(target=drain_stderr, daemon=True)
    stderr_thread.start()
    chunks = []
    total = 0
    truncated = False
    try:
        while True:
            chunk = proc.stdout.read(65536)
            if not chunk:
                break
            if max_bytes is not None and total + len(chunk) > max_bytes:
                rem = max_bytes - total
                if rem > 0:
                    chunks.append(chunk[:rem])
                truncated = True
                proc.terminate()
                break
            chunks.append(chunk)
            total += len(chunk)
    finally:
        try:
            proc.stdout.close()
        except Exception:
            pass
    proc.wait()
    stderr_thread.join(timeout=2.0)
    return proc.returncode, b''.join(chunks), b''.join(err_chunks), truncated

try:
    if action == 'stage':
        code, _, err, _ = run_git(repo_root, ['add', '--', extra], optional_locks=True)
        if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git add failed')
    elif action == 'unstage':
        raw_in = sys.stdin.buffer.read()
        if raw_in:
            req = json.loads(raw_in.decode('utf-8'))
            has_head = bool(req.get('hasHead'))
            paths = [p for p in req.get('paths', []) if p]
        else:
            hh, path = extra.split('\n', 1)
            has_head = hh == '1'
            paths = [path]
        args = (['reset', 'HEAD', '--'] if has_head else ['rm', '--cached', '--']) + paths
        code, _, err, _ = run_git(repo_root, args, optional_locks=True)
        if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git unstage failed')
    elif action == 'discard':
        req = json.loads(sys.stdin.buffer.read().decode('utf-8'))
        path = req['path']; old_path = req.get('oldPath') or ''; status = req['status']; scope = req['scope']; has_head = req['hasHead'] == '1'
        full = os.path.join(repo_root, path)
        def move_trash():
            if os.path.lexists(full):
                trash = os.path.expanduser('~/.local/share/Trash/files')
                os.makedirs(trash, mode=0o700, exist_ok=True)
                shutil.move(full, os.path.join(trash, os.path.basename(full) + '-' + uuid.uuid4().hex))
        if status == 'untracked':
            move_trash()
        elif scope == 'staged':
            paths = [path] + ([old_path] if old_path and old_path != path else [])
            args = (['reset', 'HEAD', '--'] if has_head else ['rm', '--cached', '--']) + paths
            code, _, err, _ = run_git(repo_root, args, optional_locks=True)
            if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git unstage failed')
        elif scope == 'unstaged':
            code, _, err, _ = run_git(repo_root, ['checkout', '--', path], optional_locks=True)
            if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
        else:
            if old_path and old_path != path:
                paths = [path, old_path]
                args = (['reset', 'HEAD', '--'] if has_head else ['rm', '--cached', '--']) + paths
                run_git(repo_root, args, optional_locks=True)
                old_in_head = has_head and run_git(repo_root, ['cat-file', '-e', 'HEAD:' + old_path])[0] == 0
                if old_in_head:
                    code, _, err, _ = run_git(repo_root, ['checkout', 'HEAD', '--', old_path], optional_locks=True)
                    if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                new_in_head = has_head and run_git(repo_root, ['cat-file', '-e', 'HEAD:' + path])[0] == 0
                if new_in_head:
                    code, _, err, _ = run_git(repo_root, ['checkout', 'HEAD', '--', path], optional_locks=True)
                    if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                else:
                    move_trash()
            else:
                in_head = has_head and run_git(repo_root, ['cat-file', '-e', 'HEAD:' + path])[0] == 0
                if in_head:
                    code, _, err, _ = run_git(repo_root, ['checkout', 'HEAD', '--', path], optional_locks=True)
                    if code != 0: raise RuntimeError(err.decode('utf-8', 'replace').strip() or 'git checkout failed')
                else:
                    args = ['reset', 'HEAD', '--', path] if has_head else ['rm', '--cached', '--', path]
                    run_git(repo_root, args, optional_locks=True)
                    move_trash()
    elif action == 'snapshot':
        req = json.loads(sys.stdin.buffer.read().decode('utf-8'))
        dirs = []
        for pane in req.get('panes', []):
            res = subprocess.run(['tmux', '-L', 'termish', 'display-message', '-p', '-t', 'termish-' + pane, '#{pane_current_path}'], capture_output=True, text=True)
            value = res.stdout.strip() if res.returncode == 0 else ''
            if value and value not in dirs: dirs.append(value)
        for d in req.get('directories', []):
            expanded = os.path.abspath(os.path.expanduser(d))
            if expanded not in dirs: dirs.append(expanded)
        repos = []
        seen = set()
        for d in dirs:
            if not os.path.isdir(d): continue
            code, out, _, _ = run_git(d, ['rev-parse', '--show-toplevel', '--git-dir'])
            if code != 0: continue
            lines = [l for l in out.decode('utf-8', 'replace').splitlines() if l]
            if len(lines) < 2: continue
            root = lines[0]
            gdir = lines[1] if os.path.isabs(lines[1]) else os.path.normpath(os.path.join(d, lines[1]))
            if root in seen: continue
            seen.add(root)
            repos.append({'root': root, 'gitDir': gdir, 'name': os.path.basename(root) or root})
        pref = req.get('preferredRoot', '')
        active = next((r for r in repos if r['root'] == pref), repos[0] if repos else None)
        if not active:
            print(json.dumps({
                'searched': dirs, 'repositories': [], 'activeRoot': None, 'activeGitDir': None,
                'branch': '', 'headShort': None, 'hasHead': False, 'ahead': 0, 'behind': 0,
                'statusBase64': '', 'diff': '', 'truncated': False, 'untracked': []
            }))
            sys.exit(0)
        root = active['root']
        scope = req.get('scope', 'all')
        max_diff = int(req.get('maxDiffBytes', 4 * 1024 * 1024))
        max_untracked = int(req.get('maxUntrackedBytes', 512 * 1024))
        hc, hout, _, _ = run_git(root, ['rev-parse', '--verify', '--quiet', '--short', 'HEAD^{commit}'])
        head_short = hout.decode('utf-8', 'replace').strip() if hc == 0 else ''
        has_head = bool(head_short)
        bc, bout, _, _ = run_git(root, ['symbolic-ref', '--quiet', '--short', 'HEAD'])
        branch = bout.decode('utf-8', 'replace').strip() if bc == 0 else ''
        if not branch:
            branch = ('HEAD @ ' + head_short) if has_head else 'HEAD'
        ahead = 0; behind = 0
        if has_head:
            ac, aout, _, _ = run_git(root, ['rev-list', '--left-right', '--count', '@{upstream}...HEAD'])
            if ac == 0:
                parts = aout.decode('utf-8', 'replace').strip().split()
                if len(parts) == 2:
                    behind, ahead = int(parts[0]), int(parts[1])
        sc, sout, serr, _ = run_git(root, ['status', '--porcelain=v1', '-z', '-uall'])
        if sc != 0: raise RuntimeError(serr.decode('utf-8', 'replace').strip() or 'git status failed')
        diff_args = ['-c', 'core.quotepath=false', 'diff', '--no-ext-diff', '--no-color', '-M']
        run_diff = True
        if scope == 'staged':
            diff_args.append('--cached')
        elif scope == 'all':
            if has_head:
                diff_args.append('HEAD')
            else:
                ec, eout, _, _ = run_git(root, ['hash-object', '-t', 'tree', '/dev/null'])
                et = eout.decode('utf-8', 'replace').strip() if ec == 0 else ''
                if et: diff_args.append(et)
                else: run_diff = False
        diff_text = ''
        truncated = False
        if run_diff:
            dc, dout, derr, truncated = run_git(root, diff_args, max_bytes=max_diff)
            if dc != 0 and not truncated:
                raise RuntimeError(derr.decode('utf-8', 'replace').strip() or 'git diff failed')
            diff_text = dout.decode('utf-8', 'replace')
        untracked = []
        if scope in ('all', 'unstaged'):
            raw_parts = sout.split(b'\x00')
            idx = 0
            while idx < len(raw_parts):
                item = raw_parts[idx]; idx += 1
                if len(item) < 4: continue
                code_pair = item[:2].decode('ascii', 'replace')
                if code_pair[0] in ('R', 'C') or code_pair[1] in ('R', 'C'):
                    idx += 1
                if code_pair == '??':
                    rel = item[3:].decode('utf-8', 'replace')
                    full = os.path.join(root, rel)
                    try:
                        st = os.lstat(full)
                        if os.path.islink(full):
                            target = os.readlink(full).encode('utf-8')
                            untracked.append({'path': rel, 'base64': base64.b64encode(target).decode('ascii'), 'size': len(target)})
                        elif st.st_size > max_untracked:
                            untracked.append({'path': rel, 'base64': None, 'size': st.st_size})
                        else:
                            with open(full, 'rb') as f:
                                blob = f.read(max_untracked + 1)
                            if len(blob) > max_untracked:
                                untracked.append({'path': rel, 'base64': None, 'size': len(blob)})
                            else:
                                untracked.append({'path': rel, 'base64': base64.b64encode(blob).decode('ascii'), 'size': len(blob)})
                    except OSError:
                        untracked.append({'path': rel, 'base64': None, 'size': None})
        print(json.dumps({
            'searched': dirs, 'repositories': repos, 'activeRoot': root, 'activeGitDir': active['gitDir'],
            'branch': branch, 'headShort': head_short or None, 'hasHead': has_head, 'ahead': ahead, 'behind': behind,
            'statusBase64': base64.b64encode(sout).decode('ascii'), 'diff': diff_text, 'truncated': truncated,
            'untracked': untracked
        }))
except Exception as error:
    print(str(error), file=sys.stderr)
    sys.exit(1)
