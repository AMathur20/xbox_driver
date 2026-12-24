#!/usr/bin/env bash
# Portable macOS + Linux packager for the Clean-Room Control4 Xbox Driver (xbox_driver.c4z).
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="${ROOT_DIR}/src/xbox_driver"
DIST_DIR="${ROOT_DIR}/dist"
OUT_C4Z="${DIST_DIR}/xbox_driver.c4z"

# Choose Python 3.10+ when available (for lua_limits.py type annotations), else python3.
PYTHON_BIN="python3"
if command -v python3.11 >/dev/null 2>&1; then
	PYTHON_BIN="python3.11"
elif command -v python3.12 >/dev/null 2>&1; then
	PYTHON_BIN="python3.12"
fi

echo "==> Validating driver.xml"
if command -v xmllint >/dev/null 2>&1; then
	xmllint --noout "${SRC_DIR}/driver.xml"
else
	"${PYTHON_BIN}" -c "import xml.etree.ElementTree as ET; ET.parse('${SRC_DIR}/driver.xml')"
fi

echo "==> Checking Lua 5.1 limits (if luac5.1 is installed)"
if command -v luac5.1 >/dev/null 2>&1 && [[ -f "${ROOT_DIR}/tools/lua_limits.py" ]]; then
	"${PYTHON_BIN}" "${ROOT_DIR}/tools/lua_limits.py" --root "${ROOT_DIR}"
else
	echo "    (skipped: luac5.1 not found on PATH; run python3 tools/verify.py for static checks)"
fi

echo "==> Checking JavaScript syntax (if node is installed)"
if command -v node >/dev/null 2>&1; then
	for jsfile in "${SRC_DIR}"/www/remote/assets/*.js; do
		if [[ -f "${jsfile}" ]]; then
			node --check "${jsfile}"
		fi
	done
fi

echo "==> Staging dist/xbox_driver.c4z"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "${STAGE_DIR}"' EXIT

cp -R "${SRC_DIR}/." "${STAGE_DIR}/"
[[ -f "${ROOT_DIR}/LICENSE" ]] && cp "${ROOT_DIR}/LICENSE" "${STAGE_DIR}/LICENSE"
[[ -f "${ROOT_DIR}/NOTICE" ]] && cp "${ROOT_DIR}/NOTICE" "${STAGE_DIR}/NOTICE"

# Remove any macOS metadata files before archiving.
find "${STAGE_DIR}" -name ".DS_Store" -delete

mkdir -p "${DIST_DIR}"
rm -f "${OUT_C4Z}"

(
	cd "${STAGE_DIR}"
	zip -rq -9 "${OUT_C4Z}" .
)

echo "==> Validating archive contents & icon dimensions"
"${PYTHON_BIN}" - "${OUT_C4Z}" "${SRC_DIR}/driver.xml" <<'PY'
import re
import struct
import sys
import xml.etree.ElementTree as ET
import zipfile

c4z_path, xml_path = sys.argv[1], sys.argv[2]

with zipfile.ZipFile(c4z_path, "r") as zf:
    names = set(zf.namelist())
    required = ["driver.xml", "driver.lua", "LICENSE", "NOTICE", "www/documentation.html"]
    missing = [r for r in required if r not in names]
    if missing:
        print(f"ERROR: missing required files in c4z: {missing}", file=sys.stderr)
        sys.exit(1)

    # Verify all Lua require() targets inside src exist in archive (excluding built-ins like openssl).
    allowed_ext = {"openssl"}
    req_re = re.compile(r'require\s*\(\s*["\']([A-Za-z0-9_.-]+)["\']\s*\)')
    for name in sorted(names):
        if name.endswith(".lua"):
            text = zf.read(name).decode("utf-8", "replace")
            for mod in req_re.findall(text):
                if mod in allowed_ext:
                    continue
                rel = mod.replace(".", "/") + ".lua"
                if rel not in names:
                    print(f"ERROR: {name} requires '{mod}' -> '{rel}' not in c4z", file=sys.stderr)
                    sys.exit(1)

    # Verify PNG IHDR dimensions match driver.xml display_icons declarations.
    tree = ET.parse(xml_path)
    root = tree.getroot()
    prefix = "controller://driver/xbox_driver/"
    checked_icons = 0
    for icon in root.findall(".//Icon"):
        uri = (icon.text or "").strip()
        if not uri.startswith(prefix):
            continue
        rel = "www/" + uri[len(prefix):]
        if rel not in names:
            print(f"WARN: declared icon missing from c4z: {rel}")
            continue
        data = zf.read(rel)
        if rel.endswith(".png") and len(data) >= 24 and data[:8] == b"\x89PNG\r\n\x1a\n":
            w, h = struct.unpack(">II", data[16:24])
            ew = int(icon.attrib.get("width", w))
            eh = int(icon.attrib.get("height", h))
            if (w, h) != (ew, eh):
                print(f"ERROR: {rel} dimensions {w}x{h} != declared {ew}x{eh}", file=sys.stderr)
                sys.exit(1)
            checked_icons += 1

print(f"OK: {c4z_path} ({len(names)} files, {checked_icons} PNG icons verified)")
PY
