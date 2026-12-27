#!/usr/bin/env bash
# Clones every plugin in tests/deps.lock into tests/deps/<name> at its pinned commit (AD-21).
# A checkout already at its pin is left alone, so a second run is a no-op; one at another commit is
# replaced. The suite's only network step: run once before the suite (operator, CI).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lock="$root/tests/deps.lock"
deps="$root/tests/deps"
mkdir -p "$deps"

tmp=""
cleanup() {
  if [ -n "$tmp" ]; then rm -rf "$tmp"; fi
}
trap cleanup EXIT

line_no=0
while IFS= read -r line || [ -n "$line" ]; do
  line_no=$((line_no + 1))
  case "$line" in '' | '#'*) continue ;; esac
  read -r name url commit extra <<<"$line"
  if [ -n "${extra:-}" ] || [ -z "${commit:-}" ]; then
    echo "fetch-test-deps: tests/deps.lock:$line_no: expected '<name> <url> <commit>'" >&2
    exit 1
  fi
  if ! [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || [[ $name == .* ]]; then
    echo "fetch-test-deps: tests/deps.lock:$line_no: bad name '$name'" >&2
    exit 1
  fi
  if ! [[ $url =~ ^https://[A-Za-z0-9./_-]+$ ]]; then
    echo "fetch-test-deps: tests/deps.lock:$line_no: bad url '$url'" >&2
    exit 1
  fi
  if ! [[ $commit =~ ^[0-9a-f]{40}$ ]]; then
    echo "fetch-test-deps: tests/deps.lock:$line_no: bad commit '$commit'" >&2
    exit 1
  fi

  dir="$deps/$name"
  if [ -e "$dir/.git" ] && [ "$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)" = "$commit" ]; then
    echo "present  $name $commit"
    continue
  fi

  tmp="$deps/.$name.fetching"
  rm -rf "$tmp"
  git init -q "$tmp"
  git -C "$tmp" remote add origin "$url"
  git -C "$tmp" fetch -q --depth 1 origin "$commit"
  git -C "$tmp" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
  got="$(git -C "$tmp" rev-parse HEAD)"
  if [ "$got" != "$commit" ]; then
    echo "fetch-test-deps: $name: fetched $got, expected $commit" >&2
    exit 1
  fi
  if [ -e "$dir" ]; then
    echo "replace  $name (was $(git -C "$dir" rev-parse HEAD 2>/dev/null || echo 'not a checkout'))"
    rm -rf "$dir"
  fi
  mv "$tmp" "$dir"
  tmp=""
  echo "fetched  $name $commit"
done <"$lock"
