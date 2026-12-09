#!/usr/bin/env python3
"""Build a test-only native capture harness from the exact production UI.
The copied source in the disposable runner is the only file patched.
No mock layout, network, scheduler, sync, or real settings are used.
"""
from pathlib import Path
import sys
p=Path(sys.argv[1])
template=Path(sys.argv[2]).read_text()
s=p.read_text()
needle="@main @MainActor struct LiteApp:App {"
assert s.count(needle)==1
# Keep all production subviews unchanged; replace only the App entry point.
s=s[:s.index(needle)]
p.write_text(s+template)
