import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import {
  createAutosave,
  AUTOSAVE_TEXT,
  AUTOSAVE_TRANSITIONS,
  AUTOSAVE_DEBOUNCE_MS,
  canTransition,
} from '../src/lib/autosave';
import { debounce } from '../src/lib/debounce';

describe('debounce (src/lib/debounce.ts)', () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  it('trailing-edge: only last call within window fires', () => {
    const fn = vi.fn();
    const d = debounce(fn, 100);
    d();
    d();
    d();
    expect(fn).not.toHaveBeenCalled();
    vi.advanceTimersByTime(99);
    expect(fn).not.toHaveBeenCalled();
    vi.advanceTimersByTime(1);
    expect(fn).toHaveBeenCalledTimes(1);
  });

  it('cancel + flush + pending', () => {
    const fn = vi.fn();
    const d = debounce(fn, 50);
    d();
    expect(d.pending).toBe(true);
    d.cancel();
    expect(d.pending).toBe(false);
    vi.advanceTimersByTime(100);
    expect(fn).not.toHaveBeenCalled();
    d();
    d.flush();
    expect(fn).toHaveBeenCalledTimes(1);
  });

  it('injectable scheduler (fake timers without vi)', () => {
    let now = 0;
    let seq = 0;
    const timers = new Map<number, { at: number; cb: () => void }>();
    const scheduler = {
      setTimeout: (cb: () => void, ms: number) => {
        const id = ++seq;
        timers.set(id, { at: now + ms, cb });
        return id as unknown as ReturnType<typeof setTimeout>;
      },
      clearTimeout: (h: ReturnType<typeof setTimeout>) => {
        timers.delete(h as unknown as number);
      },
    };
    const fn = vi.fn();
    const d = debounce(fn, 850, scheduler);
    d();
    // advance fake clock
    now += 850;
    for (const [id, t] of timers) {
      if (t.at <= now) {
        timers.delete(id);
        t.cb();
      }
    }
    expect(fn).toHaveBeenCalledTimes(1);
  });
});

describe('autosave state machine (brief §2.2.3)', () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  it('debounce is 850ms', () => {
    expect(AUTOSAVE_DEBOUNCE_MS).toBe(850);
  });

  it('happy path: idle→dirty→(850ms)→saving→savedLocal→savedSynced', () => {
    const startSave = vi.fn();
    const m = createAutosave(startSave);
    const seen: string[] = [];
    m.onChange((s) => seen.push(s));

    expect(m.state()).toBe('idle');
    m.edit();
    expect(m.state()).toBe('dirty');
    vi.advanceTimersByTime(849);
    expect(m.state()).toBe('dirty');
    expect(startSave).not.toHaveBeenCalled();
    vi.advanceTimersByTime(1);
    expect(m.state()).toBe('saving');
    expect(startSave).toHaveBeenCalledTimes(1);
    m.savedLocal();
    expect(m.state()).toBe('savedLocal');
    m.savedSynced();
    expect(m.state()).toBe('savedSynced');
    expect(seen).toEqual(['dirty', 'saving', 'savedLocal', 'savedSynced']);
    m.dispose();
  });

  it('repeated edits coalesce into one save', () => {
    const startSave = vi.fn();
    const m = createAutosave(startSave);
    m.edit();
    vi.advanceTimersByTime(500);
    m.edit();
    vi.advanceTimersByTime(500);
    m.edit();
    vi.advanceTimersByTime(850);
    expect(startSave).toHaveBeenCalledTimes(1);
    expect(m.state()).toBe('saving');
    m.dispose();
  });

  it('typing during save returns to dirty and re-saves', () => {
    const startSave = vi.fn();
    const m = createAutosave(startSave);
    m.edit();
    vi.advanceTimersByTime(850);
    expect(m.state()).toBe('saving');
    m.edit();
    expect(m.state()).toBe('dirty');
    vi.advanceTimersByTime(850);
    expect(startSave).toHaveBeenCalledTimes(2);
    m.dispose();
  });

  it('saveFailed → dirty', () => {
    const m = createAutosave(vi.fn());
    m.edit();
    vi.advanceTimersByTime(850);
    m.saveFailed();
    expect(m.state()).toBe('dirty');
    m.dispose();
  });

  it('"Синхронизировано" only after sync ack: savedLocal is not synced', () => {
    expect(AUTOSAVE_TEXT.savedLocal).toBe('Сохранено (локально)');
    expect(AUTOSAVE_TEXT.savedSynced).toBe('Синхронизировано');
    expect(AUTOSAVE_TEXT.dirty).toBe('Не сохранено');
    expect(AUTOSAVE_TEXT.saving).toBe('Сохраняем…');
  });

  it('illegal transitions are declared in the table', () => {
    expect(canTransition('idle', 'savedSynced')).toBe(false);
    expect(canTransition('idle', 'dirty')).toBe(true);
    expect(AUTOSAVE_TRANSITIONS.savedSynced).toContain('dirty');
    const m = createAutosave(vi.fn());
    expect(() => m.savedLocal()).not.toThrow(); // no-op from idle
    expect(m.state()).toBe('idle');
    m.dispose();
  });
});
