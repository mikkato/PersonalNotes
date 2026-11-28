/**
 * E2EE-specific UX logic — UI brief §7.
 * - Decrypt states: locked / decrypting / decrypted / failed.
 * - Pre-decrypt title = "Без названия" (italic muted), tags hidden, search off.
 * - Failed decrypt of one note (bit-rot / key change) → lock icon in the row +
 *   per-note re-unlock button; never block the whole app.
 * - Conflict copy naming (Standard Notes model): "Заголовок (конфликт 2026-11-28)".
 */

export type DecryptState = 'locked' | 'decrypting' | 'decrypted' | 'failed';

/** Placeholder title before decryption (SPEC §7 / brief §7.1). */
export const UNTITLED = 'Без названия';

export interface NoteDisplay {
  title: string;
  titleIsPlaceholder: boolean;
  /** Tags live in the ciphertext: hidden until decrypted (brief §7.1). */
  showTags: boolean;
  tags: string[];
  /** Search over such a note doesn't work — surface this, don't stay silent. */
  searchable: boolean;
  /** 🔒 lock icon in list row + editor (brief §7.4). */
  showLockIcon: boolean;
  /** Per-note "Разблокировать этой заметке паролем" (per-note DEK rewrap). */
  showPerNoteUnlock: boolean;
}

export function displayFor(state: DecryptState, meta: { title?: string; tags?: string[] } | null): NoteDisplay {
  switch (state) {
    case 'locked':
    case 'decrypting':
      return {
        title: UNTITLED,
        titleIsPlaceholder: true,
        showTags: false,
        tags: [],
        searchable: false,
        showLockIcon: false,
        showPerNoteUnlock: false,
      };
    case 'failed':
      return {
        title: UNTITLED,
        titleIsPlaceholder: true,
        showTags: false,
        tags: [],
        searchable: false,
        showLockIcon: true,
        showPerNoteUnlock: true,
      };
    case 'decrypted': {
      const raw = meta?.title?.trim();
      // Заголовок = первая строка text; пустая заметка → «Untitled» честно.
      const title = raw && raw.length > 0 ? raw : UNTITLED;
      return {
        title,
        titleIsPlaceholder: !raw,
        showTags: true,
        tags: meta?.tags ?? [],
        searchable: true,
        showLockIcon: false,
        showPerNoteUnlock: false,
      };
    }
  }
}

/** ISO date (YYYY-MM-DD, local) for conflict suffix. */
export function conflictDate(d: Date = new Date()): string {
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, '0');
  const day = String(d.getDate()).padStart(2, '0');
  return `${y}-${m}-${day}`;
}

/** Max base-title length before the suffix would dominate (defensive). */
const MAX_BASE = 120;

/**
 * Conflict copy title per brief §7.3: `Заголовок (конфликт 2026-11-28)`.
 * - locked/failed placeholder titles get the suffix on «Без названия»;
 * - same-day repeated conflicts get "(конфликт 2026-11-28 2)" etc.;
 * - never double-suffixes an already-conflicted title (strips old suffix first).
 */
export function conflictCopyTitle(baseTitle: string | null | undefined, date: Date = new Date()): string {
  const base = (baseTitle ?? '').trim() || UNTITLED;
  // strip any existing "(конфликт YYYY-MM-DD[ N])" suffix before appending
  const stripped = base.replace(/\s*\((?:конфликт|conflict)\s+\d{4}-\d{2}-\d{2}(?:\s+\d+)?\)\s*$/, '');
  const trimmed = stripped.length > MAX_BASE ? stripped.slice(0, MAX_BASE).trimEnd() : stripped;
  return `${trimmed} (конфликт ${conflictDate(date)})`;
}

/**
 * Disambiguate against existing titles: if the exact conflict name already
 * exists, append a counter — "Заголовок (конфликт 2026-11-28 2)".
 */
export function conflictCopyTitleUnique(
  baseTitle: string | null | undefined,
  existingTitles: Iterable<string>,
  date: Date = new Date(),
): string {
  const taken = new Set(existingTitles);
  const first = conflictCopyTitle(baseTitle, date);
  if (!taken.has(first)) return first;
  for (let n = 2; n < 1000; n++) {
    const candidate = `${first.replace(/\)$/, ` ${n})`)}`;
    if (!taken.has(candidate)) return candidate;
  }
  return `${first} ${Date.now()}`;
}

/**
 * Standard-Notes rule (brief §7.3): the currently-edited note is NEVER changed
 * under the user's feet on conflict — the merge produces a separate copy.
 * Pure decision helper: given whether the conflicted note is the open one,
 * return the action the sync layer should take.
 */
export function conflictAction(isOpenNote: boolean): 'create-copy' | 'replace' {
  return isOpenNote ? 'create-copy' : 'replace';
}
