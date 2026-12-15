#!/bin/bash
set -euo pipefail

# Install every supported PHP version side by side from Ondřej Surý's
# packages.sury.org, which now carries Ubuntu suites (the ondrej/php PPA is
# frozen). Prebuilt .debs, so nothing compiles here. 7.4 and 8.0 are EOL
# upstream but the repo still ships them for noble.
VERSIONS="7.4 8.0 8.1 8.2 8.3 8.4 8.5 8.6"

# Per-version extensions, installed as php$v-$e. pcntl is compiled into the CLI
# SAPI by default, so it has no package. Several packages bundle multiple
# extensions:
#   xml     -> dom, simplexml, xml, xmlreader, xmlwriter  (all hard-required by
#              PHPUnit, and by most frameworks — the reason this list grew)
#   mysql   -> mysqli + pdo_mysql
#   pgsql   -> pgsql + pdo_pgsql
#   sqlite3 -> sqlite3 + pdo_sqlite
# Common built-ins (pdo, phar, tokenizer, fileinfo, ctype, iconv, ...) ship in
# php$v-common, which php$v-cli pulls in as a dependency. opcache is deliberately
# omitted: there is no php8.5-opcache package (it moved into the base package in
# 8.5) and it is a perf feature, not a hard dependency of anything here.
# xdebug + pcov are the debugger and coverage drivers. xdebug is forced off
# after install (it otherwise taxes every run — see the xdebug.mode block below);
# pcov stays loaded and drives PHPUnit line coverage cheaply.
EXTENSIONS="cli apcu bcmath curl gd gmp imagick intl mbstring mysql pcov pgsql readline redis soap sqlite3 tidy xdebug xml zip"

# --- packages.sury.org (per https://packages.sury.org/php/README.txt) ---
apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl unzip

. /etc/os-release
curl -fsSLo /tmp/debsuryorg-archive-keyring.deb https://packages.sury.org/debsuryorg-archive-keyring.deb
dpkg -i /tmp/debsuryorg-archive-keyring.deb
rm -f /tmp/debsuryorg-archive-keyring.deb
cat > /etc/apt/sources.list.d/php.sources << EOF
Types: deb
URIs: https://packages.sury.org/php/
Suites: $VERSION_CODENAME
Components: main
Signed-By: /usr/share/keyrings/debsuryorg-archive-keyring.gpg
EOF

# --- Install all versions + extensions ---
packages=""
for v in $VERSIONS; do
    for e in $EXTENSIONS; do
        packages="$packages php$v-$e"
    done
done

apt-get update && apt-get install -y --no-install-recommends $packages \
&& apt-get clean && rm -rf /var/lib/apt/lists/*

# The highest version wins the `php` alternative by default. Pin it explicitly
# so the default doesn't drift when the version list changes.
update-alternatives --set php /usr/bin/php8.5

# --- Xdebug: installed but dormant by default ---
# The Surý package enables xdebug.mode=develop, which slows every PHP run and
# rewrites var_dump/error output. Force it off so normal runs stay fast; it is
# opt-in per command via the XDEBUG_MODE env var, which overrides this ini:
#   XDEBUG_MODE=debug    php script.php                    # step debugging
#   XDEBUG_MODE=develop  php script.php                    # richer errors/dumps
#   XDEBUG_MODE=coverage vendor/bin/phpunit --coverage-text
# PHPUnit/Pest line coverage needs none of this — pcov is always loaded.
for v in $VERSIONS; do
    echo 'xdebug.mode=off' > "/etc/php/$v/cli/conf.d/99-xdebug-off.ini"
done

# --- use-php: switch the default `php` for the current user, no root needed ---
# Overrides via a symlink in ~/.local/bin (already first on PATH). Composer and
# anything else that calls `php` follow the selection.
cat > /usr/local/bin/use-php << 'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "$HOME/.local/bin"
if [ -z "${1:-}" ]; then
    rm -f "$HOME/.local/bin/php"
    hash -r 2>/dev/null || true
    echo "php -> $(command -v php) ($(php -v | head -1))"
    exit 0
fi
bin="/usr/bin/php$1"
if [ ! -x "$bin" ]; then
    echo "PHP $1 is not installed. Available:" >&2
    ls /usr/bin/php[0-9]* 2>/dev/null | sed 's|/usr/bin/|  |' >&2
    exit 1
fi
ln -sf "$bin" "$HOME/.local/bin/php"
hash -r 2>/dev/null || true
echo "php -> $bin ($("$bin" -v | head -1))"
SCRIPT
chmod 755 /usr/local/bin/use-php

# --- Composer (uses whichever PHP is selected via `php` on PATH) ---
# Wrapped like phpactor/phpstan below so the cache settings reach every
# invocation: Claude Code's shells are neither login nor interactive, so an rc
# file would not be read. The host cache is bind-mounted read-only, and composer
# reads a cache it cannot write only with cache-read-only set.
curl -sS https://getcomposer.org/installer | php -- --install-dir=/usr/local/lib --filename=composer.phar
cat > /usr/local/bin/composer << 'SCRIPT'
#!/bin/sh
export COMPOSER_CACHE_DIR="${COMPOSER_CACHE_DIR:-/opt/composer-cache}"
export COMPOSER_CACHE_READ_ONLY="${COMPOSER_CACHE_READ_ONLY:-1}"
exec php /usr/local/lib/composer.phar "$@"
SCRIPT
chmod 755 /usr/local/bin/composer

# --- Phpactor (language server) + PHPStan (diagnostics) ---
# Both are PHP programs. Unlike the user's own code, the tooling must NOT follow
# the `use-php` selection: Phpactor needs PHP 8.2+ to even run, so `use-php 7.4`
# would break it. Pin both to a fixed modern interpreter via wrappers. The PHP
# version that PHPStan *analyses for* is a separate concern, set per project in
# phpstan.neon (parameters.phpVersion) — not tied to the interpreter here.
# Keep this in sync with the `update-alternatives --set php` default above.
TOOLING_PHP=/usr/bin/php8.5

curl -fsSL https://github.com/phpactor/phpactor/releases/latest/download/phpactor.phar \
    -o /usr/local/lib/phpactor.phar
curl -fsSL https://github.com/phpstan/phpstan/releases/latest/download/phpstan.phar \
    -o /usr/local/lib/phpstan.phar

for tool in phpactor phpstan; do
    cat > "/usr/local/bin/$tool" << SCRIPT
#!/bin/sh
exec $TOOLING_PHP /usr/local/lib/$tool.phar "\$@"
SCRIPT
    chmod 755 "/usr/local/bin/$tool"
done

# --- Register phpactor with Claude Code's built-in LSP tool ---
# Claude Code's LSP tool stays dormant until a plugin declares a language
# server. Ship a "skills-directory" plugin: auto-discovered, no marketplace /
# install / GitHub required. It can't live in ~/.claude/skills in the image
# because that path is a bind-mounted volume at runtime; stage it here and let
# the shared entrypoint seed it into ~/.claude/skills on container start.
install -D -m 644 /tmp/env/claude-lsp-plugin.json \
    /opt/claude-skills/php-lsp/.claude-plugin/plugin.json
