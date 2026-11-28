/**
 * Frozen keyboard shortcut registry — UI brief §6.
 * One keymap: combo → command → when-condition (list/editor/global).
 * Rendering hotkeys in the command palette reads from this registry (§6 methodik).
 */

export type KeymapContext = 'global' | 'list' | 'editor';

export interface KeyBinding {
  /** Normalized combo string, e.g. "Ctrl+Shift+P", "Alt+ArrowLeft", "Escape". */
  combo: string;
  command: string;
  when: KeymapContext;
}

/**
 * Never-bind list (brief §6.4): browser-reserved or context-destructive.
 * register() throws on any of these.
 */
export const NEVER_BIND: readonly string[] = [
  'Ctrl+W', // close tab
  'Ctrl+T', // new tab
  'Ctrl+L', // address bar
  'Ctrl+R', // reload
];

/** The frozen map from brief §6.2 (Windows-first, Ctrl = Cmd). */
export const FROZEN_BINDINGS: readonly KeyBinding[] = Object.freeze([
  { combo: 'Ctrl+N', command: 'note.new', when: 'global' },
  { combo: 'Ctrl+K', command: 'commandPalette.open', when: 'global' },
  { combo: 'Ctrl+Shift+P', command: 'commandPalette.open', when: 'global' },
  { combo: 'Ctrl+O', command: 'quickSwitcher.open', when: 'global' },
  { combo: 'Ctrl+F', command: 'search.focus', when: 'global' },
  { combo: 'Ctrl+E', command: 'editor.togglePreview', when: 'global' },
  { combo: 'Ctrl+S', command: 'editor.forceSave', when: 'global' },
  { combo: 'Ctrl+Shift+D', command: 'theme.cycle', when: 'global' },
  { combo: 'Ctrl+B', command: 'editor.bold', when: 'editor' },
  { combo: 'Ctrl+I', command: 'editor.italic', when: 'editor' },
  { combo: 'Ctrl+Shift+T', command: 'editor.toggleCheckbox', when: 'editor' },
  { combo: 'Tab', command: 'editor.indent', when: 'editor' },
  { combo: 'Shift+Tab', command: 'editor.outdent', when: 'editor' },
  { combo: 'Alt+ArrowLeft', command: 'nav.historyBack', when: 'global' },
  { combo: 'Alt+ArrowRight', command: 'nav.historyForward', when: 'global' },
  { combo: 'Escape', command: 'overlay.close', when: 'global' },
  { combo: 'Ctrl+.', command: 'ui.cyclePaneFocus', when: 'global' },
  // §6.3 list navigation
  { combo: 'ArrowUp', command: 'list.moveUp', when: 'list' },
  { combo: 'ArrowDown', command: 'list.moveDown', when: 'list' },
  { combo: 'Enter', command: 'list.openNote', when: 'list' },
  { combo: 'Escape', command: 'list.backFromEditor', when: 'list' },
  { combo: 'Delete', command: 'list.softDelete', when: 'list' },
] as const);

/**
 * Normalize a KeyboardEvent (or parts) to our combo string:
 * modifiers in order Ctrl+Shift+Alt+Meta, key capitalized; letter keys uppercase,
 * named keys kept as KeyboardEvent.key (ArrowLeft, Escape, Enter, Tab, '.', ',').
 */
export function normalizeCombo(ev: {
  ctrlKey: boolean;
  metaKey: boolean;
  shiftKey: boolean;
  altKey: boolean;
  key: string;
}): string {
  const parts: string[] = [];
  if (ev.ctrlKey || ev.metaKey) parts.push('Ctrl'); // Ctrl = Cmd (Windows-first)
  if (ev.shiftKey) parts.push('Shift');
  if (ev.altKey) parts.push('Alt');
  let key = ev.key;
  if (key === 'Control' || key === 'Shift' || key === 'Alt' || key === 'Meta') return '';
  if (key.length === 1) key = key.toUpperCase();
  parts.push(key);
  return parts.join('+');
}

export function isNeverBind(combo: string): boolean {
  return NEVER_BIND.includes(combo);
}

export interface Keymap {
  register(binding: KeyBinding): void;
  unregister(combo: string, when: KeymapContext): void;
  /** Returns command name or null. */
  dispatch(ev: {
    ctrlKey: boolean;
    metaKey: boolean;
    shiftKey: boolean;
    altKey: boolean;
    key: string;
  }, context: KeymapContext): string | null;
  /** All bindings whose command matches (for palette hotkey rendering). */
  hotkeyFor(command: string): string | null;
  bindings(): readonly KeyBinding[];
}

export function createKeymap(
  initial: readonly KeyBinding[] = FROZEN_BINDINGS,
): Keymap {
  const table = new Map<string, KeyBinding[]>(); // "when|combo" → bindings
  const add = (b: KeyBinding) => {
    const k = `${b.when}|${b.combo}`;
    const arr = table.get(k) ?? [];
    if (!arr.some((x) => x.command === b.command)) arr.push(b);
    table.set(k, arr);
  };
  for (const b of initial) {
    if (isNeverBind(b.combo)) {
      throw new Error(`Never-bind: ${b.combo} (brief §6.4)`);
    }
    add(b);
  }

  return {
    register(binding) {
      if (isNeverBind(binding.combo)) {
        throw new Error(`Never-bind: ${binding.combo} (brief §6.4)`);
      }
      add(binding);
    },
    unregister(combo, when) {
      const k = `${when}|${combo}`;
      const arr = table.get(k);
      if (!arr || arr.length === 0) return;
      table.delete(k);
    },
    dispatch(ev, context) {
      const combo = normalizeCombo(ev);
      if (!combo) return null;
      // context-specific wins over global
      const scoped = table.get(`${context}|${combo}`);
      if (scoped && scoped[0]) return scoped[0].command;
      if (context !== 'global') {
        const global = table.get(`global|${combo}`);
        if (global && global[0]) return global[0].command;
      }
      return null;
    },
    hotkeyFor(command) {
      for (const arr of table.values()) {
        for (const b of arr) if (b.command === command) return b.combo;
      }
      return null;
    },
    bindings() {
      const out: KeyBinding[] = [];
      for (const arr of table.values()) out.push(...arr);
      return Object.freeze(out);
    },
  };
}
