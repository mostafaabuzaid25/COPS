#!/usr/bin/env python3
"""Render the reviewed documentation graph model as self-contained SVG pairs.

No browser, Graphviz, Mermaid or external assets are required. Exported legacy
figures retain their geometry; standalone paint definitions repair their missing
viewer CSS. Run with --check to detect generated-asset drift without writing.
"""
import argparse
import hashlib
import json
import re
import textwrap
from html import escape
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ASSETS = ROOT / 'docs/infographics'
MODEL = Path(__file__).with_name('flowcharts.json')
PALETTES = {
    'light': dict(bg='#f3f7fb', text='#172638', muted='#4f6278', edge='#53677f', grid='#d9e3ef',
                  blue=('#e9f1ff', '#2463d8'), green=('#e6f5ef', '#137653'),
                  violet=('#f0ebff', '#6941b5'), amber=('#fff4db', '#946200'),
                  cyan=('#e4f5fa', '#08758c'), rose=('#fff0f2', '#ac3457'), gray=('#edf1f6', '#54657a')),
    'dark': dict(bg='#0b1017', text='#f4f7fb', muted='#b4c3d5', edge='#a3b6ce', grid='#2b394a',
                 blue=('#152a49', '#78abff'), green=('#13372d', '#64d8aa'),
                 violet=('#302343', '#c3a3ff'), amber=('#3a2e14', '#edc667'),
                 cyan=('#113540', '#69d5e9'), rose=('#40202c', '#f39ab4'), gray=('#202c3b', '#b5c5d8')),
}
KINDS = {'access': ('blue', 'ACCESS'), 'service': ('violet', 'SERVICE'),
         'data': ('green', 'DATA'), 'node': ('cyan', 'LOCAL NODE'),
         'hardware': ('amber', 'INFRASTRUCTURE'), 'action': ('rose', 'CONTROL'),
         'state': ('blue', 'STATE'), 'terminal': ('amber', 'PARKED'),
         'artifact': ('gray', 'ARTIFACT'), 'target': ('violet', 'TARGET DESIGN')}


def lines(text, width):
    return [part for row in str(text).split('\n') for part in
            (textwrap.wrap(row, width=width, break_long_words=True,
                           break_on_hyphens=False) or [''])]


def render(graph, theme):
    p = PALETTES[theme]
    ncols = max(len(row) for row in graph['layers'])
    boxw = 510 if ncols == 1 else 310
    gutter, margin, gap = 54, 60, 108
    width = 2 * margin + ncols * boxw + (ncols - 1) * gutter
    title_lines = lines(graph['title'], max(26, int((width - 80) / 15)))
    desc_lines = lines(graph['description'], max(35, int((width - 80) / 8.6)))
    y = 36 + 34 * len(title_lines) + 24 * len(desc_lines) + 26
    nodes = {}
    for level, row in enumerate(graph['layers']):
        roww = len(row) * boxw + (len(row) - 1) * gutter
        x = (width - roww) / 2
        heights = []
        for node in row:
            title = lines(node['title'], int((boxw - 40) / 13.0))
            detail = [part for item in node.get('details', []) for part in lines(item, int((boxw - 40) / 9.4))]
            h = 54 + len(title) * 25 + len(detail) * 23 + 21
            nodes[node['id']] = dict(node, x=x, y=y, w=boxw, h=h, level=level,
                                     title_lines=title, detail_lines=detail)
            heights.append(h)
            x += boxw + gutter
        y += max(heights) + gap
    height = y - gap + 42
    all_text = [graph['description']]
    all_text += [n['title'] + ': ' + '; '.join(n.get('details', [])) for row in graph['layers'] for n in row]
    all_text += [nodes[e['from']]['title'] + ' → ' + nodes[e['to']]['title'] + (': ' + e['label'] if e.get('label') else '') for e in graph['edges']]
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {width} {height}" role="img" aria-labelledby="title desc" data-theme="{theme}" data-flowchart="{escape(graph["id"])}">',
           f'<title id="title">{escape(graph["title"])}</title>',
           f'<desc id="desc">{escape(". ".join(all_text))}</desc>',
           '<defs><marker id="arrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">',
           f'<path d="M0 0 L10 5 L0 10 Z" fill="{p["edge"]}"/></marker></defs>',
           f'<rect width="{width}" height="{height}" rx="14" fill="{p["bg"]}"/>',
           f'<g font-family="system-ui, Segoe UI, sans-serif" fill="{p["text"]}">']
    ty = 38
    for line in title_lines:
        out.append(f'<text x="32" y="{ty}" font-size="27" font-weight="700">{escape(line)}</text>');ty += 34
    for line in desc_lines:
        out.append(f'<text x="32" y="{ty}" font-size="17" fill="{p["muted"]}">{escape(line)}</text>');ty += 24
    # Semantic routes are painted behind opaque nodes, with exterior channels
    # for feedback/skip edges. Normal flow is top-to-bottom.
    feedback_count = 0
    for index, edge in enumerate(graph['edges']):
        a, b = nodes[edge['from']], nodes[edge['to']]
        ax, bx = a['x'] + a['w'] / 2, b['x'] + b['w'] / 2
        sy, ey = a['y'] + a['h'], b['y']
        feedback = b['level'] <= a['level']
        if feedback or b['level'] > a['level'] + 1:
            channel = width - 28 if index % 2 else 28
            if feedback:
                channel = 28 if feedback_count % 2 == 0 else width - 28
                feedback_count += 1
            sx = a['x'] + a['w'] if channel > width / 2 else a['x']
            ex = b['x'] + b['w'] if channel > width / 2 else b['x']
            sy, ey = a['y'] + a['h'] / 2, b['y'] + b['h'] / 2
            route = f'M {sx} {sy} H {channel} V {ey} H {ex}'
            lx, ly = (sx + channel) / 2, sy - 12
        else:
            mid = (sy + ey) / 2
            route = f'M {ax} {sy} V {mid} H {bx} V {ey}'
            lx, ly = (ax + bx) / 2, mid - 10
        dash = ' stroke-dasharray="7 5"' if feedback else ''
        out.append(f'<path data-flow-from="{escape(edge["from"])}" data-flow-to="{escape(edge["to"])}" d="{route}" fill="none" stroke="{p["edge"]}" stroke-width="2"{dash} marker-end="url(#arrow)"/>')
        if edge.get('label'):
            label = edge['label']
            # Full labels remain accessible even where a compact route uses
            # endpoint details for the same semantic wording.
            out.append(f'<title>{escape(label)}</title>')
            if feedback:
                label_rows = lines(label, 30)
                cx, cy = channel, (sy + ey) / 2
                labelw = max(len(z) for z in label_rows) * 7.7 + 12
                labelh = len(label_rows) * 18 + 6
                out.append(f'<g transform="rotate(-90 {cx} {cy})"><rect x="{cx-labelw/2}" y="{cy-labelh/2}" width="{labelw}" height="{labelh}" rx="4" fill="{p["bg"]}"/>')
                for j, row in enumerate(label_rows):
                    out.append(f'<text x="{cx}" y="{cy-labelh/2+16+j*18}" text-anchor="middle" font-size="14" fill="{p["muted"]}">{escape(row)}</text>')
                out.append('</g>')
            else:
                label_rows = lines(label, 34)
                labelw = max(len(z) for z in label_rows) * 8.5 + 20
                out.append(f'<rect x="{lx-labelw/2}" y="{ly-18}" width="{labelw}" height="{len(label_rows)*20+6}" rx="5" fill="{p["bg"]}"/>')
                for j, row in enumerate(label_rows):
                    out.append(f'<text x="{lx}" y="{ly+j*20}" text-anchor="middle" font-size="15" fill="{p["muted"]}">{escape(row)}</text>')
    for n in nodes.values():
        hue, caption = KINDS[n.get('kind', 'service')]
        fill, stroke = p[hue]
        x, top, w, h = n['x'], n['y'], n['w'], n['h']
        out.append(f'<g data-flow-node="{escape(n["id"])}"><rect x="{x}" y="{top}" width="{w}" height="{h}" rx="10" fill="{fill}" stroke="{stroke}" stroke-width="1.5"/>')
        out.append(f'<rect x="{x}" y="{top+12}" width="4" height="{h-24}" rx="2" fill="{stroke}"/>')
        out.append(f'<text x="{x+20}" y="{top+24}" font-size="11" letter-spacing="1.1" fill="{stroke}" font-weight="700">{caption}</text>')
        ty = top + 53
        for row in n['title_lines']:
            out.append(f'<text x="{x+20}" y="{ty}" font-size="20" font-weight="650">{escape(row)}</text>');ty += 25
        ty += 4
        for row in n['detail_lines']:
            out.append(f'<text x="{x+20}" y="{ty}" font-size="17" fill="{p["muted"]}">{escape(row)}</text>');ty += 23
        out.append('</g>')
    out.append('</g></svg>\n')
    return '\n'.join(out)


def repair_export(text, theme, name):
    """Supply the static paint CSS omitted from previous standalone exports."""
    p = PALETTES[theme]
    if name in ('architecture-acquisition', 'architecture-acquisition-dark'):
        text = text.replace('Online host', 'Independent collection lanes')
        text = text.replace('telemetry honestly unavailable', 'OS API unavailable; OOB independent')
        text = text.replace('never OOB-fallback for telemetry', 'No SSH / in-band fallback')
    text = re.sub(r'<style id="cops-static-paint">.*?</style>', '', text, flags=re.S)
    text = re.sub(r'<rect data-cops-background="true"[^>]*/>', '', text)
    head, rest = text.split('>', 1)
    head = re.sub(r' data-theme="[^"]*"', '', head) + f' data-theme="{theme}"'
    text = head + '>' + rest
    css = [f'svg{{color:{p["text"]};background:{p["bg"]}}}',
           f'.c-grid{{fill:none;stroke:{p["grid"]}}}',
           f'.c-mask{{fill:{p["bg"]};stroke:none}}',
           f'.c-security-group{{fill:{p["rose"][0]};stroke:{p["rose"][1]};stroke-dasharray:7 4}}',
           f'.c-lane{{fill:{p["gray"][0]};stroke:{p["gray"][1]}}}',
           f'.t-primary{{fill:{p["text"]}}}.t-muted,.t-dim,.t-faint{{fill:{p["muted"]}}}']
    for kind, hue in dict(frontend='cyan',backend='green',database='violet',cloud='blue',security='rose',messagebus='amber',external='gray').items():
        fill, stroke = p[hue]
        css += [f'.c-{kind}{{fill:{fill};stroke:{stroke}}}', f'.s-{kind}{{stroke:{stroke}}}', f'.t-{kind}{{fill:{stroke}}}']
    for kind, hue in dict(default='gray', emphasis='green',security='rose',dashed='violet').items():
        css += [f'.a-{kind}{{fill:none;stroke:{p[hue][1]}}}', f'.m-{kind}{{fill:{p[hue][1]};stroke:none}}']
    style = '<style id="cops-static-paint">' + ''.join(css) + '</style>'
    text = text.replace('</style>', '</style>' + style, 1)
    text = text.replace('</defs>', '</defs>' + f'<rect data-cops-background="true" width="100%" height="100%" fill="{p["bg"]}"/>', 1)
    return text


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    model = json.loads(MODEL.read_text())
    outputs = {}
    for graph in model['graphs']:
        ids = [n['id'] for row in graph['layers'] for n in row]
        if len(ids) != len(set(ids)):raise ValueError('duplicate node: ' + graph['id'])
        if any(e['from'] not in ids or e['to'] not in ids for e in graph['edges']):raise ValueError('unbound edge: ' + graph['id'])
        for theme in PALETTES:
            name = graph['id'] + ('-dark' if theme == 'dark' else '') + '.svg'
            outputs[ASSETS / name] = render(graph, theme)
    for path in ASSETS.glob('*.svg'):
        if path in outputs:
            continue
        text = path.read_text()
        if 'data-preset=' in text:
            outputs[path] = repair_export(text, 'dark' if path.stem.endswith('-dark') else 'light', path.stem)
    drift = []
    for path, text in outputs.items():
        if args.check:
            if not path.exists() or path.read_text() != text:drift.append(str(path.relative_to(ROOT)))
        else:path.write_text(text)
    if drift:raise SystemExit('Generated diagram drift:\n' + '\n'.join(drift))
    print(f'Documentation flowcharts: {len(model["graphs"])} graphs, {len(outputs)} SVG assets; ' + ('verified' if args.check else 'rendered'))


if __name__ == '__main__':main()
