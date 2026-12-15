#!/bin/bash
set -euo pipefail

ANDROID_HOME=/opt/android-sdk
SDK_PACKAGES=(
    "cmdline-tools;latest"
    "platform-tools"
    "build-tools;36.0.0"
    "platforms;android-37.2"
)

# --- JDKs ---
# 21 runs Gradle/AGP (as Android Studio's bundled JBR does); 17 is there for
# projects that pin jvmToolchain(17), which Gradle finds under /usr/lib/jvm.
apt-get update && apt-get install -y --no-install-recommends \
    openjdk-21-jdk-headless openjdk-17-jdk-headless unzip \
&& apt-get clean && rm -rf /var/lib/apt/lists/*
JDK21="/usr/lib/jvm/java-21-openjdk-$(dpkg --print-architecture)"
update-alternatives --set java "$JDK21/bin/java"
update-alternatives --set javac "$JDK21/bin/javac"

# --- Android SDK ---
# Bootstrap from whatever cmdline-tools zip the repository index currently names,
# then let sdkmanager install the real packages, cmdline-tools;latest included.
repo=https://dl.google.com/android/repository
zip=$(curl -fsSL "$repo/repository2-3.xml" | grep -o 'commandlinetools-linux-[0-9]*_latest\.zip' | head -1)
curl -fsSL "$repo/$zip" -o /tmp/cmdline-tools.zip
unzip -q /tmp/cmdline-tools.zip -d /tmp/cmdline-bootstrap
sdkmanager=/tmp/cmdline-bootstrap/cmdline-tools/bin/sdkmanager

mkdir -p "$ANDROID_HOME"
(yes || true) | "$sdkmanager" --sdk_root="$ANDROID_HOME" --licenses > /dev/null
"$sdkmanager" --sdk_root="$ANDROID_HOME" "${SDK_PACKAGES[@]}"
rm -rf /tmp/cmdline-tools.zip /tmp/cmdline-bootstrap

# claude-owned so sdkmanager and AGP's on-demand downloads work without root.
chown -R claude:claude "$ANDROID_HOME"

# Wrappers, not symlinks: sdkmanager locates the SDK from its own path.
ln -sf "$ANDROID_HOME/platform-tools/adb" /usr/local/bin/adb
for tool in android sdkmanager avdmanager apkanalyzer; do
    printf '#!/bin/sh\nexec %s/cmdline-tools/latest/bin/%s "$@"\n' "$ANDROID_HOME" "$tool" > "/usr/local/bin/$tool"
    chmod 755 "/usr/local/bin/$tool"
done

# setup-user.sh stages the android CLI's agent skill here.
install -d -o claude -g claude /opt/claude-skills/android-cli

# Container env never reaches SSH sessions; pam_env reads this file for them.
cat >> /etc/environment << EOF
ANDROID_HOME="$ANDROID_HOME"
GRADLE_RO_DEP_CACHE="/opt/gradle-ro-cache"
EOF

# --- Kotlin language server (JetBrains kotlin-lsp; bundles its own JBR) ---
case "$(uname -m)" in
    x86_64) suffix='' ;;
    aarch64) suffix='-aarch64' ;;
esac
url=$(curl -fsSL https://api.github.com/repos/Kotlin/kotlin-lsp/releases/latest \
    | grep -o "https://download\.jetbrains\.com/[^)\" ]*/kotlin-server-[0-9.]*${suffix}\.tar\.gz" | head -1)
mkdir -p /opt/kotlin-lsp
curl -fsSL "$url" | tar xz -C /opt/kotlin-lsp --strip-components=1
cat > /usr/local/bin/kotlin-lsp << 'SCRIPT'
#!/bin/sh
exec /opt/kotlin-lsp/bin/intellij-server "$@"
SCRIPT
chmod 755 /usr/local/bin/kotlin-lsp

# Staged here and seeded into ~/.claude/skills by the entrypoint, like the php env.
install -D -m 644 /tmp/env/claude-lsp-plugin.json \
    /opt/claude-skills/kotlin-lsp/.claude-plugin/plugin.json
