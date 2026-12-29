# Agent marks

Codex, Claude, Antigravity (AGY), OpenCode, and Pi marks identify detected
terminal agents, Chatable selectors, and usage gauges.

SVG sources: [Lobe Icons](https://github.com/lobehub/lobe-icons),
[MIT license](https://github.com/lobehub/lobe-icons/blob/master/LICENSE):

- [Codex](https://github.com/lobehub/lobe-icons/blob/master/packages/static-svg/icons/codex.svg)
- [Claude](https://github.com/lobehub/lobe-icons/blob/master/packages/static-svg/icons/claude-color.svg)
- [Antigravity](https://github.com/lobehub/lobe-icons/blob/master/packages/static-svg/icons/antigravity.svg)

OpenCode (`opencode.svg` / `opencode.pdf`) and Pi (`pi.svg` / `pi.pdf`) use
clean 24 × 24 monochrome geometric vector templates tinted in the system label
color.

The PDFs preserve the 24 × 24 vector geometry. Codex, AGY, OpenCode, and Pi are
monochrome templates rendered in the system label color; Claude keeps its source
color. Only the PDFs and their license are copied into the app. No network
request or SVG renderer is used at runtime.

To regenerate after installing `svglib` in a temporary Python environment:

```python
from reportlab.graphics import renderPDF
from svglib.svglib import svg2rlg

for name in ("codex", "claude", "agy"):
    renderPDF.drawToFile(svg2rlg(f"{name}.svg"), f"{name}.pdf")
```
