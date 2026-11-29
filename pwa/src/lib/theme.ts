/**
 * Theme management — UI brief §5.
 * Auto → Light → Dark → AMOLED cycle; Auto follows prefers-color-scheme and
 * listens to matchMedia `change`. Persisted in localStorage. `data-theme`
 * attribute on <html>; color-scheme handled in tokens.css per theme.
 */

export type ThemePreference = 'light' | 'dark' | 'amoled' | 'auto';
export type ResolvedTheme = 'light' | 'dark' | 'amoled';

export const THEME_STORAGE_KEY = '***';

/** Cycle order per brief §5.1: Auto → Light → Dark → AMOLED → Auto. */
export const THEME_CYCLE: readonly ThemePreference[] = Object.freeze([
  'auto',
  'light',
  'dark',
  'amoled',
]);

export interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

export interface ThemeEnv {
  root: HTMLElement;
  storage: StorageLike;
  matchMedia: ((q: string) => MediaQueryList) | null;
}

function defaultEnv(): ThemeEnv {
  return {
    root: document.documentElement,
    storage: localStorage,
    matchMedia: typeof window.matchMedia === 'function' ? (q) => window.matchMedia(q) : null,
  };
}

export function isThemePreference(v: unknown): v is ThemePreference {
  return v === 'light' || v === 'dark' || v === 'amoled' || v === 'auto';
}

export function resolveTheme(pref: ThemePreference, prefersDark: boolean): ResolvedTheme {
  if (pref !== 'auto') return pref;
  return prefersDark ? 'dark' : 'light';
}

export interface ThemeController {
  preference(): ThemePreference;
  resolved(): ResolvedTheme;
  setTheme(pref: ThemePreference): void;
  cycle(): ThemePreference;
  destroy(): void;
}

export function loadPreference(env: ThemeEnv = defaultEnv()): ThemePreference {
  const stored = env.storage.getItem(THEME_STORAGE_KEY);
  return isThemePreference(stored) ? stored : 'auto';
}

export function setTheme(pref: ThemePreference, env: ThemeEnv = defaultEnv()): void {
  if (!isThemePreference(pref)) throw new Error(`Unknown theme: ${String(pref)}`);
  env.storage.setItem(THEME_STORAGE_KEY, pref);
  apply(pref, env);
}

function apply(pref: ThemePreference, env: ThemeEnv): void {
  const prefersDark = env.matchMedia?.('(prefers-color-scheme: dark)').matches ?? false;
  const resolved = resolveTheme(pref, prefersDark);
  env.root.setAttribute('data-theme', resolved);
  env.root.dataset.themePref = pref;
  syncThemeColor(resolved);
}

/** Canvas-цвет каждой темы (tokens.css) — для meta[theme-color] в index.html. */
const THEME_CANVAS: Record<ResolvedTheme, string> = {
  light: '#f7f7f5',
  dark: '#17171a',
  amoled: '#000000',
};

/** Оверлей status-bar/адресной строки следует за resolved-темой. */
export function syncThemeColor(resolved: ResolvedTheme): void {
  if (typeof document === 'undefined') return;
  const meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.setAttribute('content', THEME_CANVAS[resolved] ?? THEME_CANVAS.light);
}

export function initTheme(env: ThemeEnv = defaultEnv()): ThemeController {
  let pref = loadPreference(env);
  apply(pref, env);

  const mq = env.matchMedia?.('(prefers-color-scheme: dark)');
  const onSchemeChange = () => {
    if (pref === 'auto') apply(pref, env);
  };
  if (mq) {
    // Safari <14 needs addListener; jsdom/Chromium have addEventListener.
    if (typeof mq.addEventListener === 'function') mq.addEventListener('change', onSchemeChange);
    else if (typeof (mq as MediaQueryList).addListener === 'function')
      (mq as MediaQueryList).addListener(onSchemeChange);
  }

  return {
    preference: () => pref,
    resolved: () => (env.root.getAttribute('data-theme') as ResolvedTheme) ?? 'light',
    setTheme(next) {
      setTheme(next, env);
      pref = next;
    },
    cycle() {
      const i = THEME_CYCLE.indexOf(pref);
      const next = THEME_CYCLE[(i + 1) % THEME_CYCLE.length] ?? 'auto';
      setTheme(next, env);
      pref = next;
      return pref;
    },
    destroy() {
      if (mq && typeof mq.removeEventListener === 'function')
        mq.removeEventListener('change', onSchemeChange);
    },
  };
}
