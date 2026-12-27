#!/usr/bin/env bash
# Builds the clean virtual computer, once, as root. Pinned tools, then a user called agent that can use the internet and nothing else.
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
KIT="$(cd "$(dirname "$0")" && pwd)"
apt-get update -q; apt-get install -yq --no-install-recommends curl ca-certificates git jq unzip xz-utils python3 python3-pip python3-venv build-essential iptables iproute2 procps sudo
A=$(uname -m); case $A in aarch64) N=arm64; F=arm64;; x86_64) N=x64; F=amd64;; esac
mkdir -p /opt/kit/bin /opt/kit/node /opt/kit/starknet /opt/kit/test
NODE=v22.21.1
curl -fsSL --retry 3 "https://nodejs.org/dist/$NODE/node-$NODE-linux-$N.tar.xz" | tar xJ -C /opt/kit/node --strip-components=1
export PATH=/opt/kit/bin:/opt/kit/node/bin:$PATH
FV=$(curl -fsSL --retry 3 https://api.github.com/repos/foundry-rs/foundry/releases/latest | jq -r .tag_name)
curl -fsSL --retry 3 "https://github.com/foundry-rs/foundry/releases/download/$FV/foundry_${FV}_linux_$F.tar.gz" | tar xz -C /opt/kit/bin
npm install -g @anthropic-ai/claude-code@2.1.354 >/dev/null
(cd /opt/kit/starknet && npm init -y >/dev/null && npm install starknet@11.14.2 --no-audit --no-fund >/dev/null)
cp "$KIT"/starknet.mjs /opt/kit/starknet/; cp "$KIT"/{run.py,proxy.py,l2s.json,prompt.txt} /opt/kit/test/
chmod -R a+rX /opt/kit; chmod 700 /opt/kit/test /opt/kit/starknet
useradd -m -s /bin/bash agent
for h in /home/*; do [ "$h" = /home/agent ] || chmod 700 "$h"; done
# The agent can reach the public internet and the local stand-in for the Claude API. Everything private is refused: this Mac, the home network, other machines.
cat > /usr/local/sbin/walls.sh <<'W'
#!/bin/bash
set -e
sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1
iptables -N AGENT 2>/dev/null || iptables -F AGENT
iptables -C OUTPUT -m owner --uid-owner agent -j AGENT 2>/dev/null || iptables -I OUTPUT 1 -m owner --uid-owner agent -j AGENT
iptables -A AGENT -o lo -j RETURN
for n in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4; do iptables -A AGENT -d $n -j REJECT; done
ip6tables -C OUTPUT -m owner --uid-owner agent ! -o lo -j REJECT 2>/dev/null || ip6tables -I OUTPUT 1 -m owner --uid-owner agent ! -o lo -j REJECT
W
chmod 755 /usr/local/sbin/walls.sh
cat > /etc/systemd/system/walls.service <<'W'
[Unit]
Before=network-online.target
After=network-pre.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/walls.sh
[Install]
WantedBy=multi-user.target
W
systemctl daemon-reload; systemctl enable --now walls.service
sudo -u agent sudo -n true 2>/dev/null && { echo "agent has sudo"; exit 1; }
/opt/kit/bin/cast --version | head -1; node --version; claude --version; echo "$FV" > /opt/kit/foundry-version; echo setup finished
