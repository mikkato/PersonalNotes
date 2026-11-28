/**
 * Debounce + autosave state machine — UI brief §2.2.3 (SPEC §2.3 semantics).
 * States: idle → dirty → saving → savedLocal → savedSynced.
 * "Saved" must mean server truth (saasui rule; E2EE-critical: local outbox ≠ saved),
 * so «Синхронизировано» only after sync ack; before that — «Сохранено (локально)».
 */

export type AutosaveState =
  | 'idle'
  | 'dirty'
  | 'saving'
  | 'savedLocal'
  | 'savedSynced';

/** Exact status-bar texts from brief §2.2.3 (never a spinner, inline text). */
export const AUTOSAVE_TEXT: Readonly<Record<AutosaveState, string>> = Object.freeze({
  idle: '',
  dirty: 'Не сохранено',
  saving: 'Сохраняем…',
  savedLocal: 'Сохранено (локально)',
  savedSynced: 'Синхронизировано',
});

/** Legal transitions (exported for tests + UI invariants). */
export const AUTOSAVE_TRANSITIONS: Readonly<Record<AutosaveState, readonly AutosaveState[]>> =
  Object.freeze({
    idle: ['dirty'],
    dirty: ['saving'],
    saving: ['savedLocal', 'dirty'], // save fail w/ new edits → back to dirty
    savedLocal: ['savedSynced', 'dirty'],
    savedSynced: ['dirty', 'idle'],
  });

export function canTransition(from: AutosaveState, to: AutosaveState): boolean {
  return AUTOSAVE_TRANSITIONS[from].includes(to);
}

/** Autosave debounce per brief §2.2.3: 750–1000ms → 850ms. */
export const AUTOSAVE_DEBOUNCE_MS = 850;

export type TransitionListener = (state: AutosaveState) => void;

export interface AutosaveMachine {
  state(): AutosaveState;
  /** User typed something: resets/restarts the 850ms debounce. */
  edit(): void;
  /** Debounce elapsed, persistence started. */
  beginSave(): void;
  /** Local write (IDB) done. */
  savedLocal(): void;
  /** Sync ack from server done. */
  savedSynced(): void;
  /** Save failed; if user kept typing we're dirty again. */
  saveFailed(): void;
  reset(): void;
  onChange(cb: TransitionListener): () => void;
  dispose(): void;
}

// `debounce` lives in ./debounce.ts; re-exported for convenience.
export { debounce } from './debounce';
import { debounce } from './debounce';

/**
 * Autosave machine. `startSave` is called (after debounce) when the machine
 * moves dirty→saving; the persistence layer reports back via savedLocal/savedSynced.
 */
export function createAutosave(
  startSave: () => void,
  opts: {
    debounceMs?: number;
    scheduler?: {
      setTimeout: (cb: () => void, ms: number) => ReturnType<typeof setTimeout>;
      clearTimeout: (h: ReturnType<typeof setTimeout>) => void;
    };
  } = {},
): AutosaveMachine {
  let current: AutosaveState = 'idle';
  const listeners = new Set<TransitionListener>();

  const goto = (to: AutosaveState) => {
    if (!canTransition(current, to)) {
      throw new Error(`Autosave: illegal transition ${current} → ${to}`);
    }
    current = to;
    for (const cb of listeners) cb(current);
  };

  const debouncedSave = debounce(
    () => {
      if (current === 'dirty') {
        goto('saving');
        startSave();
      }
    },
    opts.debounceMs ?? AUTOSAVE_DEBOUNCE_MS,
    opts.scheduler,
  );

  return {
    state: () => current,
    edit() {
      if (current === 'idle' || current === 'savedLocal' || current === 'savedSynced') {
        goto('dirty');
      } else if (current === 'saving') {
        goto('dirty');
      }
      debouncedSave();
    },
    beginSave() {
      if (current === 'dirty') {
        debouncedSave.cancel();
        goto('saving');
        startSave();
      }
    },
    savedLocal() {
      if (current === 'saving') goto('savedLocal');
    },
    savedSynced() {
      if (current === 'savedLocal') goto('savedSynced');
    },
    saveFailed() {
      // failed save returns to dirty (user keeps editing; retry on next debounce)
      if (current === 'saving') goto('dirty');
    },
    reset() {
      debouncedSave.cancel();
      current = 'idle';
    },
    onChange(cb) {
      listeners.add(cb);
      return () => listeners.delete(cb);
    },
    dispose() {
      debouncedSave.cancel();
      listeners.clear();
    },
  };
}
