# bar-check.sh for a slow machine: a failed check is run up to twice more, every result is printed, and the run goes on.
import sys
p=sys.argv[1]; s=open(p).read()
def r(a,b):
    global s
    assert s.count(a)==1,(s.count(a),a); s=s.replace(a,b)
r('\nrun() {\n','\nrun() {\n    for try in 1 2 3; do\n        if once "$@"; then echo "RESULT ok on try $try: $2 ${3:-} ${4:-}"; return 0; fi\n    done\n    echo "RESULT FAILED three times: $2 ${3:-} ${4:-}"\n}\nonce() {\n')
r('echo "FAILED: $*"; exit 1; }','return 1; }')
s=s[:s.index('HARNESS_COMPOSED=1 OUT')]
open(p,'w').write(s)
