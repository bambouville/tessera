"""Queued mid-turn prompt: real normalizer + selected chain, no provider process.

The captured excerpt preserves UUIDs, timestamps, queue operations and attachment
fields. Tool/assistant bodies and task-notification prose are fixture substitutes.
The checked Core vector is the output of these real host paths, not a hand-written
user message. Run with --write-vector only when deliberately updating the vector.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

host, chain = map(lambda value: str(Path(value).resolve()), sys.argv[1:3])
vectors = Path(__file__).resolve().parents[3] / 'Packages/TesseraCore/Tests/TesseraAgentCoreTests/Vectors'
repo = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(repo / 'scripts/performance/agent-center'))
from normalization_corpus import projector  # noqa: E402
rows = [json.loads(line) for line in (vectors / 'claude-queued-mid-turn.jsonl').read_text().splitlines()]
prompt_id = 'df30dd35-be99-4bc0-b433-3ef7b5dc7f78'
vector = {}
with tempfile.TemporaryDirectory(prefix='tessera-queued-receipt-') as directory:
    path = Path(directory) / 'session.jsonl'
    def project(values):
        path.write_text(''.join(json.dumps(row, separators=(',', ':')) + '\n' for row in values))
        selected = json.loads(subprocess.check_output([chain, str(path)], text=True))
        assert 'error' not in selected, selected
        starts = set(map(int, selected['selectedStarts']))
        page = json.loads(subprocess.check_output([host, 'jsonl', '--provider', 'claude', '--path', str(path), '--limit', '100'], text=True))
        return [dict(sequence=index, recordID=row.get('providerRecordID') or f"fixture@{row['sourceOffset']}",
                     record=row['record'], sourceOffset=row['sourceOffset'],
                     receiptSourceIdentity='jsonl:fixture', receiptSourceOffset=row['sourceOffset'])
                for index, row in enumerate(row for row in page['records'] if row['sourceOffset'] in starts)]
    vector['initial'] = project(rows[:11])  # before queue absorption/write
    # Exercise the real legacy receiptBoundaryOnly implementation too. Its
    # boundary is raw EOF, not the tail record's timestamp or chain parent.
    swift = (repo / 'Packages/TesseraCore/Sources/TesseraAgentCore/Lifecycle/RemoteAgentLifecycleIntegrationInstaller.swift').read_text()
    marker = 'public static let projectorScript = #"""'
    start = swift.index(marker) + len(marker)
    script = Path(directory) / 'projector.sh'
    script.write_text(swift[start:swift.index('"""#', start)].lstrip('\n'))
    namespace = projector(script)[0]
    boundary = []
    namespace['emit'] = lambda value, _: boundary.append(value)
    with path.open('rb') as source:
        namespace['receipt_boundary'](source.fileno(), 'claude', 'fixture', os.fstat(source.fileno()))
    vector['sourceEnd'] = int(boundary[0]['summary']['receiptByteOffset'])
    assert vector['sourceEnd'] == path.stat().st_size
    vector['received'] = project(rows)
    prompt = next(row for row in vector['received'] if row['recordID'] == prompt_id)
    assert prompt['record']['role'] == 'user', prompt
    assert [block.get('text') for block in prompt['record']['blocks']] == ['show me the fixture paths so I can open them n']
    assert prompt['receiptSourceOffset'] >= vector['sourceEnd']
    for row in vector['received']:
        if row['recordID'] in ('558c147f-d89a-46ac-a7c7-e8bcc02fdc60', '33dc1821-5424-4093-8493-7f65a1c19ac6'):
            assert row['record']['type'] == 'system', row
    # Ten root compactions retain the queued attachment on display ancestry.
    last = rows[-1]['uuid']
    for index in range(10):
        boundary = f'compact-{index}'
        rows.extend([dict(type='system', subtype='compact_boundary', uuid=boundary, parentUuid=None, logicalParentUuid=last),
                     dict(type='assistant', uuid=f'later-{index}', parentUuid=boundary,
                          message=dict(role='assistant', content='later fixture turn'))])
        last = f'later-{index}'
    vector['compacted'] = project(rows)
    assert any(row['recordID'] == prompt_id for row in vector['compacted'])
    # Force the alternate bounded index strategy as a negative control.
    tiny = json.loads(subprocess.check_output([chain, str(path), '4096'], text=True))
    assert 'error' not in tiny, tiny
    assert list(map(int, tiny['selectedStarts'])) == [row['sourceOffset'] for row in vector['compacted']]

target = vectors / 'claude-queued-mid-turn-projection.json'
if '--write-vector' in sys.argv:
    target.write_text(json.dumps(vector, indent=2) + '\n')
else:
    assert json.loads(target.read_text()) == vector, 'Core vector differs from real host normalization/chain output'
print('queued receipt: human prompt selected before/after ten compactions; system notifications excluded from receipts')
