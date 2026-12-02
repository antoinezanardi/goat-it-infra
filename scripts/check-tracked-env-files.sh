#!/usr/bin/env bash
set -euo pipefail

STATUS=0

while IFS= read -r file; do
  if [[ "$file" =~ ^env/ ]]; then
    if [[ ! "$file" =~ \.example$ ]]; then
      echo "::error file=$file::Only *.env.example files may be tracked under env/."
      STATUS=1
    fi
    continue
  fi

  if [[ "$file" =~ (^|/)\.env($|\.) && ! "$file" =~ (^|/)\.env\.(example|test)$ ]]; then
    echo "::error file=$file::Tracked environment files are forbidden."
    STATUS=1
  fi
done < <(git ls-files)

exit "$STATUS"
