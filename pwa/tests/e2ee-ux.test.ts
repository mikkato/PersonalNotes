import { describe, it, expect } from 'vitest';
import {
  displayFor,
  conflictCopyTitle,
  conflictCopyTitleUnique,
  conflictAction,
  UNTITLED,
} from '../src/lib/e2ee-ux';

const D = (y: number, m: number, d: number) => new Date(y, m - 1, d);

describe('e2ee-ux (brief §7)', () => {
  it('locked/decrypting → «Без названия» placeholder, tags hidden, unsearchable', () => {
    for (const s of ['locked', 'decrypting'] as const) {
      const d = displayFor(s, null);
      expect(d.title).toBe(UNTITLED);
      expect(d.titleIsPlaceholder).toBe(true);
      expect(d.showTags).toBe(false);
      expect(d.searchable).toBe(false);
      expect(d.showLockIcon).toBe(false);
    }
  });

  it('failed decrypt → lock icon + per-note unlock, app not blocked', () => {
    const d = displayFor('failed', null);
    expect(d.title).toBe(UNTITLED);
    expect(d.showLockIcon).toBe(true);
    expect(d.showPerNoteUnlock).toBe(true);
    expect(d.searchable).toBe(false);
  });

  it('decrypted → real title+tags; empty title honestly «Без названия»', () => {
    const d = displayFor('decrypted', { title: 'Идеи', tags: ['a', 'b'] });
    expect(d.title).toBe('Идеи');
    expect(d.titleIsPlaceholder).toBe(false);
    expect(d.showTags).toBe(true);
    expect(d.tags).toEqual(['a', 'b']);
    expect(d.searchable).toBe(true);

    const empty = displayFor('decrypted', { title: '   ', tags: [] });
    expect(empty.title).toBe(UNTITLED);
    expect(empty.titleIsPlaceholder).toBe(true);
  });

  it('conflict copy naming: "Заголовок (конфликт 2026-11-28)"', () => {
    expect(conflictCopyTitle('Идеи', D(2026, 11, 28))).toBe('Идеи (конфликт 2026-11-28)');
    expect(conflictCopyTitle(null, D(2026, 1, 5))).toBe('Без названия (конфликт 2026-01-05)');
    expect(conflictCopyTitle('', D(2026, 12, 1))).toBe('Без названия (конфликт 2026-12-01)');
  });

  it('never double-suffixes; re-strips old suffix before appending', () => {
    const once = conflictCopyTitle('Идеи', D(2026, 11, 28));
    const twice = conflictCopyTitle(once, D(2026, 11, 29));
    expect(twice).toBe('Идеи (конфликт 2026-11-29)');
  });

  it('unique conflict titles get counters', () => {
    const taken = ['Идеи (конфликт 2026-11-28)'];
    expect(conflictCopyTitleUnique('Идеи', taken, D(2026, 11, 28))).toBe(
      'Идеи (конфликт 2026-11-28 2)',
    );
    expect(
      conflictCopyTitleUnique('Идеи', [...taken, 'Идеи (конфликт 2026-11-28 2)'], D(2026, 11, 28)),
    ).toBe('Идеи (конфликт 2026-11-28 3)');
  });

  it('Standard Notes rule: open note never shifts → conflict copy', () => {
    expect(conflictAction(true)).toBe('create-copy');
    expect(conflictAction(false)).toBe('replace');
  });
});
