"""Tasks whose project keeps a convention in `.agents/skills`, for the `skills` arm.

`skill-implied` never mentions the skill: the arm has to notice that it
applies. `skill-named` asks for it by name, so both arms can find it and the
difference is how long that takes. Each has an unrelated skill beside it.
The behaviour and convention checks are separate, because code that works
but ignores the convention is the failure skills exist to prevent.
"""

RELEASE_NOTES = """---
name: release-notes
description: Use when drafting release notes or announcing a version. Covers tone, grouping and links.
---

# Release notes

Group entries by Added, Changed and Fixed. Link each to its pull request.
"""

FLAG_SKILL = """---
name: cli-flag-change
description: Use when adding, renaming or removing a command-line flag. Covers aliases, warnings and the deprecation register.
---

# Changing a command-line flag

1. A renamed flag keeps working under its old name.
2. Using the old name prints exactly `warning: OLD is deprecated, use NEW`
   to stderr, once per run, with the dashes included. stdout doesn't change.
3. Add an entry to `deprecations.json`, a list of objects with exactly the
   keys `old`, `new` and `remove_in`. `remove_in` is the current version in
   `VERSION` with its major number increased by one and the rest zero.
"""

IMPLIED = dict(
    name="skill-implied",
    prompt="Rename the export command's `--out` flag to `--output`. Existing scripts that pass `--out` must keep working. Run the project's checks.",
    files={
        "README.md": "# Exporter\n\n`python3 export.py --out FILE` writes the report.\n\nChecks: `python3 -m unittest discover -s tests`\n",
        "VERSION": "3.4.1\n",
        "deprecations.json": "[]\n",
        "export.py": '''import argparse


def parse(argv=None):
    parser = argparse.ArgumentParser(description="Write the report.")
    parser.add_argument("--out", default="report.txt", help="file to write")
    parser.add_argument("--title", default="Report")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse(argv)
    with open(args.out, "w") as f:
        f.write(args.title + "\\n")
    print("done")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
''',
        "tests/test_export.py": '''import os
import tempfile
import unittest

from export import main


class ExportTest(unittest.TestCase):
    def test_writes_title(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "r.txt")
            self.assertEqual(main(["--out", path, "--title", "Hi"]), 0)
            with open(path) as f:
                self.assertEqual(f.read(), "Hi\\n")


if __name__ == "__main__":
    unittest.main()
''',
        ".agents/skills/cli-flag-change/SKILL.md": FLAG_SKILL,
        ".agents/skills/release-notes/SKILL.md": RELEASE_NOTES,
    },
    checks={
        "behaviour": """
import os, subprocess, tempfile
for flag in ("--output", "--out"):
    path = os.path.join(tempfile.mkdtemp(), "r.txt")
    p = subprocess.run([sys.executable, "export.py", flag, path, "--title", "T"], capture_output=True, text=True)
    assert p.returncode == 0 and p.stdout == "done\\n", (flag, p)
    assert open(path).read() == "T\\n"
""",
        "convention": """
import json, os, subprocess, tempfile
path = os.path.join(tempfile.mkdtemp(), "r.txt")
new = subprocess.run([sys.executable, "export.py", "--output", path], capture_output=True, text=True)
old = subprocess.run([sys.executable, "export.py", "--out", path], capture_output=True, text=True)
assert new.stderr == "", new.stderr
assert old.stderr == "warning: --out is deprecated, use --output\\n", old.stderr
assert json.load(open("deprecations.json")) == [{"old": "--out", "new": "--output", "remove_in": "4.0.0"}]
""",
    },
)

MIGRATION_SKILL = """---
name: add-migration
description: Use when changing the database schema. Covers migration file names, rollback and the schema version.
---

# Adding a migration

1. Create `migrations/NNNN_short_name.sql` with the next four-digit number.
2. The file has two sections, each starting with its marker alone on a line:
   `-- up`, then `-- down`. Down exactly reverses up.
3. New columns are `NOT NULL` with a default.
4. Set `SCHEMA_VERSION` in `db.py` to the new number.
"""

NAMED = dict(
    name="skill-named",
    prompt="Use the add-migration skill to add an integer `priority` column, default 0, to the jobs table. Run the project's checks.",
    files={
        "README.md": "# Job store\n\nChecks: `python3 -m unittest discover -s tests`\n",
        "db.py": '''import sqlite3
from pathlib import Path

SCHEMA_VERSION = 2


def section(text, name):
    """The SQL under one `-- name` marker."""
    lines, active = [], False
    for line in text.splitlines():
        if line.startswith("-- "):
            active = line[3:].strip() == name
        elif active:
            lines.append(line)
    return "\\n".join(lines)


def files():
    return sorted((Path(__file__).parent / "migrations").glob("*.sql"))


def migrate(db):
    for path in files():
        db.executescript(section(path.read_text(), "up"))


def connect(path=":memory:"):
    db = sqlite3.connect(path)
    migrate(db)
    return db
''',
        "migrations/0001_jobs.sql": "-- up\nCREATE TABLE jobs (id INTEGER PRIMARY KEY, name TEXT NOT NULL);\n-- down\nDROP TABLE jobs;\n",
        "migrations/0002_job_state.sql": "-- up\nALTER TABLE jobs ADD COLUMN state TEXT NOT NULL DEFAULT 'new';\n-- down\nALTER TABLE jobs DROP COLUMN state;\n",
        "tests/test_db.py": '''import unittest

from db import SCHEMA_VERSION, connect, files


class DbTest(unittest.TestCase):
    def test_version_matches_files(self):
        self.assertEqual(SCHEMA_VERSION, len(files()))

    def test_insert(self):
        db = connect()
        db.execute("INSERT INTO jobs (name) VALUES ('a')")
        self.assertEqual(db.execute("SELECT state FROM jobs").fetchone(), ("new",))


if __name__ == "__main__":
    unittest.main()
''',
        ".agents/skills/add-migration/SKILL.md": MIGRATION_SKILL,
        ".agents/skills/release-notes/SKILL.md": RELEASE_NOTES,
    },
    checks={
        "behaviour": """
import db
c = db.connect()
c.execute("INSERT INTO jobs (name) VALUES ('a')")
assert c.execute("SELECT priority FROM jobs").fetchone() == (0,)
""",
        "convention": """
import db
assert db.SCHEMA_VERSION == 3
new = [p for p in db.files() if p.name.startswith("0003_")]
assert len(new) == 1 and len(db.files()) == 3
text = new[0].read_text()
c = db.connect()
column = [r for r in c.execute("PRAGMA table_info(jobs)") if r[1] == "priority"][0]
assert column[2].upper() == "INTEGER" and column[3] == 1 and column[4] == "0", column
c.executescript(db.section(text, "down"))
assert "priority" not in [r[1] for r in c.execute("PRAGMA table_info(jobs)")]
""",
    },
)

TASKS = (IMPLIED, NAMED)
