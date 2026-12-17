#!/usr/bin/env bash

set -euo pipefail

BASE="${CI_BASE_SHA:-}"
if [ -z "$BASE" ]; then
  BASE_REF="${GITHUB_BASE_REF:-main}"
  git fetch --no-tags origin "$BASE_REF"
  BASE="$(git merge-base "origin/${BASE_REF}" HEAD)"
fi

STYLE_PATHS=(
  ':(glob)assets/**/*.css'
  ':(glob)assets/**/*.scss'
  ':(glob)assets/**/*.sass'
  ':(glob)assets/**/*.pcss'
  ':(glob)assets/**/*.js'
  ':(glob)assets/**/*.ts'
  ':(glob)assets/**/*.tsx'
  ':(glob)lib/zaq_web/**/*.heex'
  ':(glob)lib/zaq_web/**/*.eex'
  ':(glob)lib/zaq_web/**/*.leex'
  ':(glob)lib/zaq_web/**/*.ex'
  ':(exclude)assets/vendor/**'
  ':(exclude,glob)**/*.min.*'
)

DIFF="$(git diff --unified=0 --no-color "$BASE" HEAD -- "${STYLE_PATHS[@]}")"
VIOLATIONS="$(rg -n '^\+[^+].*(#[0-9A-Fa-f]{3,8}\b|font-family\s*:)' <<< "$DIFF" |
  rg -v 'style-guard:allow' || true)"

if [ -n "$VIOLATIONS" ]; then
  printf '%s\n' "UI style guard failed (new hardcoded hex color or font-family):"
  printf '%s\n' "$VIOLATIONS"
  exit 1
fi

FOUNDATION_DIFF="$(git diff --unified=0 --no-color "$BASE" HEAD -- "${STYLE_PATHS[@]}" \
    ':(exclude)assets/css/foundations.css' \
    ':(exclude)assets/css/semantics.css')"
VIOLATIONS_FOUNDATIONS="$(rg -n '^\+[^+].*var\(--color-(black|blue|neutral|system)-' <<< "$FOUNDATION_DIFF" |
  rg -v 'style-guard:allow' || true)"

if [ -n "$VIOLATIONS_FOUNDATIONS" ]; then
  printf '%s\n' "UI style guard failed (foundation palette variable used outside semantics.css):"
  printf '%s\n' "  Use a ZAQ utility class instead (e.g. bg-surface-base, border-default)."
  printf '%s\n' "  If no class exists, add one to assets/css/app.css first."
  printf '%s\n' "$VIOLATIONS_FOUNDATIONS"
  exit 1
fi

printf '%s\n' "UI style guard passed."
