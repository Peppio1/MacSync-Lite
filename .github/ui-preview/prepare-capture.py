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
start=s.index('            VStack(spacing:0){',s.index(needle))
end=s.index('            }.task {',start)
view=s[start:end]+'            }'
assert 'Dashboard(model:model)' in view and 'Verifica aggiornamenti' in view
# Keep all production subviews unchanged; use a read-only model fixture
# and replace only the App entry point, in the CI workspace.
s=s[:s.index(needle)]
needle2='    init() {\n        do {'
assert s.count(needle2)==1
s=s.replace(needle2,'    init(previewOnly:Bool=false) {\n        if previewOnly {ready=true;return}\n        do {',1)
assert template.count('// ACTUAL_WINDOW_CONTENT')==1
p.write_text(s+template.replace('// ACTUAL_WINDOW_CONTENT',view))
