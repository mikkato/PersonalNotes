/**
 * SearchBar — brief §3.1: 140ms debounce for local FTS (not network; longer
 * debounce = perceived lag). Esc clears the field without closing the panel
 * (VS Code pattern, §3.2). Result count + time rendered by the caller above
 * the filters («142 заметки · 8ms»).
 */
import { h, clear } from './h';
import { debounceValue } from '../lib/debounce';
import { parseQuery, compileFtsMatch, type ParsedQuery } from '../lib/search';

/** Debounce per brief §3.1: 120–150ms → 140ms. */
export const SEARCH_DEBOUNCE_MS = 140;

export interface SearchQueryEvent {
  raw: string;
  parsed: ParsedQuery;
  ftsMatch: string;
}

export interface SearchBar {
  root: HTMLElement;
  input: HTMLInputElement;
  setValue(v: string): void;
  focusSelf(): void;
  /** fire immediately (Ctrl+F re-run) */
  runNow(): void;
  destroy(): void;
}

export function mountSearchBar(
  mountEl: HTMLElement,
  onQuery: (q: SearchQueryEvent) => void,
  opts: { debounceMs?: number } = {},
): SearchBar {
  const input = h('input.search-input', {
    type: 'search',
    placeholder: 'Поиск… tag:папка:!pinned',
    'aria-label': 'Поиск по заметкам',
    role: 'searchbox',
    autocomplete: 'off',
  }) as HTMLInputElement;

  const emit = (raw: string) => {
    const parsed = parseQuery(raw);
    onQuery({ raw, parsed, ftsMatch: compileFtsMatch(parsed) });
  };
  const debounced = debounceValue(emit, opts.debounceMs ?? SEARCH_DEBOUNCE_MS);

  input.addEventListener('input', () => debounced(input.value));
  input.addEventListener('keydown', (ev) => {
    const e = ev as KeyboardEvent;
    if (e.key === 'Escape') {
      // clear field, don't close the panel
      input.value = '';
      debounced.cancel();
      emit('');
      e.stopPropagation();
    } else if (e.key === 'Enter') {
      debounced.flush();
      emit(input.value);
    }
  });

  const root = h('div.searchbar', { role: 'search' }, input);
  clear(mountEl);
  mountEl.appendChild(root);

  return {
    root,
    input,
    setValue(v) {
      input.value = v;
      debounced(v);
    },
    focusSelf() {
      input.focus();
      input.select();
    },
    runNow() {
      debounced.cancel();
      emit(input.value);
    },
    destroy() {
      debounced.cancel();
      root.remove();
    },
  };
}
