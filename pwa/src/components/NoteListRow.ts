/**
 * One note-list row — brief §1.2: height 68px (--row-h), three lines:
 * title (600/14px) → preview 1–2 lines (13px muted, line-clamp) → meta
 * (date + tags, 12px muted). Selected: --surface-raised + 3px accent bar.
 * Locked/undecrypted: italic muted «Без названия» (§7.1), 🔒 on decrypt fail (§7.4).
 */
import { h } from './h';
import type { NoteDisplay } from '../lib/e2ee-ux';

export interface RowData {
  id: string;
  display: NoteDisplay;
  preview: string; // plaintext preview ('' when locked)
  dateLabel: string;
  pinned: boolean;
  selected: boolean;
  /** snippet highlight ranges from FTS5 snippet() — plain text w/ <mark> markers as ** pairs for now */
}

export function renderNoteRow(
  data: RowData,
  onSelect?: (id: string) => void,
): HTMLElement {
  const metaChildren = [data.dateLabel];
  if (data.display.showTags) {
    for (const t of data.display.tags.slice(0, 3)) metaChildren.push(`#${t}`);
  }
  const row = h(
    `div.note-row${data.selected ? '.is-selected' : ''}`,
    {
      role: 'option',
      'aria-selected': String(data.selected),
      'aria-label': data.display.title,
      tabindex: data.selected ? '0' : '-1',
      dataset: { noteId: data.id },
    },
    h(
      `div.note-row__title${data.display.titleIsPlaceholder ? '.is-untitled' : ''}`,
      null,
      data.display.showLockIcon ? '🔒 ' : '',
      data.pinned ? '📌 ' : '',
      data.display.title,
    ),
    h('div.note-row__preview', null, data.preview),
    h('div.note-row__meta', null, ...metaChildren),
  );
  row.addEventListener('click', () => onSelect?.(data.id));
  return row;
}
