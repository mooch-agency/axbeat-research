#!/usr/bin/env bash
# Free: fetch an L2's docs, where its robots.txt allows, so a person can look for answers. No agent.
UA="axbeat-docs-check/1"; cd "$1"; shift
for h in "$@"; do mkdir -p "$h"; cd "$h"
  curl -sLm 30 -A "$UA" "https://$h/robots.txt" -o robots.txt
  python3 - "$h" <<'P' || { echo "$h: robots.txt says no"; cd ..; continue; }
import sys,urllib.robotparser as r
p=r.RobotFileParser(); p.parse(open("robots.txt",errors="replace").read().splitlines()); sys.exit(0 if p.can_fetch("axbeat-docs-check",f"https://{sys.argv[1]}/llms-full.txt") else 1)
P
  for f in llms.txt llms-full.txt; do curl -sLm 120 -A "$UA" -w "$h/$f %{http_code} %{size_download}\n" "https://$h/$f" -o $f; done
  cd ..; done
