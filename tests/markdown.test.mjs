import test from 'node:test';
import assert from 'node:assert/strict';
import { EditorState, EditorSelection } from '@codemirror/state';
import { markdown } from '@codemirror/lang-markdown';
import { history, undo } from '@codemirror/commands';
import { syntaxTree } from '@codemirror/language';
import { Strikethrough } from '@lezer/markdown';
import { commentChanges, isCodeAt } from '../web/comments.js';
import { markdownBlockMarkers } from '../web/features.js';
import { planMarkdownInline, planMarkdownLines } from '../web/markdown-editing.js';

const docState = (doc, selection = 0) => EditorState.create({doc, selection:typeof selection === "number" ? {anchor:selection} : selection, extensions:[markdown()]});
const toggle = state => state.update({changes:commentChanges(state)}).state;

const formatState = (doc, selection) => EditorState.create({ doc, selection,
  extensions: [history(), markdown({ extensions: [markdownBlockMarkers, Strikethrough] })] });

test('inline formatting toggles parsed marks and leaves nested styles in place', () => {
  for (const [source, format, plain] of [['__text__','bold','text'], ['***text***','italic','**text**'], ['~~text~~','strike','text']]) {
    const at = source.indexOf('text');
    const state = formatState(source, { anchor: at + 4, head: at });
    const edited = state.update(planMarkdownInline(state, format)).state;
    assert.equal(edited.doc.toString(), plain);
    assert.equal(edited.sliceDoc(edited.selection.main.from, edited.selection.main.to), 'text');
    assert.ok(edited.selection.main.anchor > edited.selection.main.head);
  }
  const cursor = formatState('before after', { anchor: 7 });
  const inserted = cursor.update(planMarkdownInline(cursor, 'strike')).state;
  const from = inserted.selection.main.head;
  const typed = inserted.update({ changes: { from, insert: 'gone' } }).state;
  assert.match(syntaxTree(typed).toString(), /Strikethrough/);
  assert.equal(typed.doc.toString(), 'before ~~gone~~after');
  const literals = '[label](https://example.test) and `literal`';
  for (const text of ['https://example.test', 'literal']) {
    const from = literals.indexOf(text);
    const state = formatState(literals, { anchor: from, head: from + text.length });
    assert.equal(planMarkdownInline(state, 'bold'), null);
  }
});

test('multiline formatting preserves list prefixes, applies only missing marks, and undoes together', () => {
  const doc = '- **first**\n- second\n\n> third';
  const state = formatState(doc, { anchor: 0, head: doc.length });
  const edited = state.update(planMarkdownInline(state, 'bold')).state;
  assert.equal(edited.doc.toString(), '- **first**\n- **second**\n\n> **third**');
  assert.equal(undo({state: edited, dispatch: transaction => assert.equal(transaction.state.doc.toString(), doc)}), true);
  const spanning = formatState('**first\nsecond**', { anchor: 0, head: 16 });
  assert.equal(spanning.update(planMarkdownInline(spanning, 'bold')).state.doc.toString(), 'first\nsecond');
});

test('line formatting toggles Markdown headings and list types without editing code or calculations', () => {
  const state = formatState('first\nsecond\nthird', { anchor: 0, head: 13 });
  const ordered = state.update(planMarkdownLines(state, 'ordered')).state;
  assert.equal(ordered.doc.toString(), '1. first\n2. second\nthird');
  const bullets = ordered.update(planMarkdownLines(ordered, 'bullet')).state;
  assert.equal(bullets.doc.toString(), '- first\n- second\nthird');
  const headings = bullets.update(planMarkdownLines(bullets, '##')).state;
  assert.equal(headings.doc.toString(), '## first\n## second\nthird');
  assert.equal(headings.update(planMarkdownLines(headings, '##')).state.doc.toString(), state.doc.toString());
  const quote = formatState('>quote', { anchor: 2 });
  assert.equal(quote.update(planMarkdownLines(quote, 'quote')).state.doc.toString(), 'quote');
  for (const content of [':::inkflit code js\nword\n:::end', ':::inkflit math\nword\n:::end', '```js\nword\n```', 'math\nword']) {
    const from = content.indexOf('word');
    const state = formatState(content, { anchor: from, head: from + 4 });
    assert.equal(planMarkdownInline(state, 'bold'), null);
    assert.equal(planMarkdownLines(state, '##'), null);
    assert.equal(planMarkdownLines(formatState(content, { anchor: 0 }), 'bullet'), null);
  }
});

test('typing a dash after a feature block leaves its contents out of Markdown headings', () => {
  const doc = 'Normal heading\n---\n:::inkflit list\nfirst\n**second**\n:::end\n';
  const state = EditorState.create({ doc, extensions: [markdown({ extensions: markdownBlockMarkers })] });
  for (const [input, node] of [['-', 'BulletList'], ['- next', 'BulletList'], ['---', 'HorizontalRule']]) {
    const edited = state.update({ changes: { from: doc.length, insert: input } }).state;
    const root = syntaxTree(edited).topNode;
    assert.equal(root.firstChild.name, 'SetextHeading2', 'an ordinary Markdown heading still works');
    assert.equal(root.getChild('Paragraph').getChild('StrongEmphasis').name, 'StrongEmphasis', 'inline Markdown inside the feature block still works');
    assert.equal(root.lastChild.name, node);
  }
});

test('comments a line after indentation and uncomments it again', () => {
  const initial = docState('  中文 task\nhttps://example.com', 3);
  const commented = toggle(initial);
  assert.equal(commented.doc.toString(), '  // 中文 task\nhttps://example.com');
  assert.equal(toggle(commented).doc.toString(), initial.doc.toString());
});
test('toggles selected lines without changing an unselected line at the selection boundary', () => {
  const source = 'first\nsecond\nthird';
  let state = docState(source, {anchor:0, head:13});
  state = toggle(state);
  assert.equal(state.doc.toString(), '// first\n// second\nthird');
  assert.equal(toggle(state).doc.toString(), source);
});
test('preserves comments, code fences, and ordinary URLs in a mixed selection', () => {
  const source = '// already\nnext\n```js\nconst url = "https://a";\n// real code comment\n```\nlast';
  const initial = docState(source, EditorSelection.range(0,source.length));
  const edited = toggle(initial);
  assert.equal(edited.doc.toString(), '// already\n// next\n```js\nconst url = "https://a";\n// real code comment\n```\n// last');
  assert.equal(isCodeAt(initial, source.indexOf('// real code')), true);
  assert.equal(isCodeAt(initial, source.indexOf('// already')), false);
});
test('blank or entirely fenced lines are not changed', () => {
  assert.deepEqual(commentChanges(docState('  ', 0)), []);
  const source = '```python\nprint(1)\n```';
  assert.deepEqual(commentChanges(docState(source, source.indexOf('print'))), []);
});

test('fallback comments an unknown code block without touching its fences', () => {
  const source = '```unknown\nsome text\n```';
  let state = docState(source, source.indexOf('some'));
  state = state.update({changes:commentChanges(state, {includeCode:true})}).state;
  assert.equal(state.doc.toString(), '```unknown\n// some text\n```');
  assert.equal(state.update({changes:commentChanges(state, {includeCode:true})}).state.doc.toString(), source);
  assert.deepEqual(commentChanges(docState(source, 0), {includeCode:true}), []);
});

test('comments inside a Python feature block use the language syntax', async () => {
  const {blockCodeCommentChanges, isCodeAt}=await import('../web/comments.js');
  const doc=':::inkflit code python\n  print(1)\n:::end';
  const state=docState(doc,doc.indexOf('print'));
  assert.equal(isCodeAt(state,doc.indexOf('print')),true);
  assert.deepEqual(blockCodeCommentChanges(state),[{from:doc.indexOf('print'),insert:'# '}]);
});
