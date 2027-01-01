"""Measure how heavy a docs page is to read.

Counts only what a reader has to read as prose: code samples, tables and headings
are left out, and an inline code span counts as one word however long it is.
"""
from __future__ import annotations

import re

BLOCK_WORDS = 50
SENTENCE_WORDS = 28


def _prose(text: str) -> str:
    text = re.sub(r"\A---\n.*?\n---\n", "", text, flags=re.S)
    text = re.sub(r"^[ \t]*```.*?^[ \t]*```[ \t]*$", "\n", text, flags=re.S | re.M)
    text = re.sub(r"\{/\*.*?\*/\}|<!--.*?-->", "", text, flags=re.S)
    text = re.sub(r"^\s*(?:<[^`]*>|\|.*|#{1,6} .*)\s*$", "\n", text, flags=re.M)
    return text


def blocks(text: str) -> list[str]:
    """Paragraphs and single list items, each on one line."""
    parts = re.split(r"\n\s*\n|\n(?=\s*(?:[-*]|\d+\.) )", _prose(text))
    return [" ".join(p.split()) for p in parts if p.strip()]


def _plain(block: str) -> str:
    block = re.sub(r"`[^`]+`", "code", block)
    return re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", block)


def words(block: str) -> int:
    return len([w for w in _plain(block).split() if re.search(r"\w", w)])


def longest_sentence(block: str) -> int:
    return max((words(s) for s in re.split(r"(?<=[.!?:])\s+", _plain(block))), default=0)


def heavy(text: str) -> list[str]:
    """Blocks a reader would skip, heaviest first."""
    found = [b for b in blocks(text) if words(b) > BLOCK_WORDS or longest_sentence(b) > SENTENCE_WORDS]
    return sorted(found, key=words, reverse=True)


def in_view(text: str) -> int:
    """Words a reader meets without opening anything."""
    return sum(words(b) for b in blocks(re.sub(r"<Accordions?\b.*?</Accordions?>", "", text, flags=re.S)))


def added_weight(before: str, after: str) -> list[str]:
    """Problems with the blocks an edit wrote or touched. Old heavy blocks it left alone don't count."""
    old = set(blocks(before))
    out = []
    for block in heavy(after):
        if block in old:
            continue
        size, longest = words(block), longest_sentence(block)
        why = f"{size} words in one block (limit {BLOCK_WORDS})" if size > BLOCK_WORDS else f"a {longest}-word sentence (limit {SENTENCE_WORDS})"
        out.append(f"{why}: {block[:110]}…")
    return out


def facts(text: str) -> set[str]:
    """Commands, names and numbers a rewrite has to keep."""
    text = re.sub(r"\A---\n.*?\n---\n", "", text, flags=re.S)
    spans = set(re.findall(r"`([^`\n]+)`", text))
    prose = re.sub(r"`[^`\n]+`|\]\([^)]*\)", " ", text)
    numbers = {n for n in re.findall(r"(?<![\w.#/-])\d(?:[\d,.]*\d)?%?", prose) if len(n) > 1}
    return spans | numbers


def lost_facts(before: str, after: str) -> list[str]:
    return sorted(f for f in facts(before) if f not in after)
