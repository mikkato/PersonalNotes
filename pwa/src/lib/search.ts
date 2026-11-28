/**
 * Client search query parser — UI brief §3.3.
 * Syntax: `tag:x folder:y !pinned free-text` (also `#tag` shorthand and
 * Russian prefixes `тег:`/`папка:` per brief). Free text compiles to a
 * SQLite FTS5-safe MATCH string: every token quoted with double quotes,
 * ANDed (implicit in FTS5). Sanitization: embedded `"` doubled/escaped so
 * a malformed query can never break out of a phrase (MAJOR-2 idea).
 */

export interface ParsedQuery {
  tags: string[];
  folder?: string;
  notPinned?: boolean;
  text: string[];
}

/** Field prefixes (case-insensitive), English + Russian per brief §3.3. */
const TAG_PREFIXES = ['tag:', '#', 'тег:'];
const FOLDER_PREFIXES = ['folder:', 'папка:'];
const NOT_PINNERD = ['!pinned', '!закреп'];

function fold(s: string): string {
  return s.toLowerCase();
}

/**
 * Tokenize respecting double-quoted spans ("two words" stays one token), and
 * keeping an optional `prefix:` (or `#`) glued to a following quoted span, so
 * `tag:"my tag"` is one token. Stray/unmatched quotes are dropped.
 */
export function tokenize(raw: string): string[] {
  const tokens: string[] = [];
  const re = /("(?:[^"\\]|\\.)*")|((?:[^\s"]+:|#)?(?:"(?:[^"\\]|\\.)*"|[^"\s]+))/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(raw)) !== null) {
    const tok = m[0];
    if (tok) tokens.push(tok);
    else re.lastIndex++; // never loop on empty match
  }
  return tokens;
}

function stripQuotes(tok: string): string {
  if (tok.startsWith('"') && tok.endsWith('"') && tok.length >= 2) {
    return tok.slice(1, -1).replace(/\\"/g, '"').replace(/\\\\/g, '\\');
  }
  return tok;
}

/**
 * Parse a raw query into structured filters. Malformed input never throws:
 * - unterminated quote → treated as open token, content kept, quotes dropped;
 * - `tag:` with empty value → ignored;
 * - unknown `!thing` → ignored (forward-compatible).
 */
export function parseQuery(raw: string): ParsedQuery {
  const out: ParsedQuery = { tags: [], text: [] };
  if (!raw || !raw.trim()) return out;

  // Fix unterminated quote: odd number of unescaped quotes → close it.
  let fixed = raw.trim();
  const quoteCount = (fixed.match(/(?<!\\)"/g) ?? []).length;
  if (quoteCount % 2 === 1) fixed += '"';

  for (const tok of tokenize(fixed)) {
    const bare = stripQuotes(tok);
    const lowered = fold(bare);

    if (NOT_PINNERD.includes(lowered)) {
      out.notPinned = true;
      continue;
    }

    let matched = false;
    for (const p of TAG_PREFIXES) {
      if (lowered.startsWith(p) || bare.toLowerCase().startsWith(p)) {
        const value = stripQuotes(bare.slice(p.length)).trim();
        if (value && !out.tags.includes(value)) out.tags.push(value);
        matched = true;
        break;
      }
    }
    if (matched) continue;

    for (const p of FOLDER_PREFIXES) {
      if (lowered.startsWith(p) || bare.toLowerCase().startsWith(p)) {
        const value = stripQuotes(bare.slice(p.length)).trim();
        if (value && out.folder === undefined) out.folder = value;
        matched = true;
        break;
      }
    }
    if (matched) continue;

    if (bare.startsWith('!')) continue; // unknown negation — ignore
    if (bare) out.text.push(bare);
  }
  return out;
}

/**
 * Escape one free-text token as an FTS5 phrase: wrap in double quotes,
 * doubling any embedded quote per SQLite convention would still allow
 * column-name injection in exotic cases, so strip quotes outright —
 * simplest provably-safe quoting.
 */
export function ftsQuoteToken(token: string): string {
  // allowlist: letters/digits/underscore/space only — no FTS5 operator,
  // punctuation or quote can ever reach the MATCH string.
  const safe = token.replace(/[^\p{L}\p{N}_\s]/gu, ' ').replace(/\s+/g, ' ').trim();
  if (!safe) return '';
  return `"${safe}"`;
}

/**
 * Compile free-text tokens to an FTS5 MATCH string (bm25-ranked by the caller;
 * header weight ×3 is an index-side concern, brief §3.3). Tokens are ANDed.
 */
export function compileFtsMatch(parsed: Pick<ParsedQuery, 'text'>): string {
  return parsed.text
    .map(ftsQuoteToken)
    .filter((t) => t.length > 0)
    .join(' AND ');
}

/** Full match string incl. tag phrases (tags live in the FTS plaintext cache). */
export function compileFtsMatchFull(parsed: ParsedQuery): string {
  const parts = parsed.text.map(ftsQuoteToken).filter(Boolean);
  parts.push(...parsed.tags.map((t) => ftsQuoteToken(`#${t}`)).filter(Boolean));
  return parts.join(' AND ');
}
