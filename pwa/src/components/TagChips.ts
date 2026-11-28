/**
 * Removable active-filter chips — brief §3.4: chips over the list, × on the
 * right, «Сбросить всё» at the end. State mirrored from the parsed query.
 */
import { h, clear } from './h';
import type { ParsedQuery } from '../lib/search';

export interface TagChipsOptions {
  onRemoveTag?: (tag: string) => void;
  onRemoveFolder?: () => void;
  onRemoveNotPinned?: () => void;
  onResetAll?: () => void;
}

export interface TagChips {
  root: HTMLElement;
  render(query: ParsedQuery): void;
  destroy(): void;
}

function chip(label: string, onRemove: () => void, extraClass = ''): HTMLElement {
  const btn = h('button', { 'aria-label': `Убрать фильтр ${label}` }, '×');
  btn.addEventListener('click', onRemove);
  return h(`span.chip${extraClass}`, { role: 'status' }, label, btn);
}

export function mountTagChips(mountEl: HTMLElement, opts: TagChipsOptions = {}): TagChips {
  const root = h('div.chips', { 'aria-label': 'Активные фильтры' });
  clear(mountEl);
  mountEl.appendChild(root);

  return {
    root,
    render(query: ParsedQuery) {
      clear(root);
      const has =
        query.tags.length > 0 || query.folder !== undefined || query.notPinned === true;
      root.hidden = !has;
      if (!has) return;
      if (query.folder !== undefined) {
        root.appendChild(chip(`папка: ${query.folder}`, () => opts.onRemoveFolder?.()));
      }
      for (const t of query.tags) {
        root.appendChild(chip(`#${t}`, () => opts.onRemoveTag?.(t)));
      }
      if (query.notPinned) {
        root.appendChild(chip('не закреплённые', () => opts.onRemoveNotPinned?.()));
      }
      const reset = h('button.chip.chip--reset', null, 'Сбросить всё');
      reset.addEventListener('click', () => opts.onResetAll?.());
      root.appendChild(reset);
    },
    destroy() {
      root.remove();
    },
  };
}
