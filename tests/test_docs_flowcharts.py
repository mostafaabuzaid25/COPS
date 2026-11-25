#!/usr/bin/env python3
"""Documentation diagram semantics, standalone paint and ASCII retirement."""
import importlib.util
import json
import re
import subprocess
import unittest
from pathlib import Path
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / 'docs/infographics'
MODEL = ASSETS / 'regenerate/flowcharts.json'
NS = {'s': 'http://www.w3.org/2000/svg'}


class DocumentationFlowcharts(unittest.TestCase):
    def test_catalog_images_use_flowchart_models(self):
        model = json.loads(MODEL.read_text())
        graph_ids = {graph['id'] for graph in model['graphs']}
        catalog = (ROOT / 'R/docs_ui.R').read_text()
        paths = set(re.findall(r'path = "([^"]+\.md)"', catalog))
        for path in sorted(paths):
            document = ROOT / path
            if not document.is_file():
                continue
            source = document.read_text()
            figures = re.findall(r'!\[[^\n]*?\]\(([^\s)]+)\)', source)
            for figure in figures:
                with self.subTest(guide=path, figure=figure):
                    asset = (document.parent / figure).resolve()
                    self.assertEqual(asset.parent, ASSETS)
                    self.assertEqual(asset.suffix, '.svg')
                    self.assertIn(asset.stem, graph_ids)

    def test_generated_nodes_and_edges_preserve_model(self):
        model = json.loads(MODEL.read_text())
        for graph in model['graphs']:
            expected_nodes = {n['id'] for row in graph['layers'] for n in row}
            expected_edges = [(e['from'], e['to']) for e in graph['edges']]
            for suffix, theme in [('', 'light'), ('-dark', 'dark')]:
                with self.subTest(graph=graph['id'], theme=theme):
                    tree = ET.parse(ASSETS / (graph['id'] + suffix + '.svg')).getroot()
                    self.assertEqual(tree.get('data-theme'), theme)
                    self.assertEqual({e.get('data-flow-node') for e in tree.iter() if e.get('data-flow-node')}, expected_nodes)
                    self.assertEqual([(e.get('data-flow-from'), e.get('data-flow-to')) for e in tree.iter() if e.get('data-flow-from')], expected_edges)
                    desc = tree.find('s:desc', NS).text
                    for node in [n for row in graph['layers'] for n in row]:
                        self.assertIn(node['title'], desc)
                        for detail in node.get('details', []):self.assertIn(detail, desc)
                    for edge in graph['edges']:
                        if edge.get('label'):self.assertIn(edge['label'], desc)
                    self.assertFalse(tree.findall('.//s:script', NS))
                    self.assertFalse(tree.findall('.//s:foreignObject', NS))

    def test_all_published_svgs_are_real_diagrams(self):
        for path in ASSETS.glob('*.svg'):
            with self.subTest(path=path.name):
                content = path.read_text()
                self.assertNotIn('ASCII diagram:', content)
                tree = ET.fromstring(content)
                if 'data-preset=' in content:
                    self.assertEqual(tree.get('data-theme'), 'dark' if path.stem.endswith('-dark') else 'light')
                    paint = tree.find('s:style[@id="cops-static-paint"]', NS)
                    self.assertIsNotNone(paint)
                    self.assertIn('.c-grid{fill:none;', paint.text)
                    self.assertIn('.c-security-group{fill:', paint.text)
                    self.assertIsNotNone(tree.find('s:rect[@data-cops-background="true"]', NS))

    def test_diagram_fences_replaced_without_retiring_commands(self):
        model = json.loads(MODEL.read_text())
        for item in model['replacements']:
            source = (ROOT / item['document']).read_text()
            self.assertIn(item['graph'] + '.svg', source)
            for match in re.finditer(r'^```([^\n]*)\n(.*?)^```[ \t]*$', source, re.M | re.S):
                self.assertFalse(match[2].startswith(item['starts_with']))
        source = (ROOT / 'docs/architecture/target-architecture.md').read_text()
        self.assertIn('python3 cops-os/containers/plan.py configuration.json --existing-ids occupied.json', source)

    def test_generator_is_reproducible(self):
        result = subprocess.run(['python3', str(ASSETS / 'regenerate/generate_flowcharts.py'), '--check'], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == '__main__':unittest.main(verbosity=2)
