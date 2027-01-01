#!/usr/bin/env python3
"""m.secret: keys used by location, and never shown to the model."""
import base64
import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

CINNAMON = str(Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/cinnamon").resolve())
# All made up.
KEYS = dict(env="Zq81mNb72LpXc93Vt", nested="Hy64gTr53WsEd42Rf", vault="Ku97jMn86BvCx75Zl", shell="Pw31oIu20YtRe19Qa", ring="Fd58sAz47XqWe36Rt",
            saved="Bn29vCx48ZaQw73Se", second="Mk65lOp12IuYt98Gh")
PEM = "-----BEGIN PRIVATE KEY-----\nMIIabc123DEF456ghi789\nJKLmno012PQR345stu678\n-----END PRIVATE KEY-----"
requests, script = [], ""


class Provider(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        requests.append(body)
        delta = {"content": "done"}
        if len(requests) == 1:  # later ones may carry mail
            if isinstance(script, list):
                calls = [{"index": i, "id": f"c{i+1}", "type": "function", "function": {
                    "name": name, "arguments": json.dumps(args)}} for i, (name, args) in enumerate(script)]
            else:
                calls = [{"index": 0, "id": "c1", "type": "function", "function": {
                    "name": "execute", "arguments": json.dumps({"script": script})}}]
            delta = {"tool_calls": calls}
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        event = {"choices": [{"delta": delta, "finish_reason": "tool_calls" if "tool_calls" in delta else "stop"}]}
        self.wfile.write(f"data: {json.dumps(event)}\n\ndata: [DONE]\n\n".encode())

    def do_GET(self):
        self.send_error(404)

    def log_message(self, *_):
        pass


def traces(text):
    """Keys that show in `text` whole, in part or encoded."""
    found = []
    for name, v in [*KEYS.items(), *((f"PEM {i}", l) for i, l in enumerate(PEM.split("\n")[1:3]))]:
        raw = v.encode()
        forms = {"part": [v[i:i + 10] for i in range(len(v) - 9)], "hex": [raw.hex(), raw.hex().upper()],
                 "base64": [base64.b64encode(b"x" * n + raw).decode()[4:20] for n in range(3)]}
        found += [f"{name} {kind}" for kind, parts in forms.items() if any(p in text for p in parts)]
    return found


def check(name, ok, detail=""):
    print(("ok    " if ok else "FAIL  ") + name, flush=True)
    if not ok:
        raise SystemExit(str(detail)[-3000:])


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()

with tempfile.TemporaryDirectory(prefix="cinnamon-sources-") as tmp:
    tmp = Path(tmp).resolve()
    project, config, state, tools = (tmp / n for n in ("project", "config", "state", "bin"))
    for d in (project / "api", config, tools):
        d.mkdir(parents=True)
    settings = {"base_url": f"http://127.0.0.1:{server.server_port}/v1", "model": "m", "decider": "off", "isolation": "shared"}
    (config / "settings.json").write_text(json.dumps(settings))
    (config / "settings.json").chmod(0o600)
    (config / "secrets.env").write_text("RING_TOKEN=keyring:service=x,user=me\n")
    dotenv = f'APP_KEY={KEYS["env"]}\nPORT=3000\nDB_PASSWORD=postgres\nVAULT_TOKEN=op://Dev/item/field\nCERT="{PEM}"\n'
    (project / ".env").write_text(dotenv)
    (project / "api/.env").write_text(f"API_TOKEN={KEYS['nested']}\n")
    # Stand-ins, so no test reaches a real vault or keyring.
    items = [{"id": "i1", "title": "Mail Relay", "vault": {"id": "v1", "name": "Dev"}}, {"id": "i2", "title": "Other", "vault": {"id": "v1", "name": "Dev"}}]
    item = {"fields": [{"type": "CONCEALED", "reference": "op://Dev/Mail Relay/password", "value": KEYS["vault"]}, {"type": "STRING", "reference": "op://Dev/Mail Relay/username", "value": "me"}]}
    ring = tmp / "ring"
    ring.mkdir()
    (ring / "service x user me").write_text(KEYS["ring"])
    for name, text in (("op", f"""case "$*" in
"read --no-newline op://Dev/item/field") printf %s "{KEYS['vault']}" ;;
"item list --format json") echo asked >> '{tmp}/op.log'; echo '{json.dumps(items)}' ;;
"item get i1 --vault v1 --format json") echo '{json.dumps(item)}' ;;
*) exit 1 ;; esac"""), ("secret-tool", f"""verb=$1; shift; cd '{ring}' || exit 1
case $verb in store) [ ! -e ../noring ] || exit 1; shift; cat > "$*" ;; lookup) cat "$*" ;; esac""")):
        (tools / name).write_text(f"#!/bin/sh\n{text}\n")
        (tools / name).chmod(0o755)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CINNAMON_", "SECRET_"))}
    env.update(HOME=str(tmp), CINNAMON_CONFIG_DIR=str(config), XDG_STATE_HOME=str(state), SHELL_TOKEN=KEYS["shell"],
               PATH=f"{tools}:{env['PATH']}")

    def run(text):
        """What the model is told after the script, having checked nothing leaked."""
        global script
        script = text
        requests.clear()
        r = subprocess.run([CINNAMON, "-p", "go"], cwd=project, env=env, capture_output=True, text=True, timeout=60)
        assert r.returncode == 0 and len(requests) >= 2, r.stderr
        seen = json.dumps(requests) + r.stdout + r.stderr + "".join(
            p.read_text(errors="replace") for p in state.rglob("*") if p.is_file())
        leaks = traces(seen)
        label = (text[0][0] + " " + str(text[0][1])) if isinstance(text, list) else text.splitlines()[0]
        check(f"no leak: {label[:60]}", not leaks, (leaks, requests[1]["messages"][-1]))
        return "\n".join(m["content"] for m in requests[1]["messages"] if m["role"] == "tool")

    def saved(name):
        return (project / name).read_text()

    out = run([("execute", {"script": "cat .env; env | grep SHELL_TOKEN"}), ("read", {"path": "api/.env"})])
    check("the prompt advertises it", "m.secret run NAME" in requests[0]["messages"][0]["content"])
    check("printing env files shows names and markers", "APP_KEY=[hidden value; use it with m.secret run APP_KEY -- COMMAND]" in out
          and "m.secret run API_TOKEN=api/.env -- COMMAND]" in out and "PORT=3000" in out and "DB_PASSWORD=postgres" in out, out)

    out = run("m.secret list")
    check("list names keys and places", all(n in out for n in ("APP_KEY", "VAULT_TOKEN", "RING_TOKEN", "SHELL_TOKEN")), out)

    out = run("m.secret run APP_KEY T=api/.env#API_TOKEN VAULT_TOKEN RING_TOKEN SHELL_TOKEN CERT -- bash -c "
              "'printf %s \"$APP_KEY $T $VAULT_TOKEN $RING_TOKEN $SHELL_TOKEN\" > got; printf %s \"$CERT\" > cert; cat got cert'\n"
              "echo \"outside: ${APP_KEY-unset}\"")
    check("the command gets every real value", saved("got") == " ".join(KEYS[k] for k in ("env", "nested", "vault", "ring", "shell"))
          and saved("cert") == PEM, saved("got"))
    check("the rest of the script doesn't", "outside: unset" in out, out)

    out = run("m.parallel <<'JOBS'\nm.secret run VAULT_TOKEN -- printenv VAULT_TOKEN\n---\nx=$(m.secret run RING_TOKEN -- printenv RING_TOKEN); echo \"$x\"\nJOBS")
    check("jobs and substitutions are hidden too", out.count("[hidden value;") == 2, out)

    out = run("m.secret run APP_KEY -- bash -c 'exit 7' || echo \"status $?\"\nm.secret run NOPE -- true || echo missing\n"
              "m.secret run VAULT_TOKEN -- touch ran 3>file || echo refused")
    check("status passes through, and failures are clear", "status 7" in out and "NOPE isn't in" in out and "missing" in out, out)
    check("without the agent's pipe nothing runs", "refused" in out and not (project / "ran").exists() and saved("file") == "", out)

    out = run([("read", {"path": ".env"}), ("execute", {"script": "cat .env; rm .env"})])
    check("deleting the file doesn't unhide it", "[hidden value;" in out, out)
    (project / ".env").write_text(dotenv)
    marked = "APP_KEY=[hidden value; use it with m.secret run APP_KEY -- COMMAND]"
    out = run([
        ("write", {"path": ".env", "content": marked + "\n"}),
        ("edit", {"path": ".env", "old": "PORT=3000", "new": marked}),
        ("edit", {"path": ".env", "old": "PORT=3000", "new": "PORT=4000"}),
    ])
    check("a marker can't overwrite a key", out.count("nothing was written:") == 2 and saved(".env") == dotenv.replace("3000", "4000"), out)

    out = run("m.secret search app key; m.secret search api token; m.secret search nothing-like-this")
    check("search matches words and gives usable arguments", "APP_KEY  (.env)" in out and "API_TOKEN=api/.env  (api/.env)" in out
          and "PORT" not in out and "no key matches" in out, out)
    (tmp / "op.log").unlink()
    store = tmp / ".password-store/web"
    store.mkdir(parents=True)
    (store / "forum.gpg").write_text("x")
    out = run("m.secret search forum")
    check("search finds pass entries", "NAME=pass:web/forum" in out, out)
    out = run("m.secret search mail relay")
    check("search finds 1Password fields, not values", "'NAME=op://Dev/Mail Relay/password'" in out and "username" not in out, out)
    (tmp / "op.log").unlink()
    run("m.secret search app")
    check("a local match doesn't ask 1Password", not (tmp / "op.log").exists())

    env["SECRET_7F3A2C"] = KEYS["saved"]
    out = run("m.secret save MINE=env:SECRET_7F3A2C; m.secret search mine; m.secret run MINE -- bash -c 'printf %s $MINE > got'")
    own = config / "secrets.env"
    check("save puts a value in the keyring and a pointer in the file", "in the user's keyring" in out and saved("got") == KEYS["saved"]
          and "MINE=keyring:service=cinnamon,name=MINE\n" in own.read_text() and KEYS["saved"] not in own.read_text()
          and own.stat().st_mode & 0o777 == 0o600 and "RING_TOKEN=" in own.read_text(), out)
    env["OTHER"] = KEYS["second"]
    out = run("m.secret save MINE=env:OTHER || echo kept; m.secret run MINE -- bash -c 'printf %s $MINE > got'")
    check("a saved key isn't overwritten", "already has a value" in out and "kept" in out and saved("got") == KEYS["saved"], out)
    out = run("m.secret save MINE=env:OTHER --replace; m.secret run MINE -- bash -c 'printf %s $MINE > got'")
    check("unless asked", saved("got") == KEYS["second"], out)
    out = run("m.secret save POINTER=op://Dev/item/field; m.secret run POINTER -- bash -c 'printf %s $POINTER > got'")
    check("a password manager's key is saved as a pointer", "POINTER=op://Dev/item/field\n" in own.read_text() and saved("got") == KEYS["vault"], out)
    (tmp / "noring").touch()
    out = run("m.secret save FILED=env:SECRET_7F3A2C; m.secret run FILED -- bash -c 'printf %s $FILED > got'")
    check("without a keyring it says the file holds plain text", "as plain text in" in out and saved("got") == KEYS["saved"]
          and own.stat().st_mode & 0o777 == 0o600, out)

    subprocess.run(["git", "init", "-q", str(project)], check=True)
    before, mode = saved(".env"), (project / ".env").stat().st_mode
    out = run("printf '%s\\n' \"$OTHER\" | m.secret save PIPED=- --to .env; m.secret run PIPED -- bash -c 'printf %s $PIPED > got'\n"
              "m.secret save X='[Secret GitHub token, hidden; scripts can use $SECRET_7F3A2C]' || true\n"
              "echo '[Secret GitHub token, hidden; scripts can use $SECRET_7F3A2C]' | m.secret save X=- || echo marker\n"
              "m.secret save X=env:OTHER --to main.py || echo nofile\nm.secret save X=env:OTHER 3>file || echo nopipe")
    check("a piped key goes into the project's file and nothing else changes", saved("got") == KEYS["second"]
          and saved(".env") == before + f"PIPED={KEYS['second']}\n" and (project / ".env").stat().st_mode == mode, out)
    check("Git's view of the file is mentioned", "warning: Git doesn't ignore .env" in out, out)
    check("markers, other files and a missing pipe are refused", all(w in out for w in ("marker", "nofile", "nopipe"))
          and "X=" not in own.read_text().replace("XX", "") and not (project / "main.py").exists() and saved("file") == "", out)
    (project / ".env").write_text(before)

    # Ways around an exact match on script output.
    big = "python3 -c \"v = open('.env').read().split('=')[1].split()[0]; print(v * 9000)\""
    run(big)
    run("python3 -c \"v = open('.env').read().split('=')[1].split()[0]; print(('x' * 50 + v) * 3000)\"")
    run(f"m.parallel <<'JOBS'\n{big}\n---\necho hi\nJOBS")
    run("m.secret run VAULT_TOKEN -- printenv VAULT_TOKEN | m.guide found")
    run("m.secret run VAULT_TOKEN CERT -- bash -c 'for p in \"\" u: us: use:; do printf %s \"$p$VAULT_TOKEN\" | base64; done; echo \"$CERT\" | base64; "
        "printf %s \"$VAULT_TOKEN\" | od -An -tx1 | tr -d \" \\n\"; echo; echo \"$VAULT_TOKEN\" | fold -w 12'")
    run("v=$(m.secret run VAULT_TOKEN -- printenv VAULT_TOKEN); m.verify unit test -n \"$v\"; echo $v > c.json; cat c.json")
    run("m.secret run VAULT_TOKEN -- bash -xc 'curl --badflag $VAULT_TOKEN' || true")
    for way in ("cd api; cat .env", "d=api; cat $d/.env", "grep -r TOKEN .", "cat ~/project/api/.env"):
        out = run(way)
        check("  and shows a marker", "[hidden value; use it with m.secret run API_TOKEN=" in out, out)
    run([("write", {"path": "n", "content": (project / ".env").read_text()}),
         ("edit", {"path": "n", "old": "PORT=4000", "new": "PORT=1"}),
         ("read", {"path": "n"})])
    (project / "server1.pem").write_text("x")
    env["TLS_KEY"] = str(project / "server1.pem")
    run("m.agent --shared 'read things'; echo $TLS_KEY; pwd")
    out = requests[-1]["messages"][-1]["content"]  # the subagent's request came between
    check("folders and paths to key files stay readable", f"{project}/server1.pem\n{project}\n" in out and len(requests) == 3
          and all(f"Working directory: {project}" in r["messages"][0]["content"] for r in requests), out)

    run("m.term job leakjob 'cat .env api/.env; sleep 1'; m.inbox wait 20")
    check("a background job's message arrives without them", any("m.secret run APP_KEY" in json.dumps(r) for r in requests), requests[-1])

    # Text that never went through a script.
    (project / "AGENTS.md").write_text(f"The key is {KEYS['env']}\nand {KEYS['nested']}\n")
    settings["trusted_folders"] = {str(project): True}
    (config / "settings.json").write_text(json.dumps(settings))
    run("true")
    check("a key in AGENTS.md is hidden in the request itself", "The key is [hidden value;" in requests[0]["messages"][0]["content"])
print("secret sources: all checks passed")
