#!/usr/bin/env python3
"""Offline, disposable Git fixture generator. Requires git; never touches a host.
Run: python3 <this-file> /tmp/unique-changeset-fixture-dir
The supplied directory must not exist. All commits are only in that scratch repo.
"""
from pathlib import Path
import os, subprocess, sys
out = Path(__file__).resolve().parent
root = Path(sys.argv[1]).resolve()
root.mkdir(parents=True, exist_ok=False)
env = dict(os.environ, LC_ALL='C', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null')
def git(*args, cwd=root, ok=(0,)):
    p = subprocess.run(['git', '-c', 'core.quotepath=off', '-c', 'color.ui=never', '-c', 'diff.mnemonicPrefix=false', *args], cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode not in ok: raise RuntimeError((args,p.returncode,p.stderr))
    return p.stdout
def init(path):
    git('init','-b','main',str(path),cwd=root)
    git('config','user.name','Fixture',cwd=path); git('config','user.email','fixture@example.invalid',cwd=path)
    git('config','core.autocrlf','false',cwd=path)
init(root)
(root/'plain.txt').write_bytes(b'one\ntwo\nthree\nfour\n')
(root/'rename old.txt').write_bytes(b'rename\n')
(root/'copy.txt').write_bytes(b'copy source\n')
(root/'delete.txt').write_bytes(b'delete me\n')
(root/'crlf.txt').write_bytes(b'alpha\r\nbeta\r\ntail')
(root/'conflict.txt').write_bytes(b'base\n')
(root/'binary.dat').write_bytes(b'\x00binary\xff')
(root/'.gitignore').write_text('ignored/\n')
(root/'mode.sh').write_text('#!/bin/sh\n')
git('add','--all'); git('commit','-m','base')
# A local submodule repo; file protocol only, no network.
subsource=root/'sub-source'; subsource.mkdir(); init(subsource)
(subsource/'child').write_text('sub\n'); git('add','child',cwd=subsource); git('commit','-m','sub',cwd=subsource)
git('-c','protocol.file.allow=always','submodule','add','./sub-source','submodule')
git('add','.gitmodules','submodule'); git('commit','-m','submodule')
git('branch','other'); git('switch','-c','feature')
(root/'conflict.txt').write_bytes(b'feature\n'); git('commit','-am','feature')
git('switch','other'); (root/'conflict.txt').write_bytes(b'other\n'); git('commit','-am','other')
git('switch','feature'); git('merge','other',ok=(1,))
(root/'plain.txt').write_bytes(b'one\nTWO\nthree\nmore\nfour\n')
git('mv','rename old.txt','renamed\tnew.txt')
(root/'delete.txt').unlink()
(root/'crlf.txt').write_bytes(b'alpha\r\nBETA\r\ntail')
(root/'binary.dat').write_bytes(b'\x00different\xfe')
(root/'mode.sh').chmod(0o755)
(root/'submodule'/'child').write_text('dirty\n'); (root/'submodule'/'untracked').write_text('child\n')
(root/'untracked\nquote\".txt').write_bytes(b'new\n')
with open(root/'invalid-content.txt','wb') as f:f.write(b'invalid content: \xff\r\n'+b'x'*8192+b'\n')
(root/'ignored').mkdir(); (root/'ignored'/'cache').write_text('ignored\n')
git('worktree','add','-b','aux',str(root/'linked'),'HEAD')
(out/'status-v2.bin').write_bytes(git('status','--porcelain=v2','-z','--branch','--untracked-files=all','--ignored=matching'))
(out/'numstat.bin').write_bytes(git('diff','--no-ext-diff','--no-textconv','--numstat','-z','HEAD','--'))
(out/'changes.patch').write_bytes(git('diff','--no-ext-diff','--no-textconv','--unified=1','HEAD','--'))
(out/'branches.bin').write_bytes(git('for-each-ref','--format=%(refname)%00%(objectname)%00%(symref)%00','refs/heads/','refs/remotes/'))
# Normalize scratch path only, retaining raw NUL records and every other field.
(out/'worktrees.bin').write_bytes(git('worktree','list','--porcelain','-z').replace(os.fsencode(root),b'/fixture/repo'))
(out/'content.base').write_bytes(git('show','HEAD:crlf.txt'))
(out/'content.new').write_bytes((root/'crlf.txt').read_bytes())
(out/'content.patch').write_bytes(git('diff','--no-ext-diff','--no-textconv','--unified=1','HEAD','--','crlf.txt'))
# Isolate malformed UTF-8 + long-line content, as a new-file addition.
(out/'bytes.patch').write_bytes(git('diff','--no-ext-diff','--no-textconv','--no-index','--','/dev/null','invalid-content.txt',ok=(1,)))
# Copy metadata and pure rename numstat depend on a configurable detection policy;
# these literal records pin the documented -z formats alongside real captures.
(out/'copy.patch').write_bytes(b'diff --git a/copy.txt b/copied.txt\nsimilarity index 100%\ncopy from copy.txt\ncopy to copied.txt\n')
(out/'rename-numstat.bin').write_bytes(b'0\t0\t\0old\tname\0new\nname\0-\t-\tbinary.dat\0')
print(root)
