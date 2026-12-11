// Regenerates yjs_updates_golden.txt (`name hex` per line): real Yjs v1
// updates written by the JS library the clients use (yjs 13.6.33 when made).
// Run from a checkout with yjs installed, for example the plugin repo:
//   NODE_PATH=<plugin>/node_modules node yjs_updates_golden.cjs > yjs_updates_golden.txt
const Y = require('yjs');
const out = [];
const hex = (u) => Buffer.from(u).toString('hex');
const add = (name, u) => out.push(`${name} ${hex(u)}`);

// Plain note body, typed, edited, partly deleted (delete set).
const a = new Y.Doc(); a.clientID = 101;
const t = a.getText('content');
t.insert(0, 'Hello world\n# Heading\n- [ ] task');
t.delete(5, 6);
t.insert(5, ', Engram');
add('text_edit_full_state', Y.encodeStateAsUpdate(a));

// Incremental update events (what a client sends per keystroke).
const b = new Y.Doc(); b.clientID = 202;
const ups = [];
b.on('update', (u) => ups.push(u));
const bt = b.getText('content');
for (const ch of 'typing ü 😀 漢字') bt.insert(bt.length, ch);
bt.delete(0, 3);
ups.forEach((u, i) => add(`keystroke_${i}`, u));

// Two clients merged, concurrent edits.
const c1 = new Y.Doc(); c1.clientID = 1; const c2 = new Y.Doc(); c2.clientID = 2;
c1.getText('content').insert(0, 'left');
c2.getText('content').insert(0, 'right');
Y.applyUpdate(c1, Y.encodeStateAsUpdate(c2));
Y.applyUpdate(c2, Y.encodeStateAsUpdate(c1));
c2.getText('content').delete(0, 2);
add('two_clients_merged', Y.encodeStateAsUpdate(c2));
add('diff_against_sv', Y.encodeStateAsUpdate(c2, Y.encodeStateVector(c1)));

// Map with every Any kind, nested.
const m = new Y.Doc(); m.clientID = 303;
const fm = m.getMap('frontmatter');
fm.set('title', 'A note');
fm.set('n', 42); fm.set('neg', -7); fm.set('f', 1.5); fm.set('big', 2n ** 60n);
fm.set('t', true); fm.set('f2', false); fm.set('nil', null); fm.set('u', undefined);
fm.set('bytes', new Uint8Array([1, 2, 3]));
fm.set('tags', ['a', 'b', ['nested', { deep: [1, [2, [3, { x: 'y' }]]] }]]);
fm.set('obj', { a: { b: { c: { d: [true, null, 3.25] } } } });
fm.delete('n');
add('map_any_nested', Y.encodeStateAsUpdate(m));

// Array of mixed content, nested types, XML, formatting, embeds, subdoc.
const x = new Y.Doc(); x.clientID = 404;
const arr = x.getArray('arr');
arr.insert(0, [1, 'two', { three: 3 }]);
const inner = new Y.Map(); arr.push([inner]); inner.set('k', 'v');
const frag = x.getXmlFragment('xml');
const el = new Y.XmlElement('p'); el.setAttribute('class', 'c');
frag.insert(0, [el]);
const xt = new Y.XmlText('inner text'); el.insert(0, [xt]);
xt.format(0, 5, { bold: true });
const rich = x.getText('rich');
rich.insert(0, 'bold', { bold: true });
rich.insertEmbed(4, { image: 'x.png' });
const sub = new Y.Doc({ guid: 'sub-guid', autoLoad: true });
x.getMap('docs').set('sub', sub);
arr.delete(1, 1);
add('types_xml_format_embed_subdoc', Y.encodeStateAsUpdate(x));

// Garbage-collected deletions (GC structs and ContentDeleted).
const g = new Y.Doc(); g.clientID = 505;
const gm = g.getMap('m');
gm.set('child', new Y.Map()); gm.get('child').set('a', 'b');
gm.delete('child');
g.getText('content').insert(0, 'x'.repeat(50));
g.getText('content').delete(10, 30);
add('gc_and_deleted', Y.encodeStateAsUpdate(g));

// Empty doc.
add('empty_doc', Y.encodeStateAsUpdate(new Y.Doc()));

console.log(out.join('\n'));
