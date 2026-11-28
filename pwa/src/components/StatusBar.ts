/**
 * StatusBar sync indicator — brief §7.4 (bottom of left tree):
 * `Синхронизировано ✓ · N в очереди · offline`. Persistent inline, never a
 * toast (GitLab rule). Conflict counter = badge, never toast-and-forget.
 */
import { h, clear } from './h';

export interface SyncStatus {
  /** SSE connected */
  online: boolean;
  /** dirty items pending push */
  queued: number;
  /** unresolved merge conflicts */
  conflicts: number;
  /** last full sync ack (for «Синхронизировано ✓») */
  synced: boolean;
}

export function syncStatusText(s: SyncStatus): string {
  if (!s.online) return 'offline';
  const parts: string[] = [];
  parts.push(s.synced ? 'Синхронизировано ✓' : 'Синхронизация…');
  if (s.queued > 0) parts.push(`${s.queued} в очереди`);
  return parts.join(' · ');
}

export interface StatusBar {
  root: HTMLElement;
  update(status: SyncStatus): void;
  destroy(): void;
}

export function mountStatusBar(mountEl: HTMLElement): StatusBar {
  const text = h('span.sync-text');
  const badge = h('span.conflict-badge', { hidden: true, 'aria-label': 'Конфликты' });
  const root = h('div.status-bar', { role: 'status', 'aria-live': 'polite' }, text, badge);
  clear(mountEl);
  mountEl.appendChild(root);

  return {
    root,
    update(s: SyncStatus) {
      text.textContent = syncStatusText(s);
      if (s.conflicts > 0) {
        badge.hidden = false;
        badge.textContent = `⚠ ${s.conflicts}`;
      } else {
        badge.hidden = true;
      }
    },
    destroy() {
      root.remove();
    },
  };
}
