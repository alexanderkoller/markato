#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# The native checks require a macOS graphical session.
npm --prefix Parser test
bash scripts/build-native.sh
cargo test --locked --manifest-path Native/Comrak/Cargo.toml --target-dir .build/comrak
swift test --disable-sandbox --cache-path .build/cache --config-path .build/config --security-path .build/security
swift test -c release --disable-sandbox --cache-path .build/cache --config-path .build/config --security-path .build/security
bash scripts/build-app.sh release
bash scripts/build-app.sh debug
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-mermaid
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-highlighting
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-empty-edits
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-comments
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-comments --integration-comment-source-preview
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-block-comment-anchor
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-inline-comment-anchor
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-comment-markup-anchor
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-comment-edit-stability
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-comment-overlap-sequence
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-comment-overlap-paint
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-comment-separator-edit
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-comment-source-fold
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-comment-compact-migration
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-paragraph-edit-stability
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-height-stability
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-delayed-image-stability
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-delayed-image-bottom
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-delayed-image-bottom-untouched
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-source-end-navigation
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-render-ahead
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-scroll-throughput
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-preview-scroll
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-links
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-horizontal-wheel
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-preview-scrollbar
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-preview-rewrap
dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --integration-preview-jump
exec dist/debug/Markato.app/Contents/MacOS/Markato --integration-test --diagnostics
