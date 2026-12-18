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
# The version may also exist on GitHub only (released from another Mac).
# (git says 0 for "it is there", 2 for "it is not"; anything else means GitHub could not be asked.)
FOUND=0; git ls-remote --exit-code --tags origin "refs/tags/v$NEW" >/dev/null 2>&1 || FOUND=$?
case $FOUND in
  0) echo "Version $NEW already exists on GitHub." >&2; exit 1 ;;
  2) ;;
  *) echo "Stopped: GitHub could not be reached to check the version (is this Mac online, and is there an \"origin\" remote?)." >&2; exit 1 ;;
esac
# A release is made from main: what is published is what is on GitHub's main afterwards.
BRANCH=$(git branch --show-current)
[ "$BRANCH" = main ] || { echo "Stopped: switch to the main branch first (this is ${BRANCH:-not on any branch})." >&2; exit 1; }
# The commit is pushed to "origin" and the release is made in REPO: they have to be the same place.
# (The address pushes go to, without "https://github.com/" or "git@github.com:" in front and
# without ".git" or "/" at the end, has to be exactly REPO.)
ORIGIN=$(git remote get-url --push origin 2>/dev/null | sed -e 's#^https://github\.com/##' -e 's#^ssh://git@github\.com/##' -e 's#^git@github\.com:##' -e 's#/$##' -e 's#\.git$##')
[ "$ORIGIN" = "$REPO" ] || { echo "Stopped: the \"origin\" remote is not github.com/$REPO (REPO in $CONF)." >&2; exit 1; }
# Nothing on GitHub's main that is not here: otherwise the push at the end would be refused,
# after the version was already committed.
git fetch -q origin main
git merge-base --is-ancestor FETCH_HEAD HEAD || { echo "Stopped: GitHub's main has changes this Mac does not have. Run: git pull" >&2; exit 1; }

# The first release uses the numbers already in the file.
# If anything below stops before the release is committed, the numbers go back to what they were.
BUMPED=
trap '[ -z "$BUMPED" ] || git checkout -q -- "$CONF"' EXIT
if [ "$NEW" != "$VERSION" ]; then
  sed -i '' -e "s/^VERSION=.*/VERSION=$NEW/" -e "s/^BUILD=.*/BUILD=$((BUILD + 1))/" $CONF
  BUMPED=1
fi
./make_dmg.sh
packaging/make_appcast.sh "dist/RallyCut-$NEW.dmg" "https://github.com/$REPO/releases/download/v$NEW/"

printf 'Publish RallyCut %s to github.com/%s for everyone? [y/N] ' "$NEW" "$REPO"
read -r answer || answer=
[ "$answer" = y ] || { echo "Not published. The files are in dist/."; exit 1; }
git diff --quiet -- $CONF || git commit -qm "Release $NEW" -- $CONF
BUMPED=
# The commit goes up first, and GitHub makes the tag together with the release. If the upload
# fails there is no tag yet, so the same command can be run again: a half-made release that an
# earlier try left on GitHub (a draft, never published) is cleared away first.
git push -q origin main
# Only a draft is ever cleared away. A published release of this version stays, and stops this one.
DRAFT=$(gh release view "v$NEW" --repo "$REPO" --json isDraft --jq .isDraft 2>&1) || {
  # "Not found" is the usual answer: there is no release of this version yet. Anything else stops.
  case "$DRAFT" in *"not found"*) DRAFT= ;; *) echo "Stopped: GitHub could not be asked about the release: $DRAFT" >&2; exit 1 ;; esac
}
if [ "$DRAFT" = true ]; then
  gh release delete "v$NEW" --repo "$REPO" --yes >/dev/null || { echo "Stopped: the unfinished release v$NEW on GitHub could not be cleared. Delete it there, then run this again." >&2; exit 1; }
fi
gh release create "v$NEW" "dist/RallyCut-$NEW.dmg" dist/appcast.xml --repo "$REPO" --target "$(git rev-parse HEAD)" --title "RallyCut $NEW" --notes "$NOTES"
# The release is out. Getting its tag onto this Mac is a nicety, not a reason to say it failed.
git fetch -q origin tag "v$NEW" || echo "Published. The tag could not be fetched just now; run: git fetch origin tag v$NEW"
