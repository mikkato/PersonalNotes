/**
 * Responsive three-pane shell — brief §1 + §8.
 * Breakpoints by CONTAINER width (ResizeObserver, not window):
 *   ≥1280: layout-3 (240/320/flex)
 *   1024–1279: layout-3-rail (nav → 56px icon rail, Ctrl+B toggles)
 *   768–1023: layout-2 (list+editor; nav = overlay drawer 280px)
 *   <768: layout-1 (pushed pages)
 * Collapsed panes get `inert` (no Tab). Toggles: hide-folders (→2-pane) and
 * focus mode (→editor only), both aria-pressed with changing label.
 */
import { h, clear } from './h';
import type { ThemeController } from '../lib/theme';

export type LayoutMode = 'layout-3' | 'layout-3-rail' | 'layout-2' | 'layout-1';

export function layoutForWidth(width: number): LayoutMode {
  if (width >= 1280) return 'layout-3';
  if (width >= 1024) return 'layout-3-rail';
  if (width >= 768) return 'layout-2';
  return 'layout-1';
}

export interface AppShellOptions {
  theme: ThemeController;
  onNewNote?: () => void;
}

export interface AppShell {
  root: HTMLElement;
  panes: { nav: HTMLElement; list: HTMLElement; editor: HTMLElement };
  setLayout(mode: LayoutMode): void;
  layout(): LayoutMode;
  toggleHideNav(): void;
  toggleFocusMode(): void;
  setPage(page: 'nav' | 'list' | 'editor'): void; // mobile cascade (§8.2)
  destroy(): void;
}

export function mountAppShell(
  mountEl: HTMLElement,
  opts: AppShellOptions,
): AppShell {
  const paneNav = h('aside.pane.pane-nav', { role: 'complementary', 'aria-label': 'Навигация' });
  const paneList = h('section.pane.pane-list', { role: 'region', 'aria-label': 'Список заметок' });
  const paneEditor = h('main.pane.pane-editor', { role: 'main' });

  const btnHideNav = h(
    'button.icon-btn.toggle-nav',
    { 'aria-pressed': 'false', title: 'Скрыть папки (2 панели)' },
    '📁',
  );
  const btnFocus = h(
    'button.icon-btn.toggle-focus',
    { 'aria-pressed': 'false', title: 'Режим фокуса (только редактор)' },
    '◎',
  );
  const btnTheme = h('button.icon-btn.toggle-theme', { title: 'Следующая тема (Ctrl+Shift+D)' }, '◐');
  const btnNew = h('button.icon-btn.new-note', { title: 'Новая заметка (Ctrl+N)' }, '＋');
  btnNew.addEventListener('click', () => opts.onNewNote?.());

  const header = h('header.pane-list__header', btnNew, btnHideNav, btnFocus, btnTheme);
  paneList.appendChild(header);

  const root = h(
    'div.app-shell.layout-3',
    { 'aria-label': 'PersonalNotes' },
    paneNav,
    paneList,
    paneEditor,
  );

  clear(mountEl);
  mountEl.appendChild(root);

  let mode: LayoutMode = layoutForWidth(mountEl.clientWidth || window.innerWidth);
  let hideNav = false;
  let focusMode = false;

  const applyVisual = () => {
    root.classList.remove('layout-3', 'layout-3-rail', 'layout-2', 'layout-1');
    root.classList.add(mode);
    root.classList.toggle('hide-nav', hideNav);
    root.classList.toggle('focus-mode', focusMode);

    // collapsed panes → inert (brief §1.1, §8.3)
    const navCollapsed = hideNav || focusMode || mode === 'layout-2' || mode === 'layout-1';
    const listCollapsed = focusMode || (mode === 'layout-1' && !paneList.classList.contains('page-active'));
    const editorCollapsed = mode === 'layout-1' && !paneEditor.classList.contains('page-active');
    paneNav.inert = navCollapsed;
    paneList.inert = listCollapsed;
    paneEditor.inert = editorCollapsed;
    paneNav.classList.toggle('is-collapsed', navCollapsed && mode !== 'layout-2');
    // drawer state kept class-controlled; while closed it must be inert too:
    if (mode === 'layout-2' && !paneNav.classList.contains('drawer-open')) paneNav.inert = true;
  };

  btnHideNav.addEventListener('click', () => shell.toggleHideNav());
  btnFocus.addEventListener('click', () => shell.toggleFocusMode());
  btnTheme.addEventListener('click', () => opts.theme.cycle());

  const ro = new ResizeObserver((entries) => {
    for (const entry of entries) {
      const w = entry.contentRect.width;
      const next = layoutForWidth(w);
      if (next !== mode) {
        mode = next;
        applyVisual();
      }
    }
  });
  ro.observe(mountEl);
  applyVisual();

  const shell: AppShell = {
    root,
    panes: { nav: paneNav, list: paneList, editor: paneEditor },
    setLayout(next) {
      mode = next;
      applyVisual();
    },
    layout: () => mode,
    toggleHideNav() {
      hideNav = !hideNav;
      btnHideNav.setAttribute('aria-pressed', String(hideNav));
      btnHideNav.setAttribute('title', hideNav ? 'Показать папки' : 'Скрыть папки (2 панели)');
      applyVisual();
    },
    toggleFocusMode() {
      focusMode = !focusMode;
      btnFocus.setAttribute('aria-pressed', String(focusMode));
      btnFocus.setAttribute('title', focusMode ? 'Выйти из режима фокуса' : 'Режим фокуса (только редактор)');
      applyVisual();
    },
    setPage(page) {
      for (const [key, pane] of [
        ['nav', paneNav],
        ['list', paneList],
        ['editor', paneEditor],
      ] as const) {
        pane.classList.toggle('page-active', key === page);
      }
      applyVisual();
    },
    destroy() {
      ro.disconnect();
    },
  };
  return shell;
}
