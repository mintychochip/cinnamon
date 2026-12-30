#!/bin/bash
# Installs the extension into a real browser and drives a page with it.
# Nothing outside a temporary directory changes: bubblewrap covers the
# system extension folders, and a stand-in for pkexec writes to the cover.
# Usage: tests/browser.sh [google-chrome|chromium|brave-browser] [cinnamon]
set -euo pipefail
browser=${1:-google-chrome} cinnamon=$(realpath "${2:-zig-out/bin/cinnamon}")
if [[ -z ${CINNAMON_BROWSER_TEST-} ]]; then
  d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
  mkdir -p "$d"/{home,bin,chrome,chromium}
  ln -s "$(command -v "$browser")" "$d/bin/$browser"
  printf '#!/bin/sh\necho asked >>"%s/asked"\nexec "$@"\n' "$d" >"$d/bin/pkexec"; chmod +x "$d/bin/pkexec"
  binds=()
  [[ -d /usr/share/google-chrome/extensions ]] && binds+=(--bind "$d/chrome" /usr/share/google-chrome/extensions)
  [[ -d /usr/share/chromium/extensions ]] && binds+=(--bind "$d/chromium" /usr/share/chromium/extensions)
  bwrap --dev-bind / / "${binds[@]}" --unshare-pid --proc /proc --die-with-parent \
    env CINNAMON_BROWSER_TEST="$d" HOME="$d/home" XDG_CONFIG_HOME="$d/home/.config" XDG_STATE_HOME="$d/home/state" \
    PATH="$d/bin:/usr/bin:/bin" bash "$0" "$browser" "$cinnamon"
  exit
fi
d=$CINNAMON_BROWSER_TEST
b() { "$cinnamon" --cinnamon-tool browser "$@"; }
has() { [[ $1 == *"$2"* ]] || { printf 'FAILED: wanted %s in:\n%s\n' "$2" "$1" >&2; exit 1; }; echo "ok $2"; }
"$cinnamon" browser install; "$cinnamon" browser install >/dev/null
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
cat >"$d/browser.py" <<'P'
# Starts the browser on a debugging pipe; SIGUSR1 presses the toolbar button.
import json, os, signal, subprocess, sys
ident, args = sys.argv[1], sys.argv[2:]
r, w = os.pipe(); r2, w2 = os.pipe()
def fds():
    a, b = os.dup(r), os.dup(w2)
    a, b = os.dup2(a, 20), os.dup2(b, 21)
    os.dup2(a, 3); os.dup2(b, 4)
subprocess.Popen(args, preexec_fn=fds, close_fds=False)
os.close(r); os.close(w2)
buf, serial = b"", 0
def call(method, **params):
    global buf, serial
    serial += 1
    os.write(w, json.dumps({"id": serial, "method": method, "params": params}).encode() + b"\0")
    while True:
        while b"\0" not in buf: buf += os.read(r2, 65536)
        line, buf = buf.split(b"\0", 1)
        m = json.loads(line)
        if m.get("id") == serial: return m
def press(*_):
    tabs = call("Target.getTargets", filter=[{"type": "tab"}])["result"]["targetInfos"]
    print(call("Extensions.triggerAction", id=ident, targetId=next(t["targetId"] for t in tabs if "two.html" in t["url"])), flush=True)
signal.signal(signal.SIGUSR1, press)
while True: signal.pause()
P
echo '<title>Two</title><p>Second page</p>' >"$d/www/two.html"
python3 -m http.server -d "$d/www" --bind 127.0.0.1 8931 >/dev/null 2>&1 &
# Pressing the toolbar button needs a debugging pipe, which Chrome refuses on
# its default profile. This one uses the host manifest install just wrote.
case $browser in google-chrome*) p=google-chrome ;; brave*) p=BraveSoftware/Brave-Browser ;; *) p=chromium ;; esac
mkdir "$d/profile"; ln -s "$XDG_CONFIG_HOME/$p/NativeMessagingHosts" "$d/profile/NativeMessagingHosts"
python3 "$d/browser.py" "$(cat "$XDG_STATE_HOME/cinnamon/browser/id")" "$browser" --user-data-dir="$d/profile" --remote-debugging-pipe --enable-unsafe-extension-debugging --no-sandbox --ozone-platform=headless --ozone-override-screen-size=1600,1200 --window-size=1280,900 --no-first-run --no-default-browser-check http://127.0.0.1:8931/two.html >"$d/log" 2>&1 &
driver=$!
for _ in $(seq 60); do b tabs >/dev/null 2>&1 && break; sleep .5; done
has "$(b tabs)" 'no tabs'
kill -USR1 $driver; sleep 2
shared=$(b tabs); [[ $shared == *Two* ]] || tail -c 1500 "$d/log"; has "$shared" 'Two'; has "$(b read)" 'Second page'
kill -USR1 $driver; sleep 1
has "$(b tabs)" 'no tabs'; has "$(b -t "${shared%%[ :]*}" read 2>&1 || true)" 'no such driven tab'
has "$(b open http://127.0.0.1:8931/)" 'Shop'
has "$(b read)" 'Inner page'; b click Inner >/dev/null; has "$(b read)" 'pressed'
page=$(b read); has "$page" '# Order'; has "$page" 'text "Email"'; has "$page" '(filled)'
[[ $page != *hunter2* ]] && echo 'ok passwords stay out of read'
b type Email a@b.c >/dev/null; b type Size Large >/dev/null
has "$(b click Send)" 'dismissed it'
has "$(b read)" 'sent a@b.ctrue'; has "$(b read)" '= "Large"'
b click Deep >/dev/null; has "$(b read)" 'deep'
has "$(b click Nope 2>&1 || true)" 'disabled'
has "$(b click Missing 2>&1 || true)" 'nothing to use'
has "$(b open file:///etc/passwd 2>&1 || true)" 'only http'
has "$(b -t 99999 read 2>&1 || true)" 'no such driven tab'
b shot "$d/shot.png" >/dev/null; has "$(head -c 8 "$d/shot.png" | tr -d '\0')" PNG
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
# The node arms on a page too large to read whole: a goal finds its row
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
page=$(b read); [[ ${#page} -gt 10000 ]] && echo "ok control read is the whole page (${#page} bytes)"
has "$(b changes 2>&1 || true)" 'usage:'
page=$(CINNAMON_HARNESS=web_vector b read 'delete invoice 42 Acme')
has "$page" 'Invoice 42'; has "$page" 'Cookies'
[[ $page != *'Invoice 99'* && ${#page} -lt 7000 ]] && echo "ok goal read is narrow (${#page} bytes)"
has "$(CINNAMON_HARNESS=web_vector b read)" 'outline'
has "$(CINNAMON_HARNESS=web_vector b read 'quantum chromodynamics')" 'Nothing on the page matched'
number=$(printf '%s' "$page" | grep -o '\[[0-9]* button "Delete"\]' | head -1 | grep -o '[0-9]*')
CINNAMON_HARNESS=web_vector b read 'delete invoice 42 Acme' >/dev/null
b eval "document.querySelectorAll('tr')[41].remove();out.textContent='Invoice 42 was deleted.'" >/dev/null
changed=$(CINNAMON_HARNESS=web_vector b changes)
has "$changed" 'went away:'; [[ ${#changed} -lt 4000 ]] && echo "ok changes is a diff (${#changed} bytes)"
[[ -n $number ]] && echo "ok goal read numbers its controls ($number)"
"$cinnamon" browser uninstall
[[ -z $(ls "$d/chrome" "$d/chromium" | grep json || true) ]] && echo 'ok uninstall removes registration'
