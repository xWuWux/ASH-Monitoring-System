#!/usr/bin/env bash
set -euo pipefail
pip install requests 'flask>=3'
npm install @scope/pkg left-pad
go get github.com/Example/Mod@v1.2.3
cargo add serde
ansible-galaxy collection install community.general
apt-get install -y jq inotify-tools
