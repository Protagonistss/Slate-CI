#!/usr/bin/env bash
# 从构建 artifact 中提取并重命名各平台发布文件与 updater 包
set -euo pipefail

: "${VERSION:?VERSION is required}"

BUNDLES_DIR="${BUNDLES_DIR:-bundles}"
OUTPUT_DIR="${OUTPUT_DIR:-release-assets}"
RELEASE_TAG="${RELEASE_TAG:-v${VERSION}}"
RELEASE_REPO="${RELEASE_REPO:-Protagonistss/Slate-CI}"
RELEASE_BASE_URL="https://github.com/${RELEASE_REPO}/releases/download/${RELEASE_TAG}"

mkdir -p "$OUTPUT_DIR"

copy_updater_artifact() {
  local source="$1"
  local target_name="$2"
  cp "$source" "${OUTPUT_DIR}/${target_name}"
}

read_signature() {
  local sig_file="$1"
  tr -d '\n' < "$sig_file"
}

# macOS DMG（Intel + Apple Silicon 分架构发布）
while IFS= read -r -d '' f; do
  case "$f" in
    *aarch64*|*arm64*)
      cp "$f" "${OUTPUT_DIR}/Slate-${VERSION}-aarch64.dmg"
      ;;
    *x64*|*x86_64*)
      cp "$f" "${OUTPUT_DIR}/Slate-${VERSION}-x64.dmg"
      ;;
    *)
      echo "Skip unrecognized macOS dmg: $f"
      ;;
  esac
done < <(find "$BUNDLES_DIR" -type f -iname '*.dmg' -print0)

# macOS updater 包
while IFS= read -r -d '' archive; do
  case "$archive" in
    *aarch64*|*arm64*)
      target_name="Slate-${VERSION}-update-darwin-aarch64.tar.gz"
      ;;
    *x86_64*|*x64*)
      target_name="Slate-${VERSION}-update-darwin-x86_64.tar.gz"
      ;;
    *)
      echo "Skip unrecognized macOS updater archive: $archive"
      continue
      ;;
  esac

  copy_updater_artifact "$archive" "$target_name"
  sig_file="${archive}.sig"
  if [ -f "$sig_file" ]; then
    copy_updater_artifact "$sig_file" "${target_name}.sig"
  fi
# 仅收集 macOS updater 包，避免误匹配 deb 内的 data.tar.gz 等
done < <(find "$BUNDLES_DIR" -type f -iname '*.app.tar.gz' ! -iname '*.sig' -print0)

# Windows installer（Inno Setup 优先，兼容历史 NSIS tag）+ updater 签名
find "$BUNDLES_DIR" -type f \( -path '*/inno/*' -o -path '*/nsis/*' \) -iname '*.exe' -print0 \
  | while IFS= read -r -d '' f; do
      cp "$f" "${OUTPUT_DIR}/Slate-${VERSION}-setup.exe"
      sig_file="${f}.sig"
      if [ -f "$sig_file" ]; then
        copy_updater_artifact "$sig_file" "Slate-${VERSION}-setup.exe.sig"
      fi
    done

# Linux .deb
find "$BUNDLES_DIR" -type f -iname '*.deb' -print0 \
  | while IFS= read -r -d '' f; do
      cp "$f" "${OUTPUT_DIR}/Slate-${VERSION}-amd64.deb"
    done

# Linux AppImage + updater 签名（Tauri v2 直接签 .AppImage，无 .tar.gz 包装）
find "$BUNDLES_DIR" -type f -iname '*.AppImage' ! -iname '*.tar.gz' -print0 \
  | while IFS= read -r -d '' f; do
      cp "$f" "${OUTPUT_DIR}/Slate-${VERSION}-x86_64.AppImage"
      sig_file="${f}.sig"
      if [ -f "$sig_file" ]; then
        copy_updater_artifact "$sig_file" "Slate-${VERSION}-x86_64.AppImage.sig"
      fi
    done

# CLI 启动器（macOS / AppImage 旁路分发）
CLI_MACOS_LAUNCHER="${CLI_MACOS_LAUNCHER:-native/installer/macos/slate}"
CLI_APPIMAGE_LAUNCHER="${CLI_APPIMAGE_LAUNCHER:-native/installer/linux/slate-appimage}"
if [ -f "$CLI_MACOS_LAUNCHER" ]; then
  install -m 755 "$CLI_MACOS_LAUNCHER" "${OUTPUT_DIR}/slate-macos"
fi
if [ -f "$CLI_APPIMAGE_LAUNCHER" ]; then
  install -m 755 "$CLI_APPIMAGE_LAUNCHER" "${OUTPUT_DIR}/slate"
fi

echo "Release assets:"
ls -la "$OUTPUT_DIR/"
if [ -z "$(ls -A "$OUTPUT_DIR")" ]; then
  echo "No release assets found in artifacts"
  exit 1
fi

# 生成 Tauri updater manifest
MANIFEST_PATH="${OUTPUT_DIR}/latest.json"
NOTES="${RELEASE_NOTES:-Slate ${VERSION}}"
PUB_DATE="${RELEASE_PUB_DATE:-$(date -u +"%Y-%m-%dT%H:%M:%SZ")}"

python3 - "$MANIFEST_PATH" "$VERSION" "$NOTES" "$PUB_DATE" "$RELEASE_BASE_URL" "$OUTPUT_DIR" <<'PY'
import base64
import json
import pathlib
import re
import sys

manifest_path, version, notes, pub_date, release_base_url, output_dir = sys.argv[1:7]
output = pathlib.Path(output_dir)
platforms = {}

mapping = {
    "Slate-{}-update-darwin-aarch64.tar.gz": "darwin-aarch64",
    "Slate-{}-update-darwin-x86_64.tar.gz": "darwin-x86_64",
    # Windows/Linux：Tauri v2 对安装包本体签名，不再产出 -update-* 包装产物
    "Slate-{}-setup.exe": "windows-x86_64",
    "Slate-{}-x86_64.AppImage": "linux-x86_64",
}

for pattern, platform in mapping.items():
    archive_name = pattern.format(version)
    archive_path = output / archive_name
    sig_path = pathlib.Path(str(archive_path) + ".sig")
    if not archive_path.exists() or not sig_path.exists():
        continue
    sig_text = sig_path.read_text(encoding="utf-8").strip()
    try:
        decoded = base64.b64decode(sig_text).decode("utf-8", errors="replace")
    except Exception as exc:
        raise SystemExit(f"ERROR: failed to decode signature {sig_path.name}: {exc}") from exc
    m = re.search(r"version:([^\s]+)", decoded)
    if m and m.group(1) != version:
        raise SystemExit(
            f"ERROR: updater signature {sig_path.name} was signed for version {m.group(1)!r}, "
            f"expected {version!r}. Refusing to publish mismatched updater manifest."
        )
    platforms[platform] = {
        "url": f"{release_base_url}/{archive_name}",
        "signature": sig_text,
    }

if not platforms:
    print("No updater artifacts found; skip latest.json generation")
    sys.exit(0)

payload = {
    "version": version,
    "notes": notes,
    "pub_date": pub_date,
    "platforms": platforms,
}
manifest_path_obj = pathlib.Path(manifest_path)
manifest_path_obj.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
print(f"Generated updater manifest: {manifest_path_obj}")
PY
