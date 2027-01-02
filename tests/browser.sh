#!/bin/bash
# Installs the extension into a real browser and drives a page with it.
# Nothing outside a temporary directory changes: bubblewrap covers the
# system extension folders, and a stand-in for pkexec writes to the cover.
# Usage: tests/browser.sh [google-chrome|chromium|brave-browser] [sairen]
set -euo pipefail
browser=${1:-google-chrome} sairen=$(realpath "${2:-zig-out/bin/cin}")
if [[ -z ${SAIREN_BROWSER_TEST-} ]]; then
  d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
  mkdir -p "$d"/{home,bin,chrome,chromium}
  ln -s "$(command -v "$browser")" "$d/bin/$browser"
  printf '#!/bin/sh\necho asked >>"%s/asked"\nexec "$@"\n' "$d" >"$d/bin/pkexec"; chmod +x "$d/bin/pkexec"
  binds=()
  [[ -d /usr/share/google-chrome/extensions ]] && binds+=(--bind "$d/chrome" /usr/share/google-chrome/extensions)
  [[ -d /usr/share/chromium/extensions ]] && binds+=(--bind "$d/chromium" /usr/share/chromium/extensions)
  bwrap --dev-bind / / "${binds[@]}" --unshare-pid --proc /proc --die-with-parent \
    env -u SAIREN_AGENT_ID SAIREN_BROWSER_TEST="$d" HOME="$d/home" XDG_CONFIG_HOME="$d/home/.config" XDG_STATE_HOME="$d/home/state" \
    PATH="$d/bin:/usr/bin:/bin" bash "$0" "$browser" "$sairen"
  exit
fi
d=$SAIREN_BROWSER_TEST
b() { "$sairen" --sairen-tool browser "$@"; }
has() { [[ $1 == *"$2"* ]] || { printf 'FAILED: wanted %s in:\n%s\n' "$2" "$1" >&2; exit 1; }; echo "ok $2"; }
"$sairen" browser install; "$sairen" browser install >/dev/null
[[ $(wc -l <"$d/asked") == 1 ]] && echo 'ok one password prompt, none when nothing changed'
mkdir "$d/www"
cat >"$d/www/index.html" <<'H'
<title>Shop</title><h1>Order</h1><label>Email <input id=e></label><input type=password aria-label=Secret value=hunter2>
<select aria-label=Size><option>Small<option>Large</select><button onclick="if(confirm('Really?'))out.textContent='bought';else out.textContent='sent '+e.value+event.isTrusted">Send</button>
<button disabled>Nope</button><p id=out></p><a href=two.html>Next page</a><div style="height:3000px"></div><button onclick="out.textContent='deep'">Deep</button>
H
sed -i '1s|^|<iframe title=Same src=inner.html width=300 height=80></iframe>|' "$d/www/index.html"
cat >"$d/www/inner.html" <<'H'
<p>Inner page</p><button onclick="this.textContent='pressed'">Inner</button>
H
cat >"$d/www/pay.html" <<'H'
<title>Checkout</title><h1>Pay</h1><a href="#x">Pay options</a><div style="height:1500px"></div>
<iframe title=Card src="http://localhost:8931/card.html" width=500 height=300 style="border:7px solid"></iframe>
<iframe src="http://localhost:8931/two.html" width=1 height=1></iframe>
H
cat >"$d/www/card.html" <<'H'
<div style="height:600px">Card details</div><form onsubmit="out.textContent='submitted '+n.value;return false"><label>Number <input id=n></label></form>
<button onclick="out.textContent='paid '+n.value+event.isTrusted">Pay</button><p id=out></p>
<iframe title=Deep src="http://127.0.0.1:8931/inner.html" width=300 height=80></iframe>
H
# Another extension, which puts a frame of its own in some pages.
mkdir "$d/other"
cat >"$d/other/manifest.json" <<'H'
{"manifest_version":3,"name":"Other","version":"1","content_scripts":[{"matches":["http://127.0.0.1/foreign*"],"js":["c.js"]}],"web_accessible_resources":[{"resources":["f.html"],"matches":["<all_urls>"]}]}
H
echo '<p>Vault</p>' >"$d/other/f.html"
cat >"$d/other/c.js" <<'H'
const add = () => { const f = document.createElement('iframe'); f.src = chrome.runtime.getURL('f.html'); document.body.append(f); return f; };
setTimeout(() => { const f = add(); if (location.search === '?brief') setTimeout(() => f.remove(), 1500); }, 1000);
H
echo '<title>Foreign</title><label>Email <input></label><button onclick="this.textContent=event.isTrusted">Send</button>' >"$d/www/foreign.html"
cat >"$d/browser.py" <<'P'
# Starts the browser on a debugging pipe; SIGUSR1 presses the toolbar button,
# and SIGUSR2 looks at the page named in `ask` the way the user would see it.
import base64, json, os, signal, subprocess, sys
ident, args = sys.argv[1], sys.argv[2:]
r, w = os.pipe(); r2, w2 = os.pipe()
def fds():
    a, b = os.dup(r), os.dup(w2)
    a, b = os.dup2(a, 20), os.dup2(b, 21)
    os.dup2(a, 3); os.dup2(b, 4)
subprocess.Popen(args, preexec_fn=fds, close_fds=False)
os.close(r); os.close(w2)
buf, serial = b"", 0
def call(method, session=None, **params):
    global buf, serial
    serial += 1
    os.write(w, json.dumps({"id": serial, "method": method, "params": params, **({"sessionId": session} if session else {})}).encode() + b"\0")
    while True:
        while b"\0" not in buf: buf += os.read(r2, 65536)
        line, buf = buf.split(b"\0", 1)
        m = json.loads(line)
        if m.get("id") == serial: return m
def press(*_):
    tabs = call("Target.getTargets", filter=[{"type": "tab"}])["result"]["targetInfos"]
    print(call("Extensions.triggerAction", id=ident, targetId=next(t["targetId"] for t in tabs if "two.html" in t["url"])), flush=True)
def look(*_):
    here = os.path.dirname(sys.argv[0])
    wanted = open(f"{here}/ask").read().strip()
    target = next(t for t in call("Target.getTargets")["result"]["targetInfos"] if t["type"] == "page" and t["url"].endswith(wanted))
    session = call("Target.attachToTarget", targetId=target["targetId"], flatten=True)["result"]["sessionId"]
    image = call("Page.captureScreenshot", session)["result"]["data"]
    call("Target.detachFromTarget", sessionId=session)
    open(f"{here}/look.part", "wb").write(base64.b64decode(image))
    os.rename(f"{here}/look.part", f"{here}/look.png")
print(call("Extensions.loadUnpacked", path=os.path.dirname(sys.argv[0]) + "/other"), flush=True)
signal.signal(signal.SIGUSR1, press)
signal.signal(signal.SIGUSR2, look)
while True: signal.pause()
P
echo '<title>Two</title><p>Second page</p>' >"$d/www/two.html"
python3 -m http.server -d "$d/www" --bind 127.0.0.1 8931 >/dev/null 2>&1 &
# Pressing the toolbar button needs a debugging pipe, which Chrome refuses on
# its default profile. This one uses the host manifest install just wrote.
case $browser in google-chrome*) p=google-chrome ;; brave*) p=BraveSoftware/Brave-Browser ;; *) p=chromium ;; esac
mkdir "$d/profile"; ln -s "$XDG_CONFIG_HOME/$p/NativeMessagingHosts" "$d/profile/NativeMessagingHosts"
python3 "$d/browser.py" "$(cat "$XDG_STATE_HOME/sairen/browser/id")" "$browser" --user-data-dir="$d/profile" --remote-debugging-pipe --enable-unsafe-extension-debugging --no-sandbox --ozone-platform=headless --ozone-override-screen-size=1600,1200 --window-size=1280,900 --no-first-run --no-default-browser-check http://127.0.0.1:8931/two.html >"$d/log" 2>&1 &
driver=$!
for _ in $(seq 60); do b tabs >/dev/null 2>&1 && break; sleep .5; done
# The top left pixel, which is the frame's colour whenever the frame shows.
corner() { python3 -c '
import struct, sys, zlib
d, at, z = open(sys.argv[1], "rb").read(), 8, b""
while at < len(d):
    n, kind = struct.unpack(">I4s", d[at:at + 8])
    if kind == b"IDAT": z += d[at + 8:at + 8 + n]
    at += n + 12
print(zlib.decompress(z)[1:4].hex())' "$1"; }
look() { rm -f "$d/look.png"; echo "$1" >"$d/ask"; kill -USR2 $driver; for _ in $(seq 50); do [[ -s $d/look.png ]] && break; sleep .1; done; corner "$d/look.png"; }
has "$(b tabs)" 'no tabs'
has "$(look two.html)" ffffff
kill -USR1 $driver; sleep 2
has "$(look two.html)" b5541c
shared=$(b tabs); [[ $shared == *Two* ]] || tail -c 1500 "$d/log"; has "$shared" 'Two'; has "$(b read)" 'Second page'
kill -USR1 $driver; sleep 1
has "$(look two.html)" ffffff
has "$(b tabs)" 'no tabs'; has "$(b -t "${shared%%[ :]*}" read 2>&1 || true)" 'the user took it back'
has "$(b open http://127.0.0.1:8931/)" 'Shop'
has "$(b read)" 'Inner page'; b click Inner >/dev/null; has "$(b read)" 'pressed'
page=$(b read); has "$page" '# Order'; has "$page" 'text "Email"'; has "$page" '(filled)'
[[ $page != *hunter2* ]] && echo 'ok passwords stay out of read'
b type Email a@b.c >/dev/null; b type Size Large >/dev/null
has "$(b click Send)" 'dismissed it'
has "$(b read)" 'sent a@b.ctrue'; has "$(b read)" '= "Large"'
# What the terminal's browser panel hears, on fd 3: the control, never its value.
heard() { { b "$@" >/dev/null 2>&1; } 3>&1 | tr '\t' '|'; }
told=$(heard click 'Send'); has "$told" 'done|click|'; has "$told" 'button "Send"|1|127.0.0.1:8931|Shop|'
told=$(heard type Email private@b.c); has "$told" 'text "Email"|1|127.0.0.1:8931|Shop|'
[[ $told != *private* ]] && echo 'ok typed text stays out of the panel'
has "$(heard read)" '|1|127.0.0.1:8931|Shop|'
b click Deep >/dev/null; has "$(b read)" 'deep'
has "$(b click Nope 2>&1 || true)" 'disabled'
has "$(b click Missing 2>&1 || true)" 'nothing to use'
has "$(b open file:///etc/passwd 2>&1 || true)" 'only http'
has "$(b -t 99999 read 2>&1 || true)" 'no such driven tab'
b shot "$d/shot.png" >/dev/null; has "$(head -c 8 "$d/shot.png" | tr -d '\0')" PNG
has "$(corner "$d/shot.png")" ffffff
sleep 2; has "$(look 8931/)" b5541c
[[ $(b read) != *'Cinnamon '* ]] && echo 'ok the mark stays out of read'
[[ -z ${KEEP_LOOK-} ]] || { b eval 'scrollTo(0,0)' >/dev/null; b click Send >/dev/null; look 8931/ >/dev/null; cp "$d/look.png" "$KEEP_LOOK-busy.png"; sleep 4; look 8931/ >/dev/null; cp "$d/look.png" "$KEEP_LOOK-idle.png"; }
has "$(b click 'Next page')" 'Two'; has "$(b wait 'Second page')" 'found'
has "$(b back)" 'Shop'; has "$(b eval '1+1')" 2; has "$(b close)" closed
b open http://127.0.0.1:8931/pay.html >/dev/null; b wait 'Inner page' >/dev/null
page=$(b read); has "$page" 'Card details'; has "$page" '1.2 button "Pay"'
[[ $page != *'Second page'* ]] && echo 'ok a hidden frame stays out of read'
b type Number 4242 >/dev/null; b key Enter >/dev/null; has "$(b read)" 'submitted 4242'
b click Pay >/dev/null; has "$(b read)" 'paid 4242true'
b click Inner >/dev/null; has "$(b read)" 'pressed'
b eval "document.body.insertAdjacentHTML('beforeend','<div style=position:fixed;inset:0>Cookies</div>')" >/dev/null
has "$(b click Pay 2>&1 || true)" 'covered by <div> "Cookies"'
# Goal reads on a page too large to read whole: a goal finds its row
# with the dialog still attached, the control can't reach any of it, and
# changes reports the edit instead of the page.
python3 - "$d/www/big.html" <<'P'
import sys
rows = "".join(
    f"<tr><td>Invoice {i}</td><td>{'Acme Corporation' if i == 42 else f'Customer {i}'}</td>"
    f"<td>${i * 37}</td><td>due May {1 + i % 28}</td>"
    f"<td><button onclick=\"this.closest('tr').remove()\">Delete</button> <a href='#i{i}'>Download</a></td></tr>"
    for i in range(1, 151))
nav = "".join(f"<a href='#n{i}'>Section {i}</a> " for i in range(60))
open(sys.argv[1], "w").write(
    f"<title>Invoices</title><nav aria-label='Primary'>{nav}</nav>"
    "<div role='dialog' aria-label='Cookies'><p>We use cookies.</p><button>Accept</button></div>"
    f"<main><h1>Invoices</h1><table>{rows}</table></main><p id=out></p>")
P
b open http://127.0.0.1:8931/big.html >/dev/null
page=$(SAIREN_HARNESS=web_full b read); [[ ${#page} -gt 10000 ]] && echo "ok control read is the whole page (${#page} bytes)"
has "$(SAIREN_HARNESS=web_full b changes 2>&1 || true)" 'usage:'
has "$(b read full)" 'Invoice 99'
page=$(b read 'delete invoice 42 Acme')
has "$page" 'Invoice 42'; has "$page" 'Cookies'
[[ $page != *'Invoice 99'* && ${#page} -lt 7000 ]] && echo "ok goal read is narrow (${#page} bytes)"
has "$(b read)" 'outline'
has "$(b read 'quantum chromodynamics')" 'Nothing on the page matched'
number=$(printf '%s' "$page" | grep -o '\[[0-9]* button "Delete"\]' | head -1 | grep -o '[0-9]*')
b read 'delete invoice 42 Acme' >/dev/null
b eval "document.querySelectorAll('tr')[41].remove();out.textContent='Invoice 42 was deleted.'" >/dev/null
changed=$(b changes)
has "$changed" 'went away:'; [[ ${#changed} -lt 4000 ]] && echo "ok changes is a diff (${#changed} bytes)"
[[ -n $number ]] && echo "ok goal read numbers its controls ($number)"
# Naming one element among many: by its row, card or section, by selector, by text.
cat >"$d/www/aim.html" <<'H'
<title>Aim</title><p id=out>none</p><p>Invoice 99 was deleted.</p>
<table><tr><td>Invoice 4</td><td><button onclick="out.textContent='row 4'">Delete</button></td></tr>
<tr><td>Invoice 42</td><td><button onclick="out.textContent='row 42'">Delete</button></td></tr></table>
<div><div class=card><b>Tent</b><div><label>Qty <input class=qty></label><button onclick="out.textContent='tent '+this.parentNode.querySelector('input').value">Add</button></div></div>
<div class=card><b>Stove</b><div><label>Qty <input class=qty></label><button onclick="out.textContent='stove'">Add</button></div></div></div>
<section><h2>Billing</h2><button onclick="out.textContent='billing'">Edit</button></section>
<section><h2>Shipping</h2><button onclick="out.textContent='shipping'">Edit</button><ul><li>Home <button onclick="out.textContent='only'">Remove</button></li></ul></section>
<div data-testid=plain onclick="out.textContent='plain'">Show <i>more</i></div><span class=price>$12</span><span class=price>$34</span><span class=price hidden>$99</span>
<input type=password class=secret value=hunter2>
H
b open http://127.0.0.1:8931/aim.html >/dev/null
has "$(b click Delete 2>&1 || true)" 'near "Invoice 42'
has "$(b click Delete --in 'Invoice 4')" 'in "Invoice 4"'; has "$(b read css=#out)" 'row 4'
[[ $(b read css=#out) != *'row 42'* ]] || { echo 'FAILED: clicked the wrong row'; exit 1; }
b click Delete --in 'invoice 42' >/dev/null; has "$(b read css=#out)" 'row 42'
has "$(b click Delete --in 'Invoice 99' 2>&1 || true)" 'is named "Delete" in "Invoice 99"'
has "$(b click Remove --in 'Invoice 99' 2>&1 || true)" 'is named "Remove" in "Invoice 99"'
b type Qty 7 --in Tent >/dev/null; b click Add --in Tent >/dev/null; has "$(b read css=#out)" 'tent 7'
b click Edit --in Shipping >/dev/null; has "$(b read css=#out)" 'shipping'
b click 'css=[data-testid=plain]' >/dev/null; has "$(b read css=#out)" 'plain'
b click Edit --in Billing >/dev/null; b click 'text=show more' >/dev/null; has "$(b read css=#out)" 'plain'
prices=$(b read css=.price); has "$prices" '2 found'; has "$prices" '$34'
[[ $prices != *'$99'* && $(b read css=.secret) != *hunter2* ]] || { echo 'FAILED: read showed something hidden'; exit 1; }
has "$(b click css=.price 2>&1 || true)" 'matches 2 elements'
has "$(b click 'css=[[' 2>&1 || true)" "isn't a valid CSS selector"
has "$(b click css=sairen-control 2>&1 || true)" 'nothing visible'
has "$(b click Show more 2>&1 || true)" 'quote a name'
has "$(b click 1 --in Tent 2>&1 || true)" 'already means one element'
has "$(b wait css=.price 2)" 'found'; has "$(b wait css=.missing 1 2>&1 || true)" "didn't appear"
# An agent stays in its own tab, and a page that's showing is left alone.
as() { local id=$1; shift; SAIREN_AGENT_ID=$id b "$@"; }
tab() { sed -n 's/^tab \([0-9]*\):.*/\1/p' <<<"$1"; }
same() { [[ -n $1 && $1 == "$2" ]] || { echo "FAILED: $3 ($1, $2)"; exit 1; }; echo "ok $3"; }
other() { [[ -n $1 && $1 != "$2" ]] || { echo "FAILED: $3 ($1, $2)"; exit 1; }; echo "ok $3"; }
ann=$(tab "$(as ann open http://127.0.0.1:8931/)")
as ann type Email half@done >/dev/null
again=$(as ann open http://127.0.0.1:8931/); has "$again" 'left as it was'; same "$(tab "$again")" "$ann" 'the same page stays in its tab'
has "$(as ann read)" 'half@done'
bob=$(tab "$(as bob open http://127.0.0.1:8931/two.html)"); other "$bob" "$ann" 'another agent gets a tab of its own'
has "$(as ann read)" 'half@done'; has "$(as bob read)" 'Second page'
has "$(as ann tabs)" "$ann (current)"; has "$(as bob tabs)" "$bob (current)"
has "$(as eve read 2>&1 || true)" 'no such driven tab'
has "$(as bob -t "$ann" read)" 'half@done'; has "$(as bob read)" 'half@done'; has "$(as bob -t "$bob" read)" 'Second page'
again=$(as ann open http://127.0.0.1:8931/ --reload); same "$(tab "$again")" "$ann" 'a reload stays in the tab'
[[ $(as ann read) != *half@done* ]] || { echo 'FAILED: it did not reload'; exit 1; }
as ann type Email hash@x >/dev/null; as ann eval 'location.hash="part"' >/dev/null
as ann open 'http://127.0.0.1:8931/#part' --reload >/dev/null; [[ $(as ann read) != *hash@x* ]] || { echo 'FAILED: a # kept it from reloading'; exit 1; }
same "$(tab "$(as ann open http://127.0.0.1:8931/aim.html)")" "$ann" 'another page takes the same tab'
second=$(tab "$(as ann open http://127.0.0.1:8931/two.html --new)"); other "$second" "$ann" '--new keeps both'
same "$(tab "$(as ann open http://127.0.0.1:8931/big.html)")" "$second" 'it goes on in the one last used'
same "$(tab "$(as ann -t "$ann" open http://127.0.0.1:8931/two.html)")" "$ann" '-t names the tab to use'
as ann open http://127.0.0.1:1/ >/dev/null 2>&1 && { echo 'FAILED: opened a dead address'; exit 1; }
as ann open http://127.0.0.1:1/ >/dev/null 2>&1 && { echo 'FAILED: took a failed page for an open one'; exit 1; }
has "$(as ann open http://127.0.0.1:8931/missing.html)" 'opened'; has "$(as ann open http://127.0.0.1:8931/missing.html)" 'opened'
as ann -t "$second" close >/dev/null; same "$(tab "$(as ann open http://127.0.0.1:8931/)")" "$ann" 'a closed tab gives way to the one before'
as hal open http://127.0.0.1:8931/two.html >/dev/null; as hal open http://127.0.0.1:8931/aim.html >/dev/null
has "$(as hal back)" 'Two'; has "$(as hal read)" 'Second page'; has "$(as hal back 2>&1 || true)" 'no page to go back to'; as hal close >/dev/null
# Another extension's frame shuts sairen out of the page, but costs no tab.
foreign=$(tab "$(as fay open http://127.0.0.1:8931/foreign.html)"); sleep 2
count=$(b tabs | wc -l)
has "$(as fay read 2>&1 || true)" 'another extension'; has "$(as fay tabs)" "$foreign (current)"
again=$(as fay open http://127.0.0.1:8931/foreign.html); has "$again" 'another extension'; same "$(tab "$again")" "$foreign" 'opening it again makes no tab'
same "$(tab "$(as fay open http://127.0.0.1:8931/two.html)")" "$foreign" 'the next page opens in the same tab'; has "$(as fay read)" 'Second page'
as fay open http://127.0.0.1:8931/foreign.html >/dev/null; sleep 2; has "$(as fay back)" 'Two'; has "$(as fay read)" 'Second page'
as fay open http://127.0.0.1:8931/foreign.html >/dev/null; sleep 2
same "$(tab "$(as fay open http://127.0.0.1:8931/foreign.html --reload)")" "$foreign" 'a reload stays there too'
as fay open 'http://127.0.0.1:8931/foreign.html?brief' >/dev/null; as fay type Email kept@x >/dev/null; sleep 1.2
has "$(as fay read 2>&1 || true)" 'another extension'; sleep 2
has "$(as fay read)" 'kept@x'; as fay click Send >/dev/null; has "$(as fay read)" 'button "true"'
same "$(b tabs | wc -l)" "$count" 'none of that added a tab'
as fay close >/dev/null; has "$(as fay read 2>&1 || true)" "tab $foreign: it was closed"
# A tab the user shares is theirs, even when it's the current one.
[[ -n $(b tabs) ]] && for id in $(b tabs | grep 'two.html' | sed 's/[ :].*//'); do b -t "$id" close >/dev/null; done
kill -USR1 $driver; sleep 2
theirs=$(b tabs | grep 'two.html' | sed 's/[ :].*//'); has "$(b tabs)" "$theirs (current)"
has "$(as ann read)" 'Shop'; has "$(as dan read)" 'Second page'
same "$(tab "$(as ann open http://127.0.0.1:8931/aim.html)")" "$ann" 'a shared tab is not taken over'
other "$(tab "$(as cy open http://127.0.0.1:8931/aim.html)")" "$theirs" 'nor by an agent without a tab'
has "$(b tabs)" "$theirs: Two"
# The user takes a tab over, signs in with trusted input, and hands it back.
cat >"$d/www/login.html" <<'H'
<title>Login</title><style>*{margin:0}input,select,button{position:absolute;left:0;width:400px;height:100px}</style>
<input id=u aria-label=User style="top:0"><input id=p type=password aria-label=Password style="top:100px">
<select id=s style="top:200px"><option>North<option>South</select>
<button style="top:300px" onclick="out.textContent=[u.value,p.value.length,s.value,event.isTrusted].join()">Go</button><p id=out style="position:absolute;top:420px"></p>
H
as ann open http://127.0.0.1:8931/login.html >/dev/null
link=$({ as ann handoff >/dev/null; } 3>&1 | cut -f4); has "$link" 'http://127.0.0.1:'
cat >"$d/phone.py" <<'P'
import base64, json, struct, subprocess, sys, urllib.request
base, key = sys.argv[1].split('#')
def ask(action, **body):
    r = urllib.request.Request(base + action, json.dumps(body).encode(), {'authorization': 'Bearer ' + key})
    got = json.load(urllib.request.urlopen(r, timeout=50))
    assert got['ok'], (action, got)
    return got
got = ask('claim'); key = got['session']
assert len(json.loads(got['spot'])) == 4, got
refused = subprocess.run(sys.argv[2:] + ['read'], capture_output=True, text=True)
assert refused.returncode and 'taken the browser over' in refused.stderr, refused
got = ask('look'); assert got['site'] == '127.0.0.1:8931', got['site']
wide, high = struct.unpack('>II', base64.b64decode(got['image'])[16:24])
def tap(y): return json.loads(ask('tap', x=200 / wide, y=y / high)['text'])
assert tap(50)['label'] == 'User'; ask('type', text='me')
field = tap(150); assert field['type'] == 'password' and field['value'] == ""; ask('type', text='hunter2')
field = tap(250); assert field['kind'] == 'select' and field['options'] == ['North', 'South'], field; ask('type', text='South')
assert tap(350)['kind'] == 'click'
ask('look'); ask('done')
P
python3 "$d/phone.py" "$link" "$sairen" --sairen-tool browser && echo 'ok the user signs in from the page'
has "$(as ann read css=#out)" 'me,7,South,true'
has "$(as ann eval 'JSON.stringify([u.value, p.value, document.querySelectorAll("[data-sairen-pick],[data-sairen-secret]").length])')" '["me","",0]'
# An extension from before agents had names refuses the name, having done nothing.
mkdir -p "$d/old/sairen/browser"
python3 - "$d/old/sairen/browser/1.sock" "$d/old/asked" <<'P' &
import json, socket, struct, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen()
while True:
    c, _ = s.accept()
    head = c.recv(4, socket.MSG_WAITALL)
    if len(head) < 4: continue
    args = json.loads(c.recv(struct.unpack("<I", head)[0], socket.MSG_WAITALL))
    open(sys.argv[2], "a").write(json.dumps(args) + "\n")
    ok = args[0] in ("open", "nread")
    reply = json.dumps({"id": 1, "ok": ok, "text": "opened\ntab 5: Old http://a.test/" if ok else "see m.browser usage"}).encode()
    c.sendall(struct.pack("<I", len(reply)) + reply); c.close()
P
for _ in $(seq 50); do [[ -S $d/old/sairen/browser/1.sock ]] && break; sleep .1; done
aged() { XDG_STATE_HOME="$d/old" as ann "$@"; }
has "$(aged open http://a.test/)" 'older cinnamon extension'
[[ $(grep -c '^\["open"' "$d/old/asked") == 1 ]] || { echo 'FAILED: an old extension opened twice'; exit 1; }
[[ $(aged read) != *older* ]] && echo 'ok only open mentions an old extension'
"$sairen" browser uninstall
[[ -z $(ls "$d/chrome" "$d/chromium" | grep json || true) ]] && echo 'ok uninstall removes registration'
