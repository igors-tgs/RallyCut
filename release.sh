#!/bin/sh
# Publishes a new version on GitHub, and the app offers it to everyone who has RallyCut:
#   ./release.sh 0.3 "What changed"
# Commit your changes first. Needs `gh auth login` and the update key in this Mac's keychain.
set -e
cd "$(dirname "$0")"
[ $# -eq 2 ] || { sed -n '2,4p' "$0"; exit 1; }
NEW=$1; NOTES=$2; CONF=packaging/release.conf
echo "$NEW" | grep -Eq '^[0-9]+(\.[0-9]+)+$' || { echo "The version must look like 0.3" >&2; exit 1; }
. $CONF
[ -n "$REPO" ] || { echo "Set REPO in $CONF first." >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "Sign in first: gh auth login" >&2; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "Commit your changes first:" >&2; git status --short >&2; exit 1; }
! git rev-parse -q --verify "refs/tags/v$NEW" >/dev/null || { echo "Version $NEW already exists." >&2; exit 1; }

# The first release uses the numbers already in the file.
if [ "$NEW" != "$VERSION" ]; then
  sed -i '' -e "s/^VERSION=.*/VERSION=$NEW/" -e "s/^BUILD=.*/BUILD=$((BUILD + 1))/" $CONF
fi
./make_dmg.sh
packaging/make_appcast.sh "dist/RallyCut-$NEW.dmg" "https://github.com/$REPO/releases/download/v$NEW/"

printf 'Publish RallyCut %s to github.com/%s for everyone? [y/N] ' "$NEW" "$REPO"
read -r answer
[ "$answer" = y ] || { echo "Not published. The files are in dist/."; git checkout -q -- $CONF; exit 1; }
git diff --quiet -- $CONF || git commit -qm "Release $NEW" -- $CONF
git tag "v$NEW"
git push -q origin HEAD "v$NEW"
gh release create "v$NEW" "dist/RallyCut-$NEW.dmg" dist/appcast.xml --repo "$REPO" --title "RallyCut $NEW" --notes "$NOTES"
