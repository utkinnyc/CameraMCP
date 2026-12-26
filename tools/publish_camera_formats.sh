#!/bin/bash
# Publish camera-formats/ to your own CAMERA_FORMATS_REPO (owner/repo).
#
# Copies the folder into a clone of the public repo and commits there, so nothing from this
# private repo (history, commit messages, other files) is published. The dump code is copied
# from the app, so the published tools/CameraFormatDump.swift is the one the app runs.
#   tools/publish_camera_formats.sh            # commit + push what changed
#   tools/publish_camera_formats.sh --dry-run  # show what would change
set -euo pipefail
REPO="${CAMERA_FORMATS_REPO:?Set CAMERA_FORMATS_REPO to owner/repo}"
if [[ ! "$REPO" =~ ^[[:alnum:]-]+/[[:alnum:]_][[:alnum:]_.-]*$ ]]; then
  echo "Expected CAMERA_FORMATS_REPO=owner/repository" >&2
  exit 1
fi
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$HERE/camera-formats"
WORK="${CAMERA_FORMATS_CLONE:-$HOME/Developer/$REPO}"

cp "$HERE/ios/FlowLab/Camera/CameraFormatDump.swift" "$SRC/tools/CameraFormatDump.swift"
python3 "$HERE/tools/camera_dump.py" --index-only >/dev/null

if [ ! -d "$WORK/.git" ]; then
  gh repo clone "$REPO" "$WORK"
fi
origin=$(git -C "$WORK" remote get-url --push --all origin)
case "${origin%.git}" in
  "https://github.com/$REPO"|"git@github.com:$REPO"|"ssh://git@github.com/$REPO") ;;
  *) echo "Refusing to publish to a checkout with a different origin." >&2; exit 1 ;;
esac
if [ -n "$(git -C "$WORK" status --porcelain)" ]; then
  echo "The publication checkout has local changes. Use a clean clone." >&2
  exit 1
fi
sync_flags=(-rt --delete)
if [ "${1:-}" = "--dry-run" ]; then
  sync_flags+=(--dry-run --itemize-changes)
else
  git -C "$WORK" pull -q --ff-only origin
fi
# A local recording, .env or signing file must never accompany a format dump.
rsync "${sync_flags[@]}" --include='/INDEX.md' --include='/README.md' --include='/LICENSE' \
  --include='/tools/' --include='/tools/CameraFormatDump.swift' \
  --include='/data/' --include='/data/iPhone*/' --include='/data/iPhone*/ios-*.json' \
  --exclude='*' "$SRC/" "$WORK/"

if [ "${1:-}" = "--dry-run" ]; then exit 0; fi

cd "$WORK"
git add -A
if git diff --cached --quiet; then echo "Nothing new to publish."; exit 0; fi
files=$(git diff --cached --name-only -- data | sed 's#data/##; s#\.json##; s#/# #' | paste -sd ',' - | sed 's/,/, /g')
msg="Camera format dumps: ${files:-index and tools}"
git diff --cached --stat
git commit -q -m "$msg"
git push -q origin HEAD
echo "Published: $msg → https://github.com/$REPO"
