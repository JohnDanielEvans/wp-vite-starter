#!/bin/bash

# Update WordPress core and plugins in the local clone, and report exactly what
# moved.
#
# Usage: npm run site:update            # show what is available, change nothing
#        npm run site:update -- --apply # take a backup, update, print the diff
#
# The point is to do the update somewhere it cannot hurt anyone. `site:import`
# brings a live site in at its real versions; this moves it forward in a
# container you can throw away, and tells you which versions changed so a
# regression has a short list of suspects rather than "we updated everything".
#
# It deliberately does not deploy. Updating plugins here changes this database,
# not the live one — the live site still needs its own update, and this is the
# rehearsal.

set -uo pipefail

APPLY=0
for arg in "$@"; do
    case "$arg" in
        --apply) APPLY=1 ;;
        -h|--help) sed -n '3,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "✖ Unknown option: $arg"; exit 1 ;;
    esac
done

# The `--` matters: without it wp-env parses flags meant for wp-cli and
# swallows any it recognises. `--version` is the one that bites — it turns
# `plugin install --version=1.6.2` into an install of whatever is current,
# silently.
wp() { npx --no-install wp-env run cli -- wp "$@" 2>/dev/null | tr -d '\r'; }
wp_quiet() { npx --no-install wp-env run cli -- wp "$@" > /dev/null 2>&1; }

if ! wp_quiet core is-installed --skip-plugins --skip-themes; then
    echo "✖ WordPress is not running. Start it with 'npm start' first."
    exit 1
fi

snapshot() {
    # One line per item so a plain diff is readable; core first.
    echo "core	$(wp core version | head -1)	-"
    wp plugin list --fields=name,version,status --format=csv 2>/dev/null \
        | tail -n +2 \
        | awk -F, '{print $1"\t"$2"\t"$3}'
}

BEFORE=$(snapshot)

echo "▸ Available updates"
echo ""
# Highest offered version, not the first row. check-update lists the minor
# update first (7.1.5) while `wp core update` installs the latest (7.2), so
# taking head -1 previews a version it then does not install.
# Keep only things shaped like a version: with nothing to update wp-cli prints
# "Success: WordPress is at the latest version." on stdout, which would
# otherwise be read as the version to upgrade to.
CORE_UPDATE=$(wp core check-update --field=version 2>/dev/null | grep -E '^[0-9]+\.[0-9]' | sort -V | tail -1)
if [ -n "$CORE_UPDATE" ]; then
    echo "  core                 $(wp core version | head -1) → $CORE_UPDATE"
else
    echo "  core                 $(wp core version | head -1) (current)"
fi

PLUGIN_UPDATES=$(wp plugin list --update=available --fields=name,version,update_version --format=csv 2>/dev/null | tail -n +2)
if [ -n "$PLUGIN_UPDATES" ]; then
    # %-20s plus an explicit space: a name longer than the field runs straight
    # into the version otherwise, which is how "classic-editor1.6.2" happens.
    printf '%s\n' "$PLUGIN_UPDATES" | awk -F, '{printf "  %-20s %s → %s\n", $1, $2, $3}'
else
    echo "  plugins              all current"
fi

if [ "$APPLY" -eq 0 ]; then
    echo ""
    if [ -z "$CORE_UPDATE" ] && [ -z "$PLUGIN_UPDATES" ]; then
        echo "Nothing to update."
    else
        echo "Nothing changed. Re-run with --apply to take a backup and update:"
        echo "  npm run site:update -- --apply"
    fi
    exit 0
fi

# ------------------------------------------------------------------ backup
# Core and plugin updates run database migrations. Re-importing the original
# dump is the real undo, but a backup taken right here is the quick one, and
# it costs seconds.
mkdir -p sql
STAMP=$(date +%Y%m%d-%H%M%S)
BACKUP="sql/pre-update-$STAMP.sql"
echo ""
echo "▸ Backing up the database to $BACKUP.gz..."
if wp_quiet db export "$BACKUP"; then
    gzip -f "$BACKUP"
    echo "  Restore with: npm run site:import -- $BACKUP.gz"
else
    echo "✖ Backup failed — refusing to update without one."
    exit 1
fi

# ------------------------------------------------------------------ update
echo ""
echo "▸ Updating..."
wp plugin update --all 2>&1 | grep -viE "^(success|warning): $" | sed 's/^/  /' || true

if [ -n "$CORE_UPDATE" ]; then
    wp core update 2>&1 | sed 's/^/  /' || true
    # Schema migrations are a separate step from swapping the files, and
    # skipping it leaves the admin showing a "database update required" notice.
    wp_quiet core update-db || true
fi

wp_quiet rewrite flush --hard || true

AFTER=$(snapshot)

# -------------------------------------------------------------------- diff
echo ""
BEFORE="$BEFORE" AFTER="$AFTER" node -e '
const parse = (s) =>
  Object.fromEntries(
    (s || "")
      .split("\n")
      .filter(Boolean)
      .map((line) => {
        const [name, version, status] = line.split("\t");
        return [name, { version, status }];
      }),
  );

const before = parse(process.env.BEFORE);
const after = parse(process.env.AFTER);

const changed = [];
for (const [name, a] of Object.entries(after)) {
  const b = before[name];
  if (!b) changed.push([name, "(new)", a.version]);
  else if (b.version !== a.version) changed.push([name, b.version, a.version]);
}
for (const name of Object.keys(before)) {
  if (!after[name]) changed.push([name, before[name].version, "(removed)"]);
}

if (!changed.length) {
  console.log("Nothing changed.");
  process.exit(0);
}

const w = Math.max(...changed.map(([n]) => n.length), 4);
console.log("Changed:\n");
for (const [name, from, to] of changed) {
  console.log(`  ${name.padEnd(w)}  ${from} → ${to}`);
}
console.log(`\n${changed.length} item(s) updated.`);
'

cat <<'EOF'

Next:
  - Click through the site and check anything those plugins touch.
  - npm run lint:check && npm run build:prod, if a plugin ships front-end assets.
  - This updated the LOCAL database only. The live site still needs updating;
    this was the rehearsal.
  - To undo: re-import the backup printed above.
EOF
