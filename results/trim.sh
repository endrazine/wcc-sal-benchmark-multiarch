#!/bin/bash

cd ~/wcc-sal-benchmark-multiarch/results
before=$(du -sh . | cut -f1)
find . -type f \( -name 'stdout_*.log' -o -name 'stderr_*.log' \) -size +256k |
while IFS= read -r f; do
  sz=$(wc -c < "$f")
  { head -c 262144 "$f"; printf '\n... [truncated: %s bytes total] ...\n' "$sz"; } \
    > "$f.trim" && mv "$f.trim" "$f"
  echo "trimmed $f ($sz bytes)"
done
echo "before: $before   after: $(du -sh . | cut -f1)"

