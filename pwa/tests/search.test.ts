import { describe, it, expect } from 'vitest';
import {
  parseQuery,
  compileFtsMatch,
  compileFtsMatchFull,
  ftsQuoteToken,
  tokenize,
} from '../src/lib/search';

describe('search parser (brief §3.3)', () => {
  it('full syntax: tag + folder + !pinned + free text', () => {
    const q = parseQuery('tag:работа папка:идеи !pinned meeting notes');
    expect(q.tags).toEqual(['работа']);
    expect(q.folder).toBe('идеи');
    expect(q.notPinned).toBe(true);
    expect(q.text).toEqual(['meeting', 'notes']);
  });

  it('#tag shorthand and Russian prefixes', () => {
    const q = parseQuery('#urgent тег:срочно папка:работа');
    expect(q.tags).toEqual(['urgent', 'срочно']);
    expect(q.folder).toBe('работа');
  });

  it('multiple tags, dedup; first folder wins', () => {
    const q = parseQuery('tag:a tag:b tag:a folder:x folder:y');
    expect(q.tags).toEqual(['a', 'b']);
    expect(q.folder).toBe('x');
  });

  it('case-insensitive prefixes, case-preserved values', () => {
    const q = parseQuery('TAG:Work Folder:Ideas !PINNED');
    expect(q.tags).toEqual(['Work']);
    expect(q.folder).toBe('Ideas');
    expect(q.notPinned).toBe(true);
  });

  it('quoted phrases stay one text token', () => {
    const q = parseQuery('"exact phrase" other');
    expect(q.text).toEqual(['exact phrase', 'other']);
  });

  it('compiles to FTS5-safe quoted AND string', () => {
    const q = parseQuery('hello world');
    expect(compileFtsMatch(q)).toBe('"hello" AND "world"');
  });

  it('FTS5 operators/special chars cannot break out of quoting', () => {
    // classic break-out attempts — everything ends up quoted, nothing raw
    expect(compileFtsMatch(parseQuery('a" OR b'))).toBe('"a" AND "OR b"');
    expect(ftsQuoteToken('"); DROP TABLE items; --')).toBe('"DROP TABLE items"');
    expect(ftsQuoteToken('col:value')).toBe('"col value"');
    expect(ftsQuoteToken('*')).toBe('');
    expect(ftsQuoteToken('a AND "b')).toBe('"a AND b"');
  });

  it('malformed input never throws', () => {
    const cases = ['', '   ', 'tag:', 'folder:', '"unterminated', '!', '!!!', '#', '::', 'tag:"quoted val"', '\n\t'];
    for (const c of cases) {
      expect(() => parseQuery(c)).not.toThrow();
    }
    // tag: with empty value ignored
    expect(parseQuery('tag: text').tags).toEqual([]);
    expect(parseQuery('tag: text').text).toEqual(['text']);
    // unknown negation ignored
    expect(parseQuery('!unknown word').text).toEqual(['word']);
    // tag:"quoted val" → value with quotes stripped
    expect(parseQuery('tag:"my tag"').tags).toEqual(['my tag']);
    // unterminated quote closes and keeps content
    expect(parseQuery('"abc def').text).toEqual(['abc def']);
  });

  it('null/undefined-safe', () => {
    expect(parseQuery('')).toEqual({ tags: [], text: [] });
  });

  it('compileFtsMatchFull includes tag phrases', () => {
    const q = parseQuery('tag:work hello');
    const m = compileFtsMatchFull(q);
    expect(m).toContain('"hello"');
    // allowlist quoting strips the '#' — the FTS cache indexes tag terms bare
    expect(m).toContain('"work"');
    expect(m).toContain(' AND ');
  });

  it('tokenize handles mixed quotes', () => {
    expect(tokenize('a "b c" d')).toEqual(['a', '"b c"', 'd']);
  });
});
