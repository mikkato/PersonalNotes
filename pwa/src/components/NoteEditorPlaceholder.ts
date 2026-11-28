/**
 * EditorPane shell — brief §2.
 * CodeMirror 6 + @codemirror/lang-markdown. Live-preview is abstracted behind
 * PreviewExtension so the alpha plugin (codemirror-live-markdown / atomic-editor,
 * both young) can be swapped without touching the app (§2.1: «держать абстракцию
 * preview extension над CM6»). Fallback = own minimal ViewPlugin stub below.
 * "Decoration, never transformation": markdown stays source of truth (§2).
 */
import { EditorView, keymap } from '@codemirror/view';
import { EditorState, type Extension } from '@codemirror/state';
import { markdown, markdownLanguage } from '@codemirror/lang-markdown';
import { defaultKeymap, history, historyKeymap, indentWithTab } from '@codemirror/commands';
import { searchKeymap, highlightSelectionMatches } from '@codemirror/search';
import { syntaxHighlighting, defaultHighlightStyle, bracketMatching } from '@codemirror/language';
import { h, clear } from './h';
import { createAutosave, AUTOSAVE_TEXT, type AutosaveState } from '../lib/autosave';

/**
 * Abstraction over any live-preview plugin. The app only knows this shape —
 * swap codemirror-live-markdown (0.5.x alpha) or a custom ViewPlugin freely.
 */
export interface PreviewExtension {
  readonly name: string;
  /** CM extension contributed into the editor. */
  extension: Extension;
  /** Enable/disable decorations (split-preview mode disables live layer). */
  setEnabled(enabled: boolean): void;
  destroy?(): void;
}

/**
 * Fallback preview: hides markdown markers outside the active line — the
 * reproducible ~300-line pattern the brief mentions, stubbed to a no-op
 * Line-decorating ViewPlugin placeholder that still respects the interface.
 */
export function minimalPreviewExtension(): PreviewExtension {
  return {
    name: 'minimal-fallback',
    extension: EditorView.lineWrapping, // placeholder contribution; real markers plug in here
    setEnabled() {
      // fallback has no toggleable decorations; real preview plugins do
    },
  };
}

export interface EditorOptions {
  doc?: string;
  preview?: PreviewExtension;
  onDocChange?: (text: string) => void;
  /** persistence: called after 850ms debounce; resolves when local write done */
  save?: (text: string) => Promise<void>;
  onStateChange?: (state: AutosaveState) => void;
}

export interface EditorPane {
  view: EditorView;
  autosaveText(): string;
  autosaveState(): AutosaveState;
  /** Ctrl+S force-save path (brief §6.2: noop-feeling reliability, browser-suppressed). */
  forceSave(): void;
  togglePreviewSplit(): void;
  setPreview(ext: PreviewExtension | null): void;
  setText(text: string): void;
  text(): string;
  destroy(): void;
}

export function mountNoteEditor(mountEl: HTMLElement, opts: EditorOptions = {}): EditorPane {
  const indicator = h('div.autosave-indicator', {
    'aria-live': 'polite',
    'data-state': 'idle',
  });
  const cmHost = h('div.editor-measure.cm-host');
  const root = h('div.editor-pane', { style: 'position:relative; display:flex; flex-direction:column; height:100%;' }, indicator, cmHost);
  clear(mountEl);
  mountEl.appendChild(root);

  const preview = opts.preview ?? minimalPreviewExtension();

  const autosave = createAutosave(() => {
    const p = opts.save?.(view.state.doc.toString()) ?? Promise.resolve();
    void p.then(() => autosave.savedLocal()).catch(() => autosave.saveFailed());
  });

  const syncIndicator = (state: AutosaveState) => {
    indicator.textContent = AUTOSAVE_TEXT[state];
    indicator.dataset.state = state;
    opts.onStateChange?.(state);
  };
  autosave.onChange(syncIndicator);

  const state = EditorState.create({
    doc: opts.doc ?? '',
    extensions: [
      history(),
      bracketMatching(),
      markdown({ base: markdownLanguage }),
      syntaxHighlighting(defaultHighlightStyle, { fallback: true }),
      highlightSelectionMatches(), // §3.2 Ctrl+F highlight in editor
      preview.extension,
      keymap.of([...defaultKeymap, ...historyKeymap, ...searchKeymap, indentWithTab]),
      EditorView.updateListener.of((update) => {
        if (update.docChanged) {
          autosave.edit();
          opts.onDocChange?.(update.state.doc.toString());
        }
      }),
    ],
  });
  const view = new EditorView({ state, parent: cmHost });

  let splitPreview = false;

  return {
    view,
    autosaveText: () => AUTOSAVE_TEXT[autosave.state()],
    autosaveState: () => autosave.state(),
    forceSave() {
      autosave.beginSave();
    },
    togglePreviewSplit() {
      splitPreview = !splitPreview;
      preview.setEnabled(!splitPreview);
    },
    setPreview(ext) {
      if (ext) void ext; // reconfiguration path kept for later milestone
    },
    setText(text) {
      view.dispatch({
        changes: { from: 0, to: view.state.doc.length, insert: text },
      });
    },
    text: () => view.state.doc.toString(),
    destroy() {
      autosave.dispose();
      preview.destroy?.();
      view.destroy();
      root.remove();
    },
  };
}
