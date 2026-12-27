#!/usr/bin/env bash
# Setup check, no agents: how does Starknet's faucet API for scripts and agents work? Reads only.
OUT="$1"; unset PILOT_DEPLOYER_KEY; cd /tmp; U=https://faucet.starknet.io
curl -sSL -m 20 $U/ -o i.html; grep -oE 'href="[^"]+"' i.html | sort -u | grep -v _next
for p in $(grep -oE 'href="/[^"]*"' i.html | sed 's/href="//;s/"//' | sort -u | grep -vE '_next|\.(ico|png|svg|css)|^/$|#'); do echo "=== $p"; curl -sSL -m 20 "$U$p" -o p.html -w '%{http_code}\n'; python3 - <<'P'
import re,html
s=open('/tmp/p.html',errors='replace').read(); s=re.sub(r'<script.*?</script>|<style.*?</style>|<svg.*?</svg>','',s,flags=re.S); print(re.sub(r'\s*\n\s*','\n',html.unescape(re.sub(r'<[^>]+>','\n',s)))[:9000])
P
done
