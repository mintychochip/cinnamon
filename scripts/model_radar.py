"""Build the offline model-picker percentiles from Artificial Analysis V2."""
import json
import math
import os
from pathlib import Path
import re
from urllib.request import Request, urlopen

URL = 'https://artificialanalysis.ai/api/v2/language/models/free'
BOARD = 'https://artificialanalysis.ai/leaderboards/models'
OUTPUT = Path(__file__).resolve().parents[1] / 'src/ui/model_radar.tsv'


def fetch():
    headers = {'x-api-key': os.environ['AA_API_KEY']}
    page = 1
    while True:
        with urlopen(Request(f'{URL}?page={page}', headers=headers), timeout=30) as response:
            result = json.load(response)
        pagination = result['pagination']
        if pagination['page'] != page or not result['data']:
            raise ValueError('Incomplete Artificial Analysis response')
        yield from result['data']
        if not pagination['has_more']:
            return
        page += 1


def metrics(rows):
    for row in rows:
        perf = row['performance_v3'] or {}
        cost = row['artificial_analysis_intelligence_index_cost'] or {}
        yield (row['slug'], row['evaluations']['artificial_analysis_intelligence_index'],
               perf.get('mean_output_tokens_per_second'),
               (cost.get('cost_per_task') or {}).get('total_cost'),
               perf.get('mean_time_to_first_token_seconds'))


def public_metrics():
    with urlopen(BOARD, timeout=30) as response:
        html = response.read().decode('utf-8')
    # The leaderboard streams its initialModels array across Next.js chunks.
    # Decode data only, never evaluate scripts from the page.
    chunks = re.findall(r'self\.__next_f\.push\((\[1,.*?\])\)</script>', html, re.S)
    payload = ''.join(json.loads(chunk)[1] for chunk in chunks)
    _, marker, tail = payload.partition('"initialModels":')
    if not marker:
        raise ValueError('Artificial Analysis leaderboard data not found')
    rows, _ = json.JSONDecoder().raw_decode(tail.lstrip())
    for row in rows:
        yield (row['release']['slug'], row['intelligenceIndex'], row.get('outputSpeed'),
               row.get('intelligenceIndexCostPerTask'), row.get('timeToFirstToken'))


def snapshot(rows):
    # Keep one complete configuration per release: highest intelligence,
    # then throughput, then lower cost and latency. Never mix configurations.
    models = {}
    for slug, intelligence, speed, cost, latency in rows:
        if not all(type(v) in (float, int) and math.isfinite(v) and v >= 0
                   for v in (intelligence, speed, cost, latency)):
            continue
        key = slug.lower().replace('.', '-')
        if not re.fullmatch(r'[a-z0-9_-]+', key):
            continue
        models[key] = max(models.get(key, ()), (intelligence, speed, -cost, -latency))
    if len(models) < 2:
        raise ValueError('Not enough complete models to rank')
    ranks = []
    for axis in zip(*models.values()):
        # Ties share the midpoint of the occupied ranks.
        ranks.append({v: round(100 * (sum(x < v for x in axis) + (axis.count(v)-1)/2)
                               / (len(axis)-1)) for v in set(axis)})
    return ''.join(key + ''.join(f'\t{rank[v]}' for rank, v in zip(ranks, values)) + '\n'
                   for key, values in sorted(models.items()))


def refresh():
    if os.environ.get('AA_API_KEY'):
        print('Source: Artificial Analysis API')
        data = snapshot(metrics(fetch()))
    else:
        print('Source: Artificial Analysis public leaderboard')
        data = snapshot(public_metrics())
    if data.count('\n') < 10:
        raise ValueError('Refusing to publish an unexpectedly small leaderboard')
    return data


if __name__ == '__main__':
    data = refresh()
    OUTPUT.write_text(data, encoding='ascii')
    print(f'Ranked {len(data.splitlines())} models')
