#!/bin/zsh
# check-dead-sign-in.sh [picture.png]: FrequencyTest only. A page sends the tab on to a sign-in return
# address on this Mac where nothing listens (port 49877). The card must say the sign-in ended, never blame
# the page it came from. Run scripts/install-test.sh first.
ROOT=${0:A:h:h}
PIC=${1:-$ROOT/build/dead-sign-in.png}
PORT=8971
python3 -c "
from http.server import *
class H(BaseHTTPRequestHandler):
    def do_GET(s):
        s.send_response(302)
        s.send_header('Location', 'http://127.0.0.1:49877/' + ('' if 'plain' in s.path else 'oauth2callback?state=test&code=TEST-CODE'))
        s.end_headers()
    def log_message(*a): pass
HTTPServer(('127.0.0.1', $PORT), H).serve_forever()" & S=$!
trap "kill $S 2>/dev/null" EXIT
sleep 1
$ROOT/scripts/run-check.sh "--check-link-open 40 --dead-sign-in http://127.0.0.1:$PORT/start $PIC" "check link-open" 45 "browser: "
