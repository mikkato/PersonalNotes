"""Markdown → HTML снапшот для publish (PAT_MCP_DESIGN §5.3, SPEC §2.1).

markdown-it-py в commonmark-пресете: html=False по умолчанию — весь raw HTML
в заметке экранируется (XSS-безопасный снапшот). Внутренние ссылки pn://<id>
конвертируются в /p/<slug>/, если цель опубликована (slug известен), иначе
анкор снимается до plain text (текст ссылки остаётся).
"""
from __future__ import annotations

import re
import unicodedata
from typing import Mapping

from markdown_it import MarkdownIt

# commonmark-пресет по умолчанию пропускает raw HTML (html=True) — включаем
# html=False явно: весь сырой HTML в заметке экранируется (XSS-безопасный снимок).
_md = MarkdownIt("commonmark", {"html": False})

# <a href="pn://<ULID>"(...)>text</a> — href в commonmark-выведе всегда первый
_PN_LINK_RE = re.compile(
    r'<a href="pn://([0-9A-Z]{26})"(?P<attrs>[^>]*)>(?P<text>.*?)</a>',
    re.DOTALL)

_SLUG_STRIP_RE = re.compile(r"[^a-z0-9]+")


def slugify(text: str, fallback: str = "") -> str:
    """ASCII-slug под Django SlugField (^[-a-zA-Z0-9_]{1,64}$): NFKD + снятие
    combining-акцентов (ünïcode→unicode), не[a-z0-9] → '-', схлоп/обрезка.
    Пусто (напр. чисто кириллический заголовок) → fallback (или '')."""
    s = unicodedata.normalize("NFKD", text or "")
    s = "".join(c for c in s if not unicodedata.combining(c))
    s = s.lower()
    s = _SLUG_STRIP_RE.sub("-", s).strip("-_")[:64].rstrip("-_")
    return s or fallback


def render_snapshot(text: str,
                    slug_for: Mapping[str, "str | None"]) -> str:
    """markdown → HTML-фрагмент. slug_for: item_id -> slug (None/отсутствует —
    цель не опубликована). pn://-ссылки: опубликованная цель -> /p/<slug>/,
    неопубликованная -> текст ссылки без анкора."""
    html = _md.render(text or "")

    def _sub(m: re.Match) -> str:
        target, link_text = m.group(1), m.group("text")
        slug = slug_for.get(target)
        if slug:
            return f'<a href="/p/{slug}/">{link_text}</a>'
        return link_text

    return _PN_LINK_RE.sub(_sub, html)
