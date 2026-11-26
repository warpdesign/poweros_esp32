#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Checks the library vectors std's PowerOS platform calls against the SDK.

    scripts/rust-std-vectors.py

std cannot depend on the poweros crate, so its platform layer
(sdk/rust/std/library/std/src/sys/pal/poweros/abi.rs) writes each call's
vector and LVO itself, next to a `// SAFETY: <Name>, vector <n>.` comment.
This reads every one and compares it with the generated bindings
(sdk/rust/poweros/src/sys/interface/, made from the SDK's interfaces):
a vector that is not the SDK's fails, naming the call.
"""

import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parent.parent
abi = (root / "sdk/rust/std/library/std/src/sys/pal/poweros/abi.rs").read_text()
interfaces = root / "sdk/rust/poweros/src/sys/interface"
libraries = {path.stem: path.read_text() for path in interfaces.glob("*.rs")}

wrong = 0
checked = 0
for call in re.finditer(r"SAFETY: (\w+)(?:\(null\))?, vector (\d+)\.", abi):
    name, vector = call.group(1), call.group(2)
    lvo = re.search(r"\(\w+, (-\d+)\)", abi[call.end():]).group(1)
    found = []
    for library, text in libraries.items():
        sdk = re.search(r"/// Vector (\d+) \(LVO (-\d+)\)\.\n\s+#\[inline\(always\)\]\n\s+pub unsafe fn " + name + r"\(", text)
        if sdk:
            found.append((library, sdk.group(1), sdk.group(2)))
    checked += 1
    if not any(v == vector and l == lvo for _, v, l in found):
        wrong += 1
        print(f"{name}: vector {vector}, LVO {lvo} in abi.rs; the SDK has {found or 'no such call'}")
print(f"rust-std-vectors: {checked} calls, {wrong} wrong")
sys.exit(1 if wrong else 0)
