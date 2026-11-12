# Agent marks

Codex and Claude marks identify detected terminal agents. The marks belong to
OpenAI and Anthropic respectively.

SVG sources: [Lobe Icons](https://github.com/lobehub/lobe-icons),
[MIT license](https://github.com/lobehub/lobe-icons/blob/master/LICENSE):

- [Codex](https://github.com/lobehub/lobe-icons/blob/master/packages/static-svg/icons/codex.svg)
- [Claude](https://github.com/lobehub/lobe-icons/blob/master/packages/static-svg/icons/claude-color.svg)

The PDFs preserve the 24 × 24 vector geometry. Codex is a monochrome template
rendered in the system label color; Claude keeps its source color. Only the
two PDFs and their license are copied into the app. No network request or SVG renderer is used
at runtime.

To regenerate after installing `svglib` in a temporary Python environment:

```python
from reportlab.graphics import renderPDF
from svglib.svglib import svg2rlg

for name in ("codex", "claude"):
    renderPDF.drawToFile(svg2rlg(f"{name}.svg"), f"{name}.pdf")
```
