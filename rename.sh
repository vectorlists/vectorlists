#!/usr/bin/env bash
# Give the extension another name before publishing it:  ./rename.sh newname
# Changes every mention of the current name in the files here, and the file names. The current name is read from the control file.
set -euo pipefail
cd "$(dirname "$0")"
new=${1:-}
[[ $new =~ ^[a-z][a-z0-9_]{0,12}$ ]] || { echo "usage: ./rename.sh newname   (up to 13 lower-case letters, digits and underscores; PostgreSQL cuts longer trigger names off)"; exit 1; }
[[ $new != pg_* ]] || { echo "PostgreSQL keeps names that begin with pg_ for itself; choose another"; exit 1; }
control=$(ls ./*.control); old=$(basename "$control" .control)
[ "$old" = "$new" ] && { echo "it is called $old already"; exit 0; }
rm -rf test/out test/out_steps src/*.o src/*.bc ./*.so
files=$(find . -type f -not -path './.git/*' -not -name rename.sh)
if grep -l "$new" $files; then echo "the files above already contain '$new'; choose another name"; exit 1; fi
OLD=$(echo "$old" | tr a-z A-Z); NEW=$(echo "$new" | tr a-z A-Z)          # perl and tr, since sed -i and ${old^^} differ on macOS
perl -pi -e "s/$old/$new/g; s/$OLD/$NEW/g" $files
find . -depth -name "*$old*" -not -path './.git/*' | while read -r f; do mv "$f" "$(dirname "$f")/$(basename "$f" | sed "s/$old/$new/g")"; done
echo "renamed $old to $new; now run: make && sudo make install && make installcheck"
