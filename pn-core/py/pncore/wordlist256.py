"""wordlist256: 256-word word-password alphabet (RECOVERY_KIT_DESIGN D2).

First 256 words of BIP-39 English (the canonical list is already alphabetical;
first 256 = "abandon".."cable"), one word per KitKey byte, index 0..255.
Byte <-> word is bijective; the word-password is exactly the KitKey.
"""
from __future__ import annotations

WORDS: tuple[str, ...] = (
    "abandon", "ability", "able", "about",
    "above", "absent", "absorb", "abstract",
    "absurd", "abuse", "access", "accident",
    "account", "accuse", "achieve", "acid",
    "acoustic", "acquire", "across", "act",
    "action", "actor", "actress", "actual",
    "adapt", "add", "addict", "address",
    "adjust", "admit", "adult", "advance",
    "advice", "aerobic", "affair", "afford",
    "afraid", "again", "age", "agent",
    "agree", "ahead", "aim", "air",
    "airport", "aisle", "alarm", "album",
    "alcohol", "alert", "alien", "all",
    "alley", "allow", "almost", "alone",
    "alpha", "already", "also", "alter",
    "always", "amateur", "amazing", "among",
    "amount", "amused", "analyst", "anchor",
    "ancient", "anger", "angle", "angry",
    "animal", "ankle", "announce", "annual",
    "another", "answer", "antenna", "antique",
    "anxiety", "any", "apart", "apology",
    "appear", "apple", "approve", "april",
    "arch", "arctic", "area", "arena",
    "argue", "arm", "armed", "armor",
    "army", "around", "arrange", "arrest",
    "arrive", "arrow", "art", "artefact",
    "artist", "artwork", "ask", "aspect",
    "assault", "asset", "assist", "assume",
    "asthma", "athlete", "atom", "attack",
    "attend", "attitude", "attract", "auction",
    "audit", "august", "aunt", "author",
    "auto", "autumn", "average", "avocado",
    "avoid", "awake", "aware", "away",
    "awesome", "awful", "awkward", "axis",
    "baby", "bachelor", "bacon", "badge",
    "bag", "balance", "balcony", "ball",
    "bamboo", "banana", "banner", "bar",
    "barely", "bargain", "barrel", "base",
    "basic", "basket", "battle", "beach",
    "bean", "beauty", "because", "become",
    "beef", "before", "begin", "behave",
    "behind", "believe", "below", "belt",
    "bench", "benefit", "best", "betray",
    "better", "between", "beyond", "bicycle",
    "bid", "bike", "bind", "biology",
    "bird", "birth", "bitter", "black",
    "blade", "blame", "blanket", "blast",
    "bleak", "bless", "blind", "blood",
    "blossom", "blouse", "blue", "blur",
    "blush", "board", "boat", "body",
    "boil", "bomb", "bone", "bonus",
    "book", "boost", "border", "boring",
    "borrow", "boss", "bottom", "bounce",
    "box", "boy", "bracket", "brain",
    "brand", "brass", "brave", "bread",
    "breeze", "brick", "bridge", "brief",
    "bright", "bring", "brisk", "broccoli",
    "broken", "bronze", "broom", "brother",
    "brown", "brush", "bubble", "buddy",
    "budget", "buffalo", "build", "bulb",
    "bulk", "bullet", "bundle", "bunker",
    "burden", "burger", "burst", "bus",
    "business", "busy", "butter", "buyer",
    "buzz", "cabbage", "cabin", "cable",
)

assert len(WORDS) == 256 and len(set(WORDS)) == 256

_INDEX = {w: i for i, w in enumerate(WORDS)}


def byte_to_word(b: int) -> str:
    """One KitKey byte -> word (0..255)."""
    if not 0 <= b <= 255:
        raise ValueError("byte out of range")
    return WORDS[b]


def word_to_byte(w: str) -> int:
    """Word -> byte; KeyError (caller maps to KitError) on unknown word."""
    return _INDEX[w.strip().lower()]


def key_to_words(key: bytes) -> list[str]:
    """32-byte KitKey -> 32 words (D2: word-password == KitKey in disguise)."""
    if len(key) != 32:
        raise ValueError("kit key must be 32 bytes")
    return [WORDS[b] for b in key]


def words_to_key(words: list[str]) -> bytes:
    """32 words -> KitKey; ValueError on unknown word / wrong count."""
    toks = [t for w in words for t in w.split() if t]
    if len(toks) != 32:
        raise ValueError(f"expected 32 words, got {len(toks)}")
    try:
        return bytes(_INDEX[t.lower()] for t in toks)
    except KeyError as exc:  # noqa: PERF203
        raise ValueError(f"unknown word: {exc.args[0]!r}") from exc
