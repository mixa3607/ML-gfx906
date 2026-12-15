#!/usr/bin/env python3
"""Run frozen requests through one resident Maya engine."""

import argparse
from collections import defaultdict
import json
import subprocess
import sys
from pathlib import Path


NO_SLOT_KEEP_ENV = {
    'MAYA_DS4_SLOT_KEEP': '0',
    'DS4_SLOT_KEEP': '0',
}


def read_until(stream, prefix):
    while True:
        line = next(stream).rstrip()
        if line.startswith('ERR '):
            raise RuntimeError(line)
        if line.startswith(prefix):
            return line


def parse_done(line):
    (
        _, generated, prompt_tokens, prompt_ms, decode_ms, finish,
        drafts_accepted, drafts_offered, reused, hits, lookups,
    ) = line.split()
    return {
        'generated': int(generated),
        'prompt_tokens': int(prompt_tokens),
        'prompt_ms': float(prompt_ms),
        'decode_ms': float(decode_ms),
        'finish': finish,
        'drafts_accepted': int(drafts_accepted),
        'drafts_offered': int(drafts_offered),
        'reused': int(reused),
        'hits': int(hits),
        'lookups': int(lookups),
    }


def parse_env_overrides(items):
    overrides = {}
    for item in items:
        key, sep, value = item.partition('=')
        if not sep or not key:
            raise ValueError(f'Invalid --env value {item!r}, expected KEY=VALUE')
        overrides[key] = value
    return overrides


def format_summary(results):
    measured = [row['done'] for row in results if row['phase'] == 'measurement']
    if not measured:
        return ''
    groups = defaultdict(list)
    for done in measured:
        groups[done['prompt_tokens']].append(done)

    def summarize(label, rows):
        pp_tok = sum(r['prompt_tokens'] for r in rows)
        pp_ms = sum(r['prompt_ms'] for r in rows)
        gen = sum(r['generated'] for r in rows)
        tg_ms = sum(r['decode_ms'] for r in rows)
        acc = sum(r['drafts_accepted'] for r in rows)
        off = sum(r['drafts_offered'] for r in rows)
        reused = sum(r['reused'] for r in rows)
        pp_tps = pp_tok / (pp_ms / 1000.0) if pp_ms > 0 else 0.0
        tg_tps = gen / (tg_ms / 1000.0) if tg_ms > 0 else 0.0
        draft = f'{acc}/{off} ({100.0 * acc / off:.1f}%)' if off > 0 else '0/0'
        return f'{label:>6}  {len(rows):>2}  {pp_tps:>9.1f}  {tg_tps:>8.1f}  {gen:>5}  {draft:>15}  {reused:>6}'

    lines = [
        'Summary (measurement, pooled tok/s):',
        f'{"pp":>6}  {"n":>2}  {"pp_tok/s":>9}  {"tg_tok/s":>8}  {"gen":>5}  {"draft_acc":>15}  {"reused":>6}',
    ]
    for pp in sorted(groups):
        lines.append(summarize(str(pp), groups[pp]))
    lines.append(summarize('TOTAL', measured))
    return '\n'.join(lines)


def run(cases, engine):
    results = []
    read_until(engine.stdout, 'READY ')
    for line in cases:
        case = json.loads(line)
        ids = ','.join(map(str, case['ids']))
        engine.stdin.write(f"GEN {case['tg']} temperature=0 spec=1 {ids}\n")
        engine.stdin.flush()
        done = parse_done(read_until(engine.stdout, 'DONE '))
        row = {'id': case['id'], 'phase': case['phase'], 'done': done}
        results.append(row)
        print(json.dumps(row), flush=True)
    engine.stdin.write('QUIT\n')
    engine.stdin.flush()
    summary = format_summary(results)
    if summary:
        print(summary, file=sys.stderr, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('cases', type=Path)
    parser.add_argument('--maya-root', type=Path, required=True)
    parser.add_argument('--config', type=Path, required=True)
    parser.add_argument('--env', action='append', default=[], metavar='KEY=VALUE',
                        help='override engine environment variable (repeatable)')
    args = parser.parse_args()

    overrides = parse_env_overrides(args.env)
    maya_root = args.maya_root.resolve()
    sys.path.insert(0, str(maya_root))
    # Import the launch settings from the external Maya checkout.
    from serve.server import child_env, engine_args  # pyright: ignore[reportMissingImports]

    cfg = json.loads(args.config.read_text())
    env = {**child_env(cfg), **NO_SLOT_KEEP_ENV, **overrides}
    with args.cases.open() as cases, subprocess.Popen(
        [cfg['exe'], '--serve', *engine_args(cfg)],
        cwd=cfg.get('cwd') or maya_root,
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    ) as engine:
        run(cases, engine)


if __name__ == '__main__':
    main()
