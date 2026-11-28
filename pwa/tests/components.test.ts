import { describe, it, expect, vi } from 'vitest';
import { mountAppShell, layoutForWidth } from '../src/components/AppShell';
import { renderNoteRow } from '../src/components/NoteListRow';
import { mountStatusBar, syncStatusText } from '../src/components/StatusBar';
import { mountTagChips } from '../src/components/TagChips';
import { displayFor } from '../src/lib/e2ee-ux';
import { initTheme, type ThemeEnv } from '../src/lib/theme';
import { ENVELOPE } from '../src/types';
import type { ItemWire, SealedMeta, OpenMeta } from '../src/types';

function fakeTheme(): ReturnType<typeof initTheme> {
  const root = document.createElement('html');
  const env: ThemeEnv = {
    root,
    storage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
    matchMedia: null,
  };
  return initTheme(env);
}

describe('layout breakpoints (brief §8.1)', () => {
  it('container-width classes', () => {
    expect(layoutForWidth(1440)).toBe('layout-3');
    expect(layoutForWidth(1280)).toBe('layout-3');
    expect(layoutForWidth(1279)).toBe('layout-3-rail');
    expect(layoutForWidth(1024)).toBe('layout-3-rail');
    expect(layoutForWidth(1023)).toBe('layout-2');
    expect(layoutForWidth(768)).toBe('layout-2');
    expect(layoutForWidth(767)).toBe('layout-1');
  });
});

describe('AppShell', () => {
  it('mounts three panes; toggles set aria-pressed and inert', () => {
    (globalThis as Record<string, unknown>).ResizeObserver = class {
      observe() {}
      disconnect() {}
    };
    // jsdom: clientWidth=0 → shell falls back to window.innerWidth
    Object.defineProperty(window, 'innerWidth', { value: 1440, configurable: true });
    const host = document.createElement('div');
    document.body.appendChild(host);
    const shell = mountAppShell(host, { theme: fakeTheme() });
    expect(host.querySelector('.pane-nav')).toBeTruthy();
    expect(host.querySelector('.pane-list')).toBeTruthy();
    expect(host.querySelector('.pane-editor')).toBeTruthy();
    expect(host.querySelector('.app-shell')?.classList.contains('layout-3')).toBe(true);

    shell.toggleHideNav();
    const nav = host.querySelector<HTMLElement>('.pane-nav')!;
    expect(nav.inert).toBe(true);
    expect(host.querySelector('.toggle-nav')?.getAttribute('aria-pressed')).toBe('true');
    shell.toggleHideNav();
    expect(nav.inert).toBe(false);

    shell.toggleFocusMode();
    expect(host.querySelector('.app-shell')?.classList.contains('focus-mode')).toBe(true);
    expect(host.querySelector('.pane-list')!.hasAttribute('inert') || (host.querySelector('.pane-list') as HTMLElement).inert).toBe(true);
    shell.destroy();
  });
});

describe('NoteListRow (§1.2, §7.1)', () => {
  it('renders three lines + selected state + untitled italic class', () => {
    const row = renderNoteRow({
      id: '01ABC',
      display: displayFor('decrypted', { title: 'Идея', tags: ['work'] }),
      preview: 'текст превью',
      dateLabel: '28 ноя',
      pinned: false,
      selected: true,
    });
    expect(row.classList.contains('is-selected')).toBe(true);
    expect(row.querySelector('.note-row__title')?.textContent).toBe('Идея');
    expect(row.querySelector('.note-row__preview')?.textContent).toBe('текст превью');
    expect(row.querySelector('.note-row__meta')?.textContent).toContain('#work');
    expect(row.getAttribute('role')).toBe('option');

    const locked = renderNoteRow({
      id: '01DEF',
      display: displayFor('locked', null),
      preview: '',
      dateLabel: '',
      pinned: false,
      selected: false,
    });
    expect(locked.querySelector('.note-row__title')?.classList.contains('is-untitled')).toBe(true);
    expect(locked.querySelector('.note-row__title')?.textContent).toBe('Без названия');
    // tags from ciphertext are not rendered
    expect(locked.querySelector('.note-row__meta')?.textContent).not.toContain('#');
  });
});

describe('StatusBar (§7.4)', () => {
  it('exact text: Синхронизировано ✓ · N в очереди · offline', () => {
    expect(syncStatusText({ online: true, queued: 0, conflicts: 0, synced: true })).toBe('Синхронизировано ✓');
    expect(syncStatusText({ online: true, queued: 3, conflicts: 0, synced: true })).toBe('Синхронизировано ✓ · 3 в очереди');
    expect(syncStatusText({ online: false, queued: 3, conflicts: 0, synced: true })).toBe('offline');
  });
  it('conflict badge appears (never toast-and-forget)', () => {
    const host = document.createElement('div');
    const bar = mountStatusBar(host);
    bar.update({ online: true, queued: 0, conflicts: 2, synced: true });
    const badge = host.querySelector('.conflict-badge') as HTMLElement;
    expect(badge.hidden).toBe(false);
    expect(badge.textContent).toContain('2');
    bar.update({ online: true, queued: 0, conflicts: 0, synced: true });
    expect(badge.hidden).toBe(true);
  });
});

describe('TagChips (§3.4)', () => {
  it('renders removable chips + reset, hides when no filters', () => {
    const host = document.createElement('div');
    const onRemoveTag = vi.fn();
    const onResetAll = vi.fn();
    const chips = mountTagChips(host, { onRemoveTag, onResetAll });
    chips.render({ tags: ['работа'], folder: 'идеи', notPinned: true, text: [] });
    expect(host.querySelectorAll('.chip').length).toBe(4); // folder + tag + notPinned + reset
    const removeBtns = host.querySelectorAll('.chip button');
    (removeBtns[1] as HTMLElement).click(); // the #работа chip
    expect(onRemoveTag).toHaveBeenCalledWith('работа');
    (host.querySelector('.chip--reset') as HTMLElement).click();
    expect(onResetAll).toHaveBeenCalled();
    chips.render({ tags: [], text: [] });
    expect((host.querySelector('.chips') as HTMLElement).hidden).toBe(true);
  });
});

describe('wire types compile-shape (PROTOCOL §2/§3)', () => {
  it('sealedMeta/openMeta/item literals match the contract fields exactly', () => {
    const meta: SealedMeta = {
      title: 't',
      tags: ['a', 'b'],
      pinned: false,
      folderId: null,
      markdown: true,
      deleted: false,
      trashedAt: null,
    };
    const open: OpenMeta = { deleted: false, sortKey: '0|hV', folderOpenId: null, published: false };
    const item: ItemWire = {
      id: '01JZ0000000000000000000000',
      kind: 'note',
      body: 'AQ==', // base64 envelope placeholder
      openMeta: open,
      version: 1,
      updatedAt: '2026-11-28T00:00:00.000Z',
    };
    expect(Object.keys(meta).sort()).toEqual(
      ['deleted', 'folderId', 'markdown', 'pinned', 'tags', 'title', 'trashedAt'],
    );
    expect(Object.keys(open).sort()).toEqual(['deleted', 'folderOpenId', 'published', 'sortKey']);
    expect(ENVELOPE.WRAPPED_DEK_LEN).toBe(24 + 24 + 32 + 16);
    expect(ENVELOPE.VERSION_BYTE).toBe(0x01);
    expect(item.body).toBeTruthy();
  });
});
