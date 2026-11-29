import { EditorSelection, Prec, StateEffect, StateField } from '@codemirror/state';
import { isolateHistory } from '@codemirror/commands';
import { Decoration, EditorView, MatchDecorator, RectangleMarker, ViewPlugin, WidgetType, layer } from '@codemirror/view';
import { app, current, updateCachedEditor } from './app.js';
import { nearestEditablePosition } from './block-protection.js';
import { taskContentPosition } from './tasks.js';
import { persist } from './persistence.js';
import { t } from './i18n.js';
import { showToast } from './toast.js';

const handler = () => globalThis.window?.webkit?.messageHandlers?.inkflitAttachment;
const maxImageBytes = 25 * 1024 * 1024;
const reference = /(!?)\[((?:\\[\\[\]]|[^\r\n\\[\]])+)\]\(\.\.\/attachments\/([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}(?:\.[a-z0-9]{1,16})?)\)/g;

function referenceText({ filename, name, image }) {
  const label = name.replace(/[\u0000-\u001f\u007f]/g, ' ').trim().replace(/[\\[\]]/g, '\\$&');
  return (image ? '!' : '') + '[' + (label || filename) + '](../attachments/' + filename + ')';
}

class AttachmentLink extends WidgetType {
  constructor(filename, name, image) {
    super();
    this.filename = filename;
    this.name = name;
    this.image = image;
  }
  eq(other) {
    return this.filename === other.filename && this.name === other.name && this.image === other.image;
  }
  toDOM() {
    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'cm-attachment-link';
    button.title = this.name;
    const label = document.createElement('span');
    label.className = 'cm-attachment-label';
    label.textContent = this.name;
    button.append(label);
    button.addEventListener('mousedown', event => { event.preventDefault(); });
    button.addEventListener('click', () => {
      handler()?.postMessage({ action: 'open', filename: this.filename, name: this.name, image: this.image })
        .catch(() => showToast('attachment.openFailed'));
    });
    return button;
  }
  ignoreEvent(event) { return !event.type.startsWith('drag') && event.type !== 'drop'; }
}

const matches = new MatchDecorator({
  regexp: reference,
  decoration: ([, image, label, filename]) => Decoration.replace({
    widget: new AttachmentLink(filename, label.replace(/\\([\\[\]])/g, '$1'), image === '!')
  })
});
const links = ViewPlugin.fromClass(class {
  constructor(view) { this.decorations = matches.createDeco(view); }
  update(update) { this.decorations = matches.updateDeco(update, this.decorations); }
}, {
  decorations: plugin => plugin.decorations,
  provide: plugin => EditorView.atomicRanges.of(view => view.plugin(plugin)?.decorations ?? Decoration.none)
});

// Keep the original target across edits and note navigation while files load.
const begin = StateEffect.define();
const end = StateEffect.define();
const bookmarks = StateField.define({
  create: () => new Map(),
  update(ranges, transaction) {
    const effects = transaction.effects.filter(effect => effect.is(begin) || effect.is(end));
    if (!effects.length && (!transaction.docChanged || !ranges.size)) return ranges;
    const next = new Map();
    for (const [id, range] of ranges) next.set(id, range.map(transaction.changes, 1));
    for (const effect of effects) {
      if (effect.is(begin)) next.set(effect.value.id, effect.value.range);
      else next.delete(effect.value);
    }
    return next;
  }
});

async function insertAttachments(view, range, load, replaceTrigger = false) {
  const snapshot = app.state;
  const note = current();
  const id = Symbol();
  const trigger = replaceTrigger ? view.state.sliceDoc(range.from, range.to) : null;
  view.dispatch({ effects: begin.of({ id, range }) });
  let items, failed;
  try { ({ items, failed } = await load()); }
  catch { items = []; failed = true; }
  if (app.state !== snapshot || !snapshot.notes.includes(note)) return;
  const visible = snapshot.selected === note.id ? app.editor : null;
  const cached = visible ? null : app.editorCache.get(note.id);
  const state = visible?.state ?? cached?.state;
  const target = state?.field(bookmarks).get(id);
  if (!target) return;
  const spec = { effects: end.of(id) };
  if (items.length && (trigger === null || state.sliceDoc(target.from, target.to) === trigger)) {
    const insert = items.map(referenceText).join(' ');
    const main = state.selection.main;
    const follow = main.eq(target) || (trigger !== null && main.empty && main.head === target.to);
    Object.assign(spec, {
      changes: { from: target.from, to: target.to, insert },
      userEvent: 'input.attachment',
      annotations: isolateHistory.of('full'),
      ...(follow && { selection: { anchor: target.from + insert.length }, scrollIntoView: true })
    });
  }
  if (visible) visible.dispatch(spec);
  else {
    updateCachedEditor(cached, spec);
    if (spec.changes) {
      note.content = cached.state.doc.toString();
      note.updated = new Date().toISOString();
      persist();
    }
  }
  if (failed) showToast('attachment.importFailed');
}

export function attachmentOption(query) {
  if (!handler() || !'attach'.startsWith(query)) return null;
  return {
    label: '@attach',
    detail: t('attachment.choose'),
    apply(view, _completion, from, to) {
      insertAttachments(view, EditorSelection.range(from, to), () => handler().postMessage({ action: 'choose' }), true);
    }
  };
}

function readImage(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result.slice(reader.result.indexOf(',') + 1));
    reader.onerror = reader.onabort = reject;
    reader.readAsDataURL(file);
  });
}

async function importImages(files) {
  const items = [];
  let failed = !files.length;
  for (const file of files) {
    if (!file.size || file.size > maxImageBytes) { failed = true; continue; }
    try {
      const data = await readImage(file);
      items.push(await handler().postMessage({ action: 'import-image', data, name: file.name }));
    } catch { failed = true; }
  }
  return { items, failed };
}

const setDropPosition = StateEffect.define();
const dropPosition = StateField.define({
  create: () => null,
  update(position, transaction) {
    for (const effect of transaction.effects) if (effect.is(setDropPosition)) return effect.value;
    return position === null ? null : transaction.changes.mapPos(position);
  }
});
const dropMarker = layer({
  above: true,
  update: update => update.startState.field(dropPosition) !== update.state.field(dropPosition),
  markers(view) {
    const pos = view.state.field(dropPosition);
    return pos === null ? [] : RectangleMarker.forRange(view, 'cm-attachment-drop', EditorSelection.cursor(pos));
  }
});

function moveDropMarker(view, pos) {
  if (view.state.field(dropPosition) !== pos) view.dispatch({ effects: setDropPosition.of(pos) });
}

const hasFiles = event => event.dataTransfer?.types.includes('Files');
const supportedImageName = /\.(?:apng|avif|bmp|gif|heic|heif|ico|jpe?g|png|tiff?|webp)$/i;
const canBeImage = file => file.type.startsWith('image/') || supportedImageName.test(file.name);
function positionAt(view, event) {
  const pos = view.posAtCoords({ x: event.clientX, y: event.clientY }, false);
  return taskContentPosition(view.state, nearestEditablePosition(view.state.doc, pos, pos, true));
}

const input = Prec.highest(EditorView.domEventHandlers({
  paste(event, view) {
    const files = Array.from(event.clipboardData?.files ?? []).filter(canBeImage);
    if (!handler() || !app.state || !files.length) return false;
    insertAttachments(view, view.state.selection.main, () => importImages(files));
    return true;
  },
  dragover(event, view) {
    if (!handler() || !app.state || !hasFiles(event)) return false;
    // File data is protected until drop. Some sources expose no MIME type here.
    const items = Array.from(event.dataTransfer.items).filter(item => item.kind === 'file');
    const canDrop = !items.length || items.some(item => !item.type || item.type === 'application/octet-stream' || item.type.startsWith('image/'));
    moveDropMarker(view, canDrop ? positionAt(view, event) : null);
    if (canDrop) event.dataTransfer.dropEffect = 'copy';
    return canDrop;
  },
  dragleave(event, view) {
    if (!(event.relatedTarget instanceof Node) || !view.contentDOM.contains(event.relatedTarget)) moveDropMarker(view, null);
    return false;
  },
  dragend(_event, view) { moveDropMarker(view, null); return false; },
  drop(event, view) {
    if (!handler() || !app.state || !hasFiles(event)) return false;
    const files = Array.from(event.dataTransfer.files).filter(canBeImage);
    moveDropMarker(view, null);
    if (!files.length) return false;
    const pos = positionAt(view, event);
    view.focus();
    view.dispatch({ selection: { anchor: pos } });
    insertAttachments(view, EditorSelection.cursor(pos), () => importImages(files));
    return true;
  }
}));

export const attachments = [bookmarks, links, dropPosition, dropMarker, input];
