import { isolateHistory } from '@codemirror/commands';
import { syntaxTree } from '@codemirror/language';
import { isCodeAt, selectedLines } from './comments.js';
import { scopesOf } from './features.js';

const inlineFormats = {
  bold: { node: 'StrongEmphasis', marker: '**' },
  italic: { node: 'Emphasis', marker: '*' },
  strike: { node: 'Strikethrough', marker: '~~' }
};
const quotePrefix = /^(?:[ \t]*>[ \t]?)+/;
const linePrefix = /^([ \t]*)(?:(>|(?:#{1,6}|[-+*]|\d{1,9}[.)])(?=[ \t]|$))[ \t]*)?/;
const taskPrefix = /^\[[ xX]\](?:\s|$)/;

export function canFormatMarkdown(state) {
  const scopes = scopesOf(state.doc);
  return selectedLines(state).every(line =>
    !scopes.some(scope => scope.start <= line.number && line.number <= scope.end) && !isCodeAt(state, line.from));
}

function inlineMarks(state, from, to, type) {
  for (let node = syntaxTree(state).resolveInner(from, 1); node; node = node.parent) {
    if (node.name !== type) continue;
    const opening = node.firstChild, closing = node.lastChild;
    const cursorInside = from === to && opening.to <= from && from <= closing.from;
    const contentSelected = from < to && node.from <= from && to <= node.to
      && from < closing.from && opening.to < to;
    if (cursorInside || contentSelected) {
      return [{ from: opening.from, to: opening.to }, { from: closing.from, to: closing.to }];
    }
  }
  return null;
}

function insideMarkdownLiteral(state, position) {
  const tree = syntaxTree(state);
  if (tree.resolveInner(position, -1).name === 'URL') return true;
  for (let node = tree.resolveInner(position, 1); node; node = node.parent) {
    if (node.name === 'URL') return true;
    if (node.name === 'InlineCode') return node.from < position && position < node.to;
  }
  return false;
}

function inlineContentStart(line) {
  const quote = quotePrefix.exec(line.text)?.[0].length ?? 0;
  const rest = line.text.slice(quote);
  const prefix = linePrefix.exec(rest)[0];
  const task = /^\[[ xX]\][ \t]+/.exec(rest.slice(prefix.length))?.[0].length ?? 0;
  return line.from + quote + prefix.length + task;
}

function formatTransaction(state, edits, cursor) {
  if (!edits.length) return null;
  const changes = state.changes(edits);
  return {
    changes, selection: cursor === undefined ? state.selection.map(changes) : { anchor: cursor },
    userEvent: 'input.markdown', annotations: isolateHistory.of('full'), scrollIntoView: true
  };
}

export function planMarkdownInline(state, name) {
  const format = inlineFormats[name];
  if (!format || !canFormatMarkdown(state)) return null;
  const { from, to, empty } = state.selection.main;
  const { node, marker } = format;
  if (empty) {
    if (from < inlineContentStart(state.doc.lineAt(from)) || insideMarkdownLiteral(state, from)) return null;
    const marks = inlineMarks(state, from, to, node);
    return marks ? formatTransaction(state, marks)
      : formatTransaction(state, [{ from, insert: marker + marker }], from + marker.length);
  }
  const parts = selectedLines(state).flatMap(line => {
    const start = Math.max(from, inlineContentStart(line));
    const end = Math.min(to, line.to);
    if (start >= end) return [];
    const text = state.sliceDoc(start, end);
    const left = start + text.length - text.trimStart().length;
    const right = start + text.trimEnd().length;
    if (left >= right || insideMarkdownLiteral(state, left) || insideMarkdownLiteral(state, right)) return [];
    return [{ left, right, marks: inlineMarks(state, left, right, node) }];
  });
  const edits = parts.every(part => part.marks)
    ? [...new Map(parts.flatMap(part => part.marks).map(mark => [mark.from, mark])).values()]
    : parts.filter(part => !part.marks).flatMap(({ left, right }) => [{ from: left, insert: marker }, { from: right, insert: marker }]);
  return formatTransaction(state, edits);
}

export function planMarkdownLines(state, style) {
  if (!canFormatMarkdown(state)) return null;
  const lines = selectedLines(state);
  const formats = lines.flatMap(line => {
    if (lines.length > 1 && !line.text.trim()) return [];
    const [prefix, indent, marker = ''] = linePrefix.exec(line.text);
    const content = line.text.slice(prefix.length);
    if (taskPrefix.test(content)) return [];
    // A Setext heading spans two lines. Keep both lines together when it is selected.
    for (let node = syntaxTree(state).resolveInner(line.from, 1); node; node = node.parent) {
      if (node.name.startsWith('SetextHeading')) return [];
    }
    const current = marker.startsWith('#') ? marker : marker === '>' ? 'quote'
      : /^\d/.test(marker) ? 'ordered' : marker ? 'bullet' : '';
    return [{ from: line.from + indent.length, to: line.from + prefix.length, current }];
  });
  const remove = formats.every(line => line.current === style);
  const changes = formats.map(({ from, to }, index) => ({
    from, to, insert: remove ? '' : style === 'ordered' ? `${index + 1}. `
      : style === 'bullet' ? '- ' : style === 'quote' ? '> ' : `${style} `
  }));
  if (state.selection.main.empty && changes.length === 1 && state.selection.main.head <= changes[0].to) {
    return formatTransaction(state, changes, changes[0].from + changes[0].insert.length);
  }
  return formatTransaction(state, changes);
}
