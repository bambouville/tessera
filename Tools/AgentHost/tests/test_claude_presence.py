"""Compare presence projection across static and generated Claude fixtures."""
import ast
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

root = Path(__file__).parent
corpus = set()
files = 0

def add(raw):
    if not isinstance(raw, str):
        try: raw = json.dumps(raw, allow_nan=False)
        except (TypeError, ValueError): return
    try: json.loads(raw, parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))
    except (ValueError, TypeError): return
    corpus.add(raw)

for path in sorted(root.rglob('*')):
    if path.suffix in ('.json', '.jsonl'):
        files += 1
        raw = path.read_text()
        if path.suffix == '.jsonl':
            for line in raw.splitlines(): corpus.add(line)
        else: corpus.add(raw)
    elif path.suffix == '.cpp':
        source = path.read_text()
        for match in re.finditer(r'R"([^()\s\\]{0,16})\((.*?)\)\1"', source, re.S): add(match[2])
        for match in re.finditer(r'"(?:[^"\\]|\\.)*"', source):
            try: add(json.loads(match[0]))
            except ValueError: pass
    elif path.suffix == '.py':
        for node in ast.walk(ast.parse(path.read_text())):
            if isinstance(node, (ast.Dict, ast.List, ast.Constant)):
                try: value = ast.literal_eval(node)
                except (ValueError, TypeError, SyntaxError): continue
                if isinstance(value, (dict, list, str)): add(value)
assert files >= 4
with tempfile.TemporaryDirectory(prefix='tessera-presence-') as temporary:
    path = Path(temporary) / 'corpus'
    with path.open('wb') as output:
        for raw in sorted(corpus):
            encoded = raw.encode(); output.write(str(len(encoded)).encode() + b'\n' + encoded)
    print(f'fixture files={files} unique literal documents={len(corpus)}', flush=True)
    subprocess.run([sys.argv[1], str(path)], check=True)
