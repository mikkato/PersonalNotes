import { describe, it, expect, vi } from 'vitest';
import {
  initTheme,
  resolveTheme,
  isThemePreference,
  THEME_CYCLE,
  THEME_STORAGE_KEY,
  type ThemeEnv,
} from '../src/lib/theme';

function makeEnv(prefersDark = false): ThemeEnv & { store: Map<string, string> } {
  const store = new Map<string, string>();
  const root = document.createElement('html');
  return {
    root,
    storage: {
      getItem: (k) => store.get(k) ?? null,
      setItem: (k, v) => void store.set(k, v),
      removeItem: (k) => void store.delete(k),
    },
    matchMedia: (q: string) =>
      ({
        matches: q.includes('dark') && prefersDark,
        media: q,
        addEventListener: () => {},
        removeEventListener: () => {},
        onchange: null,
        addListener: () => {},
        removeListener: () => {},
        dispatchEvent: () => false,
      }) as MediaQueryList,
    store,
  };
}

describe('theme (brief §5)', () => {
  it('resolveTheme maps auto via prefers-color-scheme', () => {
    expect(resolveTheme('auto', true)).toBe('dark');
    expect(resolveTheme('auto', false)).toBe('light');
    expect(resolveTheme('amoled', true)).toBe('amoled');
  });

  it('setTheme persists to storage and sets data-theme attribute', () => {
    const env = makeEnv();
    initTheme(env).setTheme('dark');
    expect(env.root.getAttribute('data-theme')).toBe('dark');
    expect(env.store.get(THEME_STORAGE_KEY)).toBe('dark');
  });

  it('default pref is auto; prefers-dark OS → dark resolved', () => {
    const env = makeEnv(true);
    const c = initTheme(env);
    expect(c.preference()).toBe('auto');
    expect(c.resolved()).toBe('dark');
    expect(env.root.getAttribute('data-theme')).toBe('dark');
  });

  it('stored invalid value falls back to auto', () => {
    const env = makeEnv();
    env.store.set(THEME_STORAGE_KEY, 'neon');
    expect(isThemePreference('neon')).toBe(false);
    expect(initTheme(env).preference()).toBe('auto');
  });

  it('cycle: auto→light→dark→amoled→auto', () => {
    const env = makeEnv();
    const c = initTheme(env);
    expect(c.cycle()).toBe('light');
    expect(c.cycle()).toBe('dark');
    expect(c.cycle()).toBe('amoled');
    expect(env.root.getAttribute('data-theme')).toBe('amoled');
    expect(c.cycle()).toBe('auto');
    expect(THEME_CYCLE).toEqual(['auto', 'light', 'dark', 'amoled']);
  });

  it('setTheme rejects unknown value', () => {
    const env = makeEnv();
    const c = initTheme(env);
    expect(() => c.setTheme('hotpink' as never)).toThrow();
  });

  it('uses real localStorage in browser env', () => {
    vi.stubGlobal('localStorage', {
      getItem: () => 'amoled',
      setItem: () => {},
      removeItem: () => {},
    });
    const c = initTheme();
    expect(c.preference()).toBe('amoled');
    expect(document.documentElement.getAttribute('data-theme')).toBe('amoled');
    vi.unstubAllGlobals();
  });
});
