#!/usr/bin/env bash
# Installs pinned tools, then makes a user called agent who can reach proxy.py and nothing else.
set -euo pipefail
mkdir -p "$1"
npm install -g @anthropic-ai/claude-code@2.1.354 >/dev/null
cd "$(mktemp -d)"
curl -sSfL -o f.tgz https://github.com/foundry-rs/foundry/releases/download/v1.5.1/foundry_v1.5.1_linux_amd64.tar.gz
curl -sSfL -o solc https://github.com/ethereum/solidity/releases/download/v0.8.28/solc-static-linux
echo "73640b01bd9ed29fdb4965085099371f8cf0dbbec3e2086cf54564efc4dcfe88  f.tgz
9a0fb7e0db2c0641dbae1c5cc645dc686820c83af516226abb1c0a2f76636f25  solc" | sha256sum -c -
tar xzf f.tgz; sudo mkdir -p /opt/gg; sudo cp forge cast anvil chisel solc /opt/gg/; sudo chmod -R a+rX,a+x /opt/gg
sudo cp -rL "$(npm root -g)/@anthropic-ai/claude-code" /opt/gg/claude-code; sudo chmod -R a+rX /opt/gg
BIN=/opt/gg/claude-code/$(node -p "require('/opt/gg/claude-code/package.json').bin.claude"); sudo ln -sf "$BIN" /opt/gg/claude
sudo useradd -m -s /bin/bash agent
sudo chmod 750 "$HOME" /home/agent; sudo chmod 700 "$HOME"
if sudo -u agent sudo -n true 2>/dev/null; then echo "agent has sudo"; exit 1; fi
# nothing out except this machine's own ports, where proxy.py waits; no DNS; both IP versions
for t in iptables ip6tables; do
  sudo $t -I OUTPUT 1 -m owner --uid-owner agent -j REJECT
  sudo $t -I OUTPUT 1 -m owner --uid-owner agent -o lo -j ACCEPT
  sudo $t -I OUTPUT 1 -m owner --uid-owner agent -p udp --dport 53 -j REJECT
  sudo $t -I OUTPUT 1 -m owner --uid-owner agent -p tcp --dport 53 -j REJECT
done
command -v setfacl >/dev/null || sudo apt-get install -y -qq acl >/dev/null
for f in /run/systemd/resolve /run/dbus/system_bus_socket /run/docker.sock; do [ -e $f ] && sudo setfacl -m u:agent:--- $f; done
/opt/gg/claude --version; /opt/gg/forge --version | head -1
