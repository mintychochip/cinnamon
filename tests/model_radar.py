import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from scripts import model_radar as radar


class RadarTest(unittest.TestCase):
    @patch.dict('os.environ', AA_API_KEY='')
    @patch.object(radar, 'urlopen')
    def test_public_refresh(self, request):
        models = [{'release': {'slug': f'm-{i}'}, 'intelligenceIndex': i,
                   'outputSpeed': 10, 'intelligenceIndexCostPerTask': i,
                   'timeToFirstToken': 1} for i in range(11)]
        payload = json.dumps({'initialModels': models})
        html = ''.join(f'<script>self.__next_f.push({json.dumps([1, part])})</script>'
                       for part in (payload[:40], payload[40:]))
        request.return_value = io.BytesIO(html.encode())
        self.assertIn('m-0\t0\t50\t100\t50\n', radar.refresh())
        request.assert_called_once_with(radar.BOARD, timeout=30)
        request.return_value = io.BytesIO(b'<html>missing data</html>')
        with self.assertRaises(ValueError):
            radar.refresh()

    def test_ranks(self):
        rows = [('A.1', 20, 100, 1, 3), ('a-1', 19, 999, 0, 0),
                ('b', 10, 100, 2, 1), ('c', 15, 50, 3, 2),
                ('partial', 1, None, 1, 1)]
        expected = 'a-1\t100\t75\t100\t0\nb\t0\t75\t50\t100\nc\t50\t0\t0\t50\n'
        self.assertEqual(radar.snapshot(rows), expected)
        self.assertEqual(radar.snapshot(reversed(rows)), expected)
        with self.assertRaises(ValueError):
            radar.snapshot([])

    @patch.dict('os.environ', AA_API_KEY='fixture')
    @patch.object(radar, 'urlopen')
    def test_free_api(self, request):
        def page(n):
            model = {'slug': f'm-{n}',
                     'evaluations': {'artificial_analysis_intelligence_index': 32},
                     'performance_v3': {'mean_output_tokens_per_second': 62,
                                        'mean_time_to_first_token_seconds': 3.45},
                     'artificial_analysis_intelligence_index_cost': {
                         'cost_per_task': {'total_cost': 5.01}}}
            return io.StringIO(json.dumps({'data': [model], 'pagination': {
                'page': n, 'has_more': n == 1}}))
        request.side_effect = [page(1), page(2)]
        self.assertEqual(list(radar.metrics(radar.fetch())),
                         [('m-1', 32, 62, 5.01, 3.45), ('m-2', 32, 62, 5.01, 3.45)])
        self.assertTrue(request.call_args.args[0].full_url.endswith('?page=2'))


if __name__ == '__main__':
    unittest.main()
