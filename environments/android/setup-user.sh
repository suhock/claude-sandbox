#!/bin/bash
set -euo pipefail

# `android init` downloads the CLI bundle into ~/.android (seeded into the home
# volume) and writes its Claude Code skill to ~/.claude/skills, which the runtime
# bind mount shadows, so stage the skill for the entrypoint to seed instead.
ANDROID_HOME=/opt/android-sdk android --no-metrics init
cp -r ~/.claude/skills/android-cli/. /opt/claude-skills/android-cli/
rm -rf ~/.claude/skills/android-cli
