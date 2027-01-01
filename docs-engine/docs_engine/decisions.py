"""Small, fast judgments from a decision ("System One") model.

These models answer one typed question with a probability instead of prose. They
take the steps where a rule is too blunt and a full agent run is wasteful. Every
answer can be missing, and callers then do the careful thing: run the agent, or
leave a note for a person. A decision never publishes or blocks by itself.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import json
import os
import secrets
import time
from typing import Any, Iterable
import urllib.error
import urllib.request

# Decision services by srn provider ID, with the model to ask.
SERVICES = {"opencode-go": ("https://opencode.ai/inference/go/systemone/v1/systemone", "jev-1.16")}
MAX_STATE = 14_000


class Decider:
    def __init__(self, provider: str = "", key: str | None = None) -> None:
        key = os.environ.get("DOCS_API_KEY", "") if key is None else key
        url, model = SERVICES.get(provider, ("", ""))
        self.url = os.environ.get("DOCS_DECIDER_URL") or url
        self.model = os.environ.get("DOCS_DECIDER_MODEL") or model
        self.key = key
        self.session = secrets.token_hex(16)
        self.asked = self.answered = 0

    @property
    def ready(self) -> bool:
        return bool(self.url and self.key)

    def _ask(self, state: str, question: dict[str, Any]) -> dict[str, Any] | None:
        if not self.ready:
            return None
        self.asked += 1
        body = json.dumps({"state": state[:MAX_STATE], "model": self.model, "questions": {"q": question}}).encode()
        headers = {
            "Authorization": f"Bearer {self.key}", "Content-Type": "application/json",
            "User-Agent": "docs-engine", "x-opencode-session": self.session,
        }
        for wait in (1, 3, 0):
            try:
                with urllib.request.urlopen(urllib.request.Request(self.url, data=body, headers=headers), timeout=20) as reply:
                    answer = json.loads(reply.read())["answers"]["q"]
                self.answered += 1
                return answer if isinstance(answer, dict) else None
            except urllib.error.HTTPError as exc:
                with exc:
                    if exc.code not in {408, 429, 500, 502, 503, 529}:
                        return None
            except (OSError, ValueError, KeyError, TypeError):
                pass
            time.sleep(wait)
        return None

    def yes(self, state: str, question: str) -> float | None:
        """Probability that the answer is yes."""
        answer = self._ask(state, {"type": "noul", "instructions": question})
        value = (answer or {}).get("noul")
        return float(value) if isinstance(value, (int, float)) and 0 <= value <= 1 else None

    def choose(self, state: str, question: str, options: dict[str, str]) -> tuple[str, float] | None:
        """The likeliest option and its probability."""
        answer = self._ask(state, {"type": "choice", "instructions": question, "criteria": options})
        odds = (answer or {}).get("probabilities")
        if not isinstance(odds, dict):
            return None
        known = {k: float(v) for k, v in odds.items() if k in options and isinstance(v, (int, float))}
        best = max(known, key=known.__getitem__, default=None)
        return (best, known[best]) if best is not None else None


def each(work: Any, items: Iterable[Any]) -> list[Any]:
    """Run judgments side by side, gently: the service refuses bursts."""
    with ThreadPoolExecutor(max_workers=3) as pool:
        return list(pool.map(work, items))


def noticeable(decider: Decider, change: str) -> float | None:
    return decider.yes(
        change,
        "Could someone who uses this command-line tool notice this change: a new or different command, setting, output, look, limit or error?",
    )


def supports(decider: Decider, claim: str, quote: str) -> float | None:
    return decider.yes(f"Claim in the docs: {claim}\nSource code: {quote}", "Does the source code show that the claim is true?")


def clear_title(decider: Decider, title: str) -> float | None:
    return decider.yes(
        f"Sidebar title: {title}", "Would a new user of a coding tool know what this docs page is about, from the title alone?"
    )


def best_group(decider: Decider, page: str, groups: dict[str, str]) -> tuple[str, float] | None:
    return decider.choose(page, "A reader opens this docs page. Which need does it serve best?", groups)


def standing_rule(decider: Decider, comments: str, rule: str) -> float | None:
    return decider.yes(
        f"Reviewer comments:\n{comments}\n\nProposed rule: {rule}", "Did the reviewer ask for this rule to apply to future docs too, not just this edit?"
    )
