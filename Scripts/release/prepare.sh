#!/usr/bin/env bash
# Prepare a release in a Release Ticket: raise MARKETING_VERSION, add 1 to BUILD_NUMBER and
# raise the version in VERSION_SWIFT_FILE. The release notes docs/releases/v<version>.md must
# be written first. It uses no git and no network; commit the result in the Ticket, and the
# Deploy (Scripts/release_next.sh) publishes it once it is on main.
#   Scripts/release/prepare.sh          the next patch version
#   Scripts/release/prepare.sh X.Y.Z    this version; it must be greater than the current one
# When it refuses, it changes no file.
source "$(dirname "$0")/common.sh"
read_version

[[ $# -le 1 ]] || die "Usage: Scripts/release/prepare.sh [X.Y.Z]"
if [[ $# -eq 1 ]]; then
  VERSION=$1
  [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "The version $VERSION is not X.Y.Z."
  version_gt "$VERSION" "$MARKETING_VERSION" \
    || die "The version $VERSION must be greater than the current $MARKETING_VERSION."
else
  IFS=. read -r MAJOR MINOR PATCH <<<"$MARKETING_VERSION"
  VERSION="$MAJOR.$MINOR.$((PATCH + 1))"
fi
BUILD=$((BUILD_NUMBER + 1))
NEXT_NOTES="docs/releases/v$VERSION.md"
[[ -f "$NEXT_NOTES" ]] || die "Write the release notes $NEXT_NOTES first."
grep -q '[^[:space:]]' "$NEXT_NOTES" || die "The release notes $NEXT_NOTES are empty."
if [[ -n "$VERSION_SWIFT_FILE" ]]; then
  grep -qF "${VERSION_SWIFT_PREFIX}${MARKETING_VERSION}\"" "$VERSION_SWIFT_FILE" \
    || die "$VERSION_SWIFT_FILE does not hold version $MARKETING_VERSION of version.env."
fi

# Write the new files aside, check them, and only then replace the originals.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/release-prepare.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
sed -E "s/^MARKETING_VERSION=.*/MARKETING_VERSION=${VERSION}/; s/^BUILD_NUMBER=.*/BUILD_NUMBER=${BUILD}/" version.env > "$WORK/version.env"
grep -qx "MARKETING_VERSION=$VERSION" "$WORK/version.env" && grep -qx "BUILD_NUMBER=$BUILD" "$WORK/version.env" \
  || die "Could not raise the version in version.env."
if [[ -n "$VERSION_SWIFT_FILE" ]]; then
  RELEASE_PREFIX="$VERSION_SWIFT_PREFIX" RELEASE_VERSION="$VERSION" \
    perl -pe 's/\Q$ENV{RELEASE_PREFIX}\E[0-9]+\.[0-9]+\.[0-9]+"/$ENV{RELEASE_PREFIX}$ENV{RELEASE_VERSION}"/' \
    "$VERSION_SWIFT_FILE" > "$WORK/version.swift"
  grep -qF "${VERSION_SWIFT_PREFIX}${VERSION}\"" "$WORK/version.swift" || die "Could not raise the version in $VERSION_SWIFT_FILE."
  cat "$WORK/version.swift" > "$VERSION_SWIFT_FILE"
fi
cat "$WORK/version.env" > version.env

read_version
[[ "$MARKETING_VERSION" == "$VERSION" && "$BUILD_NUMBER" == "$BUILD" ]] || die "Could not raise the version in version.env."
echo "PREPARED: $APP_NAME $VERSION (build $BUILD)"
echo "VERSION=$VERSION"
echo "BUILD_NUMBER=$BUILD"
