import { describe, it, expect } from 'vitest';
import {
  createKeymap,
  normalizeCombo,
  isNeverBind,
  NEVER_BIND,
  FROZEN_BINDINGS,
} from '../src/lib/keymap';

const ev = (key: string, mods: { ctrl?: boolean; shift?: boolean; alt?: boolean; meta?: boolean } = {}) => ({
  key,
  ctrlKey: !!mods.ctrl,
  shiftKey: !!mods.shift,
  altKey: !!mods.alt,
  metaKey: !!mods.meta,
});

describe('keymap — frozen registry (brief §6)', () => {
  it('has the frozen combos from the brief', () => {
    const km = createKeymap();
    expect(km.dispatch(ev('k', { ctrl: true }), 'global')).toBe('commandPalette.open');
    expect(km.dispatch(ev('p', { ctrl: true, shift: true }), 'global')).toBe('commandPalette.open');
    expect(km.dispatch(ev('o', { ctrl: true }), 'global')).toBe('quickSwitcher.open');
    expect(km.dispatch(ev('n', { ctrl: true }), 'global')).toBe('note.new');
    expect(km.dispatch(ev('e', { ctrl: true }), 'global')).toBe('editor.togglePreview');
    expect(km.dispatch(ev('f', { ctrl: true }), 'global')).toBe('search.focus');
    expect(km.dispatch(ev('b', { ctrl: true }), 'editor')).toBe('editor.bold');
    expect(km.dispatch(ev('i', { ctrl: true }), 'editor')).toBe('editor.italic');
    expect(km.dispatch(ev('.', { ctrl: true }), 'global')).toBe('ui.cyclePaneFocus');
    expect(km.dispatch(ev('ArrowLeft', { alt: true }), 'global')).toBe('nav.historyBack');
    expect(km.hotkeyFor('note.new')).toBe('Ctrl+N');
  });

  it('Cmd counts as Ctrl (Windows-first, Ctrl=Cmd)', () => {
    const km = createKeymap();
    expect(km.dispatch({ key: 'k', ctrlKey: false, metaKey: true, shiftKey: false, altKey: false }, 'global'))
      .toBe('commandPalette.open');
  });

  it('context-specific beats global; global escapes from scoped', () => {
    const km = createKeymap();
    // Escape in list → list command; Escape in global overlay → overlay.close
    expect(km.dispatch(ev('Escape'), 'list')).toBe('list.backFromEditor');
    expect(km.dispatch(ev('Escape'), 'global')).toBe('overlay.close');
    // Ctrl+N works even from editor context (global fallback)
    expect(km.dispatch(ev('n', { ctrl: true }), 'editor')).toBe('note.new');
  });

  it('unknown combos return null', () => {
    const km = createKeymap();
    expect(km.dispatch(ev('j'), 'global')).toBeNull();
  });

  it('never-bind guard: registration throws for Ctrl+W/T/L/R', () => {
    const km = createKeymap();
    for (const combo of NEVER_BIND) {
      expect(isNeverBind(combo)).toBe(true);
      expect(() => km.register({ combo, command: 'x', when: 'global' })).toThrow(/Never-bind/);
    }
  });

  it('frozen initial set also rejects a tampered never-bind entry', () => {
    expect(() =>
      createKeymap([...FROZEN_BINDINGS, { combo: 'Ctrl+W', command: 'bad', when: 'global' }]),
    ).toThrow(/Never-bind/);
  });

  it('register/unregister round-trip', () => {
    const km = createKeymap();
    km.register({ combo: 'Ctrl+G', command: 'test.go', when: 'global' });
    expect(km.dispatch(ev('g', { ctrl: true }), 'global')).toBe('test.go');
    km.unregister('Ctrl+G', 'global');
    expect(km.dispatch(ev('g', { ctrl: true }), 'global')).toBeNull();
  });

  it('normalizeCombo ordering + bare modifiers → empty', () => {
    expect(normalizeCombo(ev('D', { ctrl: true, shift: true }))).toBe('Ctrl+Shift+D');
    expect(normalizeCombo(ev('Tab', { shift: true }))).toBe('Shift+Tab');
    expect(normalizeCombo(ev('Control', { ctrl: true }))).toBe('');
  });
});
