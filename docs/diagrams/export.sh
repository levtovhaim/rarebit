#!/usr/bin/env bash
# Exports every page of rarebit-platform.drawio, the one editable source, the same way each time:
# an SVG per page on a white background, and a 1920x1080 PNG of the end-to-end page for slides.
#
# Needs draw.io desktop (its CLI) and Node (pinned in .mise.toml). Run it from anywhere:
#   bash docs/diagrams/export.sh
# DRAWIO=/path/to/draw.io overrides where draw.io is looked for. Run it after every edit of the .drawio
# file, and commit the exports with it.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
src="$here/rarebit-platform.drawio"

# Page number (1-based, in the file's order) → its name in the file → the export's name.
pages=(
  "1|Runtime|runtime"
  "2|Delivery|delivery"
  "3|CI runners|ci-runners"
  "4|Many agents|agents"
  "5|CI, runners and agents end to end|ci-end-to-end"
)
slide=5 # also exported as a PNG

die() { echo "export.sh: $*" >&2; exit 1; }

find_drawio() {
  if [ -n "${DRAWIO:-}" ]; then echo "$DRAWIO"; return; fi
  local c
  for c in \
    "${LOCALAPPDATA:+$(cygpath -u "$LOCALAPPDATA" 2>/dev/null || true)/Programs/draw.io/draw.io.exe}" \
    "/Applications/draw.io.app/Contents/MacOS/draw.io" \
    "$(command -v drawio 2>/dev/null || true)" \
    "$(command -v draw.io 2>/dev/null || true)"; do
    if [ -n "$c" ] && [ -x "$c" ]; then echo "$c"; return; fi
  done
  die "draw.io desktop not found: install it, or set DRAWIO to its executable"
}

# A Windows draw.io run from WSL needs Windows paths; everywhere else a path is a path.
path_for_drawio() {
  if [[ "$drawio" == *.exe ]] && command -v wslpath >/dev/null 2>&1; then wslpath -w "$1"; else echo "$1"; fi
}

drawio="$(find_drawio)"
command -v node >/dev/null 2>&1 || die "node not found (mise install puts it on the PATH)"
[ -f "$src" ] || die "no $src"

# Pages are numbered from 1 since draw.io 27.0.2; before that, -p 0 was the first page.
version="$("$drawio" --version 2>/dev/null | tr -d '\r' | grep -Eo '^[0-9]+\.[0-9]+\.[0-9]+' | tail -1 || true)"
[ -n "$version" ] || die "can't read draw.io's version"
awk -v v="$version" 'BEGIN { split(v, a, "."); exit !(a[1] * 1e6 + a[2] * 1e3 + a[3] >= 27000002) }' ||
  die "draw.io $version is older than 27.0.2 (0-based pages)"

# The file must hold exactly these pages, in this order: a renamed or moved page stops the export.
names=()
while IFS= read -r line; do names+=("$line"); done < <(grep -o '<diagram [^>]*name="[^"]*"' "$src" | sed 's/.*name="\([^"]*\)"/\1/')
[ "${#names[@]}" -eq "${#pages[@]}" ] || die "$src has ${#names[@]} pages, expected ${#pages[@]}"
for entry in "${pages[@]}"; do
  IFS='|' read -r n name out <<<"$entry"
  [ "${names[$((n - 1))]}" = "$name" ] || die "page $n is \"${names[$((n - 1))]}\", expected \"$name\""
done

in="$(path_for_drawio "$src")"
for entry in "${pages[@]}"; do
  IFS='|' read -r n name out <<<"$entry"
  # --theme light: fixed colours, no light-dark() that a dark viewer would flip; --border: a margin;
  # --embed-svg-images: the icons that are images go inside the file, not as links into draw.io's install.
  "$drawio" --export --format svg --theme light --border 10 --embed-svg-images --page-index "$n" \
    --output "$(path_for_drawio "$here/$out.svg")" "$in" >/dev/null
  [ -s "$here/$out.svg" ] || die "no $out.svg"
  ! grep -q 'href="file:' "$here/$out.svg" || die "$out.svg links a local file"
  # draw.io ends the file without a newline; the repository's text files end with one.
  [ -z "$(tail -c 1 "$here/$out.svg")" ] || echo >>"$here/$out.svg"
  echo "page $n ($name) -> $out.svg"
  if [ "$n" = "$slide" ]; then
    # 1920 wide: the page is 16:9, so it comes out 1920x1080.
    "$drawio" --export --format png --theme light --width 1920 --page-index "$n" \
      --output "$(path_for_drawio "$here/$out.png")" "$in" >/dev/null
    node "$here/png-palette.mjs" "$here/$out.png"
  fi
done
