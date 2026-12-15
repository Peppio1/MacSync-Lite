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
# Redirect ONLY the test harness to a disposable, workflow-supplied state.
# The production Model initializer, lock, settings decode, and health probe
# remain unchanged. No real user Application Support path can be accessed.
state='private let state=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("MacSync-Lite",isDirectory:true)'
assert s.count(state)==1
s=s.replace(state,'private let state=URL(fileURLWithPath:ProcessInfo.processInfo.environment["LITE_UI_TEST_STATE"]!,isDirectory:true)')
p.write_text(s+template)
