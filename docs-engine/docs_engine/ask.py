"""One question to `cin`, answered as JSON. It gets no tools, so it can only answer."""
from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import tempfile
from typing import Any


def ask(settings: dict[str, Any], system_text: str, prompt: str) -> dict[str, Any]:
    """One srn answer as a JSON object. It runs without tools, so it can only answer.

    Raises RuntimeError if the call fails and ValueError if the reply isn't an object.
    """
    with tempfile.TemporaryDirectory(prefix="docsync-srn-") as tmp:
        system = Path(tmp) / "system.md"
        system.write_text(system_text, encoding="utf-8")
        cmd = ["cin", "-p", "--system-file", str(system), "--json-object"]
        for key in ("provider", "model", "thinking"):
            if settings.get(key):
                cmd += [f"--{key}", str(settings[key])]
        cmd += ["--limit-tokens", str(settings.get("limit_tokens", "80k"))]
        proc = subprocess.run(cmd, input=prompt, cwd=tmp, capture_output=True, text=True, timeout=300)
    if proc.returncode != 0:
        raise RuntimeError(f"srn exited {proc.returncode}: {proc.stderr.strip()[-300:]}")
    data = json.loads(re.sub(r"^```(?:json)?\n|\n```$", "", proc.stdout.strip()))
    if not isinstance(data, dict):
        raise ValueError("reply is not a JSON object")
    return data
