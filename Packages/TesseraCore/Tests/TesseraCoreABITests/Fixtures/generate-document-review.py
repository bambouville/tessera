"""Offline deterministic document-review v1 wire examples; no host access."""
import base64
import hashlib
import json
from pathlib import Path

vectors = []

def b64(b):
    return base64.b64encode(b.encode() if isinstance(b, str) else b).decode()

def rb(b):
    raw = b.encode() if isinstance(b, str) else b
    preview = ''.join(c if ord(c) >= 32 or c in '\t\r\n' else '\ufffd' for c in raw.decode('utf-8', errors='replace')[:1024])
    return dict(bytes=b64(raw), preview=preview)

def canonical(o):
    return json.dumps(o, sort_keys=True, ensure_ascii=False, separators=(',', ':')).encode()

def identity(raw=b'', kind='markdown', address=None):
    d = dict(kind=kind, revision='sha256:' + hashlib.sha256(raw.encode() if isinstance(raw, str) else raw).hexdigest())
    d.update(dict(address=address) if address else dict(path=rb('/docs/plan.md')))
    return d

def block(id, text, lo=None, hi=None, heading=None):
    b = dict(id=id, text=rb(text), headingPath=heading or [])
    if lo is not None:
        b['source'] = dict(startLine=lo, endLine=hi if hi is not None else lo)
    return b

def anchor(d, quote, kind='selection', pos=0, lo=0, hi=0, blocks=None, lines=None, element=None):
    details = dict(kind=kind, quote=rb(quote), position=pos, blocks=blocks or [])
    if element is not None:
        details['element'] = element
    return dict(resourceKind=d['kind'], path=d.get('path') or rb(d['address']), startLine=lo, endLine=hi,
                quotedLines=[rb(s) for s in (lines or [])], contextBefore=[], contextAfter=[], document=details)

def selection(a, lo, b, hi):
    return dict(start=dict(blockID=a, offset=lo), end=dict(blockID=b, offset=hi))

def add(name, op, fields, result=None, refused=False):
    v = dict(name=name, request=dict(version=1, operation=op, **fields))
    if refused:
        v['refused'] = True
    else:
        v['response'] = dict(version=1, **result)
    vectors.append(v)

for name, script in [('empty', ''), ('quotes unicode stdin and nonzero', 'IFS= read -r x\nprintf \'%s\\n\' "$x"\nprintf \'%s\\n\' \'$ ! % ` " é\'\nexit 37\n\n'),
                     ('above general string bound', '# ' + 'x' * 5000 + '\n')]:
    encoded = b64(script) or '""'
    command = '/bin/sh -c \'tessera_review_script=$(printf %s ' + encoded + ' | base64 -d && printf .) || exit; eval "${tessera_review_script%.}"\''
    add('portable command ' + name, 'portableCommand', dict(script=script), dict(command=command))
add('portable command refuses NUL', 'portableCommand', dict(script='x\0y'), refused=True)
add('portable command refuses command length overflow', 'portableCommand', dict(script='x' * 49152), refused=True)
add('portable command requires script', 'portableCommand', {}, refused=True)

for name, raw in [('empty', b''), ('CRLF', b'a\r\n'), ('non UTF8', b'\xff\x00')]:
    add('exact fingerprint ' + name, 'revision', dict(contents=b64(raw)), dict(revision=identity(raw)['revision']))
d = identity()
add('file identity', 'identity', dict(path=rb('/docs/plan.md'), documentKind='markdown', contents=''), dict(identity=d))
web = identity(kind='html', address='http://localhost:5173/settings')
add('forwarded page identity', 'identity', dict(address=web['address'], documentKind='html', contents=''), dict(identity=web))
parts = [b'h', b'path', b'/docs/plan.md']
key = 'document-review-v1-' + hashlib.sha256(b''.join(str(len(p)).encode() + b':' + p for p in parts)).hexdigest()
add('host resource framed storage key', 'storageKey', dict(host='h', identity=d), dict(storageKey=key))

def document_key(document):
    parts = [b'path' if 'path' in document else b'address',
             base64.b64decode(document['path']['bytes']) if 'path' in document else document['address'].encode()]
    return hashlib.sha256(b''.join(str(len(p)).encode() + b':' + p for p in parts)).hexdigest()

add('cross device host document key', 'documentKey', dict(identity=d), dict(documentKey=document_key(d)))
add('document key ignores revision and viewer kind', 'documentKey', dict(identity=identity('new', kind='text')), dict(documentKey=document_key(d)))
add('forwarded address host document key', 'documentKey', dict(identity=web), dict(documentKey=document_key(web)))

raw = b'\xff\r\nnext\r\ntail'
t = identity(raw, kind='text')
line = anchor(t, b'\xff\r\nnext\r\n', kind='lines', lo=1, hi=2, lines=[b'\xff\r', b'next\r'])
add('raw CRLF nonUTF8 lines', 'lines', dict(identity=t, contents=b64(raw), range=dict(startLine=1, endLine=2)), dict(anchor=line))
newraw = b'insert\n' + raw
movedline = json.loads(json.dumps(line)); movedline['startLine'] = 2; movedline['endLine'] = 3; movedline['document']['position'] = 7
add('line moved exact bytes', 'reanchor', dict(anchor=line, identity=identity(newraw, kind='text'), contents=b64(newraw)), dict(result=dict(state='moved', anchor=movedline)))

blocks = [block('p', 'one', 3, heading=['Plan']), block('li', 'two', 5, heading=['Plan', 'Steps']), block('cell', 'three', 8, heading=['Plan', 'Table'])]
metadata = [{**b, 'text': rb('')} for b in blocks]
a = anchor(d, 'ne two thr', pos=1, lo=3, hi=8, blocks=metadata)
add('selection across paragraph list and table', 'selection', dict(identity=d, blocks=blocks, selection=selection('p', 1, 'cell', 3)), dict(anchor=a))
repeat = [block('p', 'a a', 1)]
ra = anchor(d, 'a', pos=2, lo=1, hi=1, blocks=[block('p', '', 1)])
add('second repeated word exact initial position', 'selection', dict(identity=d, blocks=repeat, selection=selection('p', 2, 'p', 3)), dict(anchor=ra))
blank = [block('p', 'one', 1), block('empty', ' \n', 2), block('q', 'two', 3)]
blankanchor = anchor(d, 'one two', lo=1, hi=3, blocks=[block('p', '', 1), block('q', '', 3)])
add('selection through empty block', 'selection', dict(identity=d, blocks=blank, selection=selection('p', 0, 'q', 3)), dict(anchor=blankanchor))
old = anchor(d, 'phrase', lo=10, hi=10, blocks=[block('old', '', 10)])
near = [block('a', 'phrase', 1), block('b', 'phrase', 11)]
nearanchor = anchor(d, 'phrase', pos=7, lo=11, hi=11, blocks=[block('b', '', 11)])
add('nearest source occurrence', 'reanchor', dict(anchor=old, identity=d, blocks=near), dict(result=dict(state='moved', anchor=nearanchor)))
add('missing retained quote', 'reanchor', dict(anchor=old, identity=d, blocks=[block('a', 'gone', 1)]), dict(result=dict(state='missing', anchor=old)))
time = '2026-11-15T05:12:00-05:00'
c = dict(id='c1', anchor=old, text='check', sentAt=time)
add('sent missing comment retained', 'reanchorComments', dict(comments=[c], identity=d, blocks=[block('a', 'gone', 1)]), dict(comments=[dict(**c, placement='noLongerOnPage')]))
source = '**foo**\n'; sd = identity(source)
sourceanchor = anchor(sd, source, kind='lines', lo=1, hi=1, lines=['**foo**'])
add('source comment rendered projection', 'renderedBlockIDs', dict(anchor=sourceanchor, blocks=[block('foo', 'foo', 1)]), dict(blockIDs=['foo']))

htmlraw = '<p>words</p>\r\n'; h = identity(htmlraw, kind='html')
hblocks = [block('p', 'words')]
ha = anchor(h, 'words', lo=1, hi=1)
add('HTML unique literal source lines', 'selection', dict(identity=h, blocks=hblocks, selection=selection('p', 0, 'p', 5), contents=b64(htmlraw)), dict(anchor=ha))
html2 = htmlraw + 'words'; h2 = identity(html2, kind='html'); ha2 = anchor(h2, 'words')
add('HTML duplicate has no source lines', 'selection', dict(identity=h2, blocks=hblocks, selection=selection('p', 0, 'p', 5), contents=b64(html2)), dict(anchor=ha2))
add('forwarded page never has source lines', 'selection', dict(identity=web, blocks=hblocks, selection=selection('p', 0, 'p', 5)), dict(anchor=anchor(web, 'words')))

box = dict(x=22, y=132, width=398, height=104, unit='css_px')
e = dict(locator='svg#chart', tag='svg', excerpt='hourly refusals')
ea = anchor(h, 'hourly refusals', kind='element', element=e)
add('whole element discards ephemeral geometry', 'element', dict(identity=h, element=dict(e, box=box)), dict(anchor=ea))
fallback = dict(e, locator='main > svg:nth-of-type(2)')
add('element fallback retains locator and excerpt only', 'reanchor', dict(identity=h, anchor=ea, elements=[dict(fallback, box=box)]), dict(result=dict(state='moved', anchor=anchor(h, 'hourly refusals', kind='element', element=fallback))))
add('ambiguous element is retained off-page', 'reanchor', dict(identity=h, anchor=ea, elements=[fallback, fallback]), dict(result=dict(state='missing', anchor=ea)))

saved_comment = dict(id='c', anchor=sourceanchor, comment='check', sent_at=time,
                     placement='noLongerOnPage', first_saved_at=time, recipient='Claude')
doc = dict(kind='tessera.document-review', version=1, document=sd, saved_at=time,
           recipient='Claude', summary='overall', comments=[saved_comment])
add('agent document encode', 'document', dict(document=doc), dict(documentBytes=b64(canonical(doc))))
add('agent document decode', 'decodeDocument', dict(documentBytes=b64(canonical(doc))), dict(document=doc))
draft_comment = dict(id='draft', anchor=sourceanchor, text='check', placement='noLongerOnPage')
composer = dict(id='composer', anchor=sourceanchor, text='')
drafts = dict(kind='tessera.document-review-drafts', version=1, host='h', document=sd,
              comments=[draft_comment], composer=composer)
add('device drafts encode only unsaved comments', 'encodeDrafts', dict(drafts=drafts), dict(draftBytes=b64(canonical(drafts))))
add('device draft restart with newer revision', 'decodeDrafts', dict(draftBytes=b64(canonical(drafts)), host='h', identity=identity('newer')), dict(drafts=drafts))

bundle = '/tmp/tessera-review/document-' + document_key(sd) + '-20261115T101200000Z-n'
saved = dict(review=doc, bundlePath=bundle)
found = b'TDR1\0found\0' + bundle.encode() + b'\0' + canonical(doc)
add('load framed latest saved review', 'decodeLoad', dict(stdout=b64(found), exitCode=0, identity=sd), dict(loadResult=dict(status='found', saved=saved)))
add('load permits newer document revision', 'decodeLoad', dict(stdout=b64(found), exitCode=0, identity=identity('newer')), dict(loadResult=dict(status='found', saved=saved)))
add('load permits older document revision', 'decodeLoad', dict(stdout=b64(found), exitCode=0, identity=identity()), dict(loadResult=dict(status='found', saved=saved)))
add('load none distinct from offline', 'decodeLoad', dict(stdout=b64(b'TDR1\0none\0'), exitCode=0, identity=sd), dict(loadResult=dict(status='none')))
add('load failed exit is not none', 'decodeLoad', dict(stdout=b64(b'TDR1\0none\0'), exitCode=2, identity=sd), refused=True)
other = dict(sd, path=rb('/docs/other.md'))
add('load refuses other document', 'decodeLoad', dict(stdout=b64(found), exitCode=0, identity=other), refused=True)
add('load refuses extra framing bytes', 'decodeLoad', dict(stdout=b64(b'TDR1\0none\0extra'), exitCode=0, identity=sd), refused=True)
add('load refuses unknown frame', 'decodeLoad', dict(stdout=b64(b'TDR2\0none\0'), exitCode=0, identity=sd), refused=True)
add('load refuses invalid path timestamp', 'decodeLoad', dict(stdout=b64(b'TDR1\0found\0' + bundle.replace('101200000', '101201000').encode() + b'\0' + canonical(doc)), exitCode=0, identity=sd), refused=True)
add('snapshot lazy exact reviewed bytes', 'decodeSnapshot', dict(stdout=b64(b'TDS1\0' + source.encode()), exitCode=0, saved=saved), dict(contents=b64(source)))
rawdoc = dict(kind='tessera.document-review', version=1, document=t, saved_at=time,
              comments=[dict(id='bytes', anchor=line, comment='raw', first_saved_at=time)])
rawsaved = dict(review=rawdoc, bundlePath=bundle)
add('snapshot preserves non UTF8 CRLF bytes', 'decodeSnapshot', dict(stdout=b64(b'TDS1\0' + raw), exitCode=0, saved=rawsaved), dict(contents=b64(raw)))
add('snapshot rejects corrupt bytes', 'decodeSnapshot', dict(stdout=b64(b'TDS1\0changed'), exitCode=0, saved=saved), refused=True)
add('snapshot rejects failed exit', 'decodeSnapshot', dict(stdout=b64(b'TDS1\0' + source.encode()), exitCode=2, saved=saved), refused=True)
add('snapshot rejects unknown framing', 'decodeSnapshot', dict(stdout=b64(b'TDS2\0' + source.encode()), exitCode=0, saved=saved), refused=True)

new_comment = dict(id='new', anchor=sourceanchor, text='new check')
overlap = dict(id='c', anchor=sourceanchor, text='check again', placement='noLongerOnPage')
cumulative_drafts = dict(drafts, comments=[overlap, new_comment])
collection = dict(comments=[overlap, new_comment], composer=composer, savedStatus='loaded',
                  summary='overall', bundlePath=bundle, savedAt=time)
add('merge duplicate saved ID remains draft', 'merge', dict(drafts=cumulative_drafts, saved=saved, savedStatus='loaded'), dict(collection=collection))
saved_in_memory = dict(id='c', anchor=sourceanchor, text='check', sentAt=time,
                       placement='noLongerOnPage', firstSavedAt=time, recipient='Claude')
add('merge retains saved comments absent from device drafts', 'merge', dict(drafts=drafts, saved=saved, savedStatus='loaded'),
    dict(collection=dict(comments=[draft_comment, saved_in_memory], composer=composer, savedStatus='loaded',
                         summary='overall', bundlePath=bundle, savedAt=time)))
add('merge offline shows only device drafts', 'merge', dict(drafts=drafts, savedStatus='notLoaded'), dict(collection=dict(comments=[draft_comment], composer=composer, savedStatus='notLoaded')))
add('merge successful absent saved review', 'merge', dict(drafts=drafts, savedStatus='none'), dict(collection=dict(comments=[draft_comment], composer=composer, savedStatus='none')))
later = '2026-11-15T12:00:00Z'
# Every device draft is this save's comment, even one an earlier write holds
# (that send was never confirmed); the note is this save's own, never inherited.
cumulative = dict(kind='tessera.document-review', version=1, document=sd, saved_at=later, comments=[
    dict(id='c', anchor=sourceanchor, comment='check again', placement='noLongerOnPage', first_saved_at=later),
    dict(id='new', anchor=sourceanchor, comment='new check', first_saved_at=later)])
add('prepare save stamps every draft as this save even when an earlier write holds its ID', 'prepareSave', dict(drafts=cumulative_drafts, saved=saved, savedStatus='loaded', savedAt=later), dict(document=cumulative))
add('prepare latest bundle includes every earlier saved comment', 'prepareSave',
    dict(drafts=dict(drafts, comments=[new_comment]), saved=saved, savedStatus='loaded', savedAt=later),
    dict(document=dict(kind='tessera.document-review', version=1, document=sd, saved_at=later,
                       comments=[dict(id='new', anchor=sourceanchor, comment='new check', first_saved_at=later), saved_comment])))
add('prepare save keeps only its own note', 'prepareSave',
    dict(drafts=dict(drafts, comments=[new_comment]), saved=saved, savedStatus='loaded', savedAt=later, summary='this round'),
    dict(document=dict(kind='tessera.document-review', version=1, document=sd, saved_at=later, summary='this round',
                       comments=[dict(id='new', anchor=sourceanchor, comment='new check', first_saved_at=later), saved_comment])))
# The preview shows what the agent receives: this save's comments and note only.
history = dict(kind='tessera.document-review', version=1, document=sd, saved_at=later, summary='overall', comments=[
    dict(id='c', anchor=sourceanchor, comment='check again', placement='noLongerOnPage', first_saved_at=time, recipient='Claude'),
    dict(id='new', anchor=sourceanchor, comment='new check', first_saved_at=later)])
preview = ('Document review\nSaved: ' + later + '\nRecipient: copied\nRevision: ' + sd['revision'] + '\nNote: overall\n'
           '[new] new — first saved ' + later + ' — copied\nQuote: **foo**\n\nnew check')
add('readable preview shows only this saves comments and note', 'preview', dict(document=history), dict(preview=preview))
add('offline save refuses unknown history', 'prepareSave', dict(drafts=drafts, savedStatus='notLoaded', savedAt=later), refused=True)
add('save requires later saved time', 'prepareSave', dict(drafts=drafts, saved=saved, savedStatus='loaded', savedAt=time), refused=True)
add('merge rejects composer saved ID collision', 'merge', dict(drafts=dict(drafts, composer=dict(composer, id='c')), saved=saved, savedStatus='loaded'), refused=True)
add('loaded requires saved value', 'merge', dict(drafts=drafts, savedStatus='loaded'), refused=True)

path = '/tmp/a\nb.json'
add('one line escaped document pointer', 'pointer', dict(pointerPath=path), dict(message='Review comments: ' + canonical(path).decode() + ' (tessera.document-review v1).'))
filename = bundle.rsplit('/', 1)[-1] + '.json'
reviewpath = bundle + '/' + filename
add('single success receipt', 'receipt', dict(stdout=b64(reviewpath + '\0'), exitCode=0, filename=filename), dict(path=reviewpath))
longpath = '/' + 'x' * 3500 + '/' + filename
add('receipt base64 above 4096 characters', 'receipt', dict(stdout=b64(longpath + '\0'), exitCode=0, filename=filename), dict(path=longpath))

page = dict(version=1, type='selection', requestID='r1', blocks=[dict(id='p', text=rb('a a'))], selection=selection('p', 2, 'p', 3), quote='a')
normalized = dict(page, blocks=[block('p', 'a a')])
add('untrusted page selection decode', 'pageMessage', dict(pageBytes=b64(canonical(page)), requestID='r1'), dict(pageMessage=normalized))
add('typed page selection round trip', 'pageAnchor', dict(pageMessage=normalized, identity=h), dict(anchor=anchor(h, 'a', pos=2)))
pageelement = dict(version=1, type='element', requestID='r1', element=dict(e, box=box))
add('page element v1 retains transient geometry', 'pageMessage', dict(pageBytes=b64(canonical(pageelement)), requestID='r1'), dict(pageMessage=pageelement))
no_target = dict(version=1, type='noTarget', requestID='r1')
add('no target response', 'pageMessage', dict(pageBytes=b64(canonical(no_target)), requestID='r1'), dict(pageMessage=no_target))
add('no target stale response', 'pageMessage', dict(pageBytes=b64(canonical(no_target)), requestID='stale'), refused=True)
add('no target cannot carry payload', 'pageMessage', dict(pageBytes=b64(canonical(dict(no_target, quote='forged'))), requestID='r1'), refused=True)
add('no target cannot become anchor', 'pageAnchor', dict(pageMessage=no_target, identity=h), refused=True)
add('page element anchor omits transient geometry', 'pageAnchor', dict(pageMessage=pageelement, identity=h), dict(anchor=ea))
add('pins exclude user comments and metadata', 'pins', dict(comments=[dict(id='private', anchor=ha, text='private note', sentAt=time, firstSavedAt=time, recipient='Claude')]), dict(pins=dict(version=1, type='pins', pins=[dict(token=1, quote=rb('words'), position=0)])))
add('element pin locator only', 'pins', dict(comments=[dict(id='private', anchor=ea, text='private note')]), dict(pins=dict(version=1, type='pins', pins=[dict(token=1, locator='svg#chart')])))

add('unknown operation', 'unknown', {}, refused=True)
vectors.append(dict(name='future ABI', request=dict(version=2, operation='revision', contents=''), refused=True))
add('mismatched exact revision', 'lines', dict(identity=sd, contents=b64('new'), range=dict(startLine=1, endLine=1)), refused=True)
add('bad scalar boundary', 'selection', dict(identity=d, blocks=[block('p', 'é', 1)], selection=selection('p', 1, 'p', 2)), refused=True)
add('unknown page field', 'pageMessage', dict(pageBytes=b64(canonical(dict(page, comment='forged'))), requestID='r1'), refused=True)
add('stale request ID', 'pageMessage', dict(pageBytes=b64(canonical(page)), requestID='other'), refused=True)
add('page refuses obsolete picture key', 'pageMessage', dict(pageBytes=b64(canonical(dict(pageelement, element=dict(e, box=box, picture='forbidden')))), requestID='r1'), refused=True)
add('page cannot forge headings', 'pageMessage', dict(pageBytes=b64(canonical(dict(page, blocks=[block('p', 'a a', heading=['forged'])]))), requestID='r1'), refused=True)
add('unsupported iframe', 'element', dict(identity=h, element=dict(e, tag='iframe')), refused=True)
add('invalid box', 'element', dict(identity=h, element=dict(e, box=dict(box, width=0))), refused=True)
add('failed write cannot yield receipt', 'receipt', dict(stdout=b64(reviewpath + '\0'), exitCode=2, filename=filename), refused=True)
add('write refuses mismatched reviewed bytes', 'write', dict(document=doc, contents=b64('different'), nonce='n'), refused=True)
add('future draft version refused', 'decodeDrafts', dict(draftBytes=b64(canonical(dict(drafts, version=2))), host='h', identity=sd), refused=True)
add('unknown draft kind refused', 'decodeDrafts', dict(draftBytes=b64(canonical(dict(drafts, kind='tessera.document-review-state'))), host='h', identity=sd), refused=True)
add('wrong host draft restore refused', 'decodeDrafts', dict(draftBytes=b64(canonical(drafts)), host='other', identity=sd), refused=True)
add('saved metadata cannot enter device drafts', 'encodeDrafts', dict(drafts=dict(drafts, comments=[dict(draft_comment, firstSavedAt=time)])), refused=True)
add('oversized ignored field', 'revision', dict(contents='', ignored='x' * 4097), refused=True)

Path(__file__).with_name('document-review-v1.json').write_text(json.dumps(vectors, ensure_ascii=False, indent=2) + '\n')
