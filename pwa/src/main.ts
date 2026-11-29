/**
 * App entry — mounts the three-pane shell and wires keymap + theme + status.
 * Hash routing per brief §8.2: /#/folder/<id>/note/<id> so back/forward work
 * in the mobile cascade. No live-backend screens: empty panes, no fake data.
 */
import './styles/tokens.css';
import './styles/layout.css';
import './styles/auth.css';
import { initTheme } from './lib/theme';
import { createKeymap, normalizeCombo, isNeverBind } from './lib/keymap';
import { mountAppShell } from './components/AppShell';
import { mountSidebarNav } from './components/SidebarNav';
import { mountSearchBar } from './components/SearchBar';
import { mountTagChips } from './components/TagChips';
import { mountNoteEditor } from './components/NoteEditorPlaceholder';
import { mountStatusBar } from './components/StatusBar';
import { mountEl } from './lib/dom';
import { createSession, createSyncRetry } from './lib/session';
import { mountLoginPanel } from './components/LoginPanel';

// theme before first paint of panes
const theme = initTheme();
const keymap = createKeymap();

const shell = mountAppShell(mountEl('app') ?? document.body, { theme });
mountSidebarNav(shell.panes.nav);
const search = mountSearchBar(shell.panes.list, (q) => {
  chips.render(q.parsed);
  // FTS query goes to wa-sqlite in a later milestone; wire point is here.
  void q.ftsMatch;
});
const chips = mountTagChips(shell.panes.list);
mountNoteEditor(shell.panes.editor);
const status = mountStatusBar(shell.panes.nav);
status.update({ online: navigator.onLine, queued: 0, conflicts: 0, synced: false });

// E2EE session: login gates the app; sync drives the status bar.
const session = createSession({ baseUrl: '' }, {
  onStatus: (s) => status.update(s),
  onError: (e) => console.warn('[pn] sync error', e),
});
// GAP-6: exponential-backoff retry — on sync failure reschedule at
// 5s,10s,20s… capped 5min; reset on success. All live sync triggers go
// through it (no EventSource/SSE this round).
const syncRetry = createSyncRetry({
  syncNow: () => session.syncNow(),
  onError: (e) => console.warn('[pn] sync retry failed', e),
});
if (!session.api.loggedIn) {
  // До входа каркас приложения не показываем: только auth-оверлей поверх.
  const wrap = document.createElement('div');
  wrap.className = 'pn-auth-wrap';
  document.body.appendChild(wrap);
  shell.root.setAttribute('inert', '');
  shell.root.style.visibility = 'hidden';
  mountLoginPanel(wrap, session, () => {
    wrap.remove();
    shell.root.removeAttribute('inert');
    shell.root.style.visibility = '';
    syncRetry.trigger();
  });
} else {
  syncRetry.trigger();
}
window.addEventListener('online', () => {
  status.update({ online: true, queued: session.store.dirtyCount(), conflicts: 0, synced: false });
  syncRetry.trigger();
});
window.addEventListener('offline', () => status.update({ online: false, queued: session.store.dirtyCount(), conflicts: 0, synced: false }));

// hash routing (§8.2): #/folder/<id>/note/<id>
export function parseHash(hash: string): { folderId?: string; noteId?: string } {
  const parts = hash.replace(/^#\/?/, '').split('/').filter(Boolean);
  const out: { folderId?: string; noteId?: string } = {};
  for (let i = 0; i < parts.length - 1; i++) {
    if (parts[i] === 'folder') out.folderId = parts[i + 1];
    if (parts[i] === 'note') out.noteId = parts[i + 1];
  }
  return out;
}

const applyRoute = () => {
  const route = parseHash(location.hash);
  if (route.noteId) shell.setPage('editor');
  else if (route.folderId) shell.setPage('list');
  void route;
};
window.addEventListener('hashchange', applyRoute);
applyRoute();

// global key dispatch (§6): never-bind combos pass through to the browser.
window.addEventListener('keydown', (ev) => {
  const combo = normalizeCombo(ev);
  if (isNeverBind(combo)) return;
  const inEditor = (ev.target as HTMLElement | null)?.closest('.cm-editor') !== null;
  const ctx = inEditor ? 'editor' : 'list';
  const command = keymap.dispatch(ev, ctx);
  if (!command) return;
  switch (command) {
    case 'theme.cycle':
      ev.preventDefault();
      theme.cycle();
      break;
    case 'search.focus':
      ev.preventDefault();
      search.focusSelf();
      break;
    case 'editor.forceSave':
      ev.preventDefault();
      break;
    case 'ui.cyclePaneFocus': {
      ev.preventDefault();
      const order = [shell.panes.nav, shell.panes.list, shell.panes.editor];
      const focusables = order.map((p) => p.querySelector<HTMLElement>('input,button,[tabindex="0"],.cm-content'));
      const currentIdx = focusables.findIndex((f) => f && (f === document.activeElement || f.contains(document.activeElement)));
      const next = focusables[(currentIdx + 1) % focusables.length] ?? focusables[0];
      next?.focus();
      break;
    }
    // palette / switcher / new-note land in later milestones
    default:
      break;
  }
});
