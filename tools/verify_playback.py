#!/usr/bin/env python3
"""Live viewer smoke check on a paused project containing known moving footage.

Uses direct SpliceKit RPC only. Plays briefly, captures the viewer, then stops
and restores the original playhead. Does not edit clips, rebuild, or relaunch.
Run with the transcript panel closed and open after editor/playback changes:
    python3 tools/verify_playback.py --start 10 --output /tmp/playback-check
A static shot, changing viewer size, or reaching the end is inconclusive, not
proof of a rendering bug. Captures are retained for visual inspection.
"""
import argparse
import hashlib
import json
from pathlib import Path
import socket
import time


def rpc(method, params=None):
    with socket.create_connection(('127.0.0.1', 9876), timeout=10) as sock:
        sock.settimeout(15)
        sock.sendall((json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': method,
                                 'params': params or {}}) + '\n').encode())
        with sock.makefile('rb') as stream:
            for line in stream:
                response = json.loads(line)
                if response.get('id') != 1:
                    continue
                result = response.get('result', {})
                if response.get('error') or result.get('error'):
                    raise RuntimeError(str(response.get('error') or result['error']))
                return result
    raise RuntimeError('Bridge closed before replying')


def evaluate(samples):
    if len(samples) < 3:
        raise RuntimeError('Need at least three viewer samples')
    if not all(s['isPlaying'] for s in samples):
        raise RuntimeError('Playback stopped or reached the end; select a longer moving shot')
    if any(b['seconds'] <= a['seconds'] for a, b in zip(samples, samples[1:])):
        raise RuntimeError('Playback time did not advance')
    if not all(s['cropped'] for s in samples):
        raise RuntimeError('Capture missed the viewer; a full-window change cannot verify video')
    if len({(s['width'], s['height']) for s in samples}) != 1:
        raise RuntimeError('Viewer resized during the check; repeat with a stable layout')
    unique = len({s['sha256'] for s in samples})
    if unique < 2:
        raise RuntimeError('Playhead advanced but viewer frames were identical. Repeat on known moving footage; this can indicate frozen video.')
    if any(a['sha256'] == b['sha256'] for a, b in zip(samples, samples[1:])):
        raise RuntimeError('Viewer stopped changing between samples; repeat on continuous moving footage')
    return {'status': 'ok', 'uniqueViewerCaptures': unique, 'samples': samples}


def verify(output, start=None, interval=1.0, call=rpc, wait=time.sleep):
    original = call('playback.getPosition')
    if original['isPlaying']:
        raise RuntimeError('Pause playback before running this check')
    output = Path(output).resolve()
    output.mkdir(parents=True, exist_ok=True)
    samples = []
    try:
        if start is not None:
            call('playback.seekToTime', {'seconds': start})
        call('playback.action', {'action': 'playRate1X'})
        for index in range(3):
            wait(interval)
            position = call('playback.getPosition')
            path = output / f'viewer-{index}.png'
            capture = call('viewer.capture', {'path': str(path)})
            samples.append({**{k: position[k] for k in ('isPlaying', 'seconds')},
                            **{k: capture[k] for k in ('width', 'height', 'cropped')},
                            'path': str(path), 'sha256': hashlib.sha256(path.read_bytes()).hexdigest()})
        return evaluate(samples)
    finally:
        # Restore even when capture or the movement assertion fails.
        try:
            call('playback.action', {'action': 'stopPlaying'})
        finally:
            call('playback.seekToTime', {'seconds': original['seconds']})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--start', type=float)
    args = parser.parse_args()
    try:
        result = verify(args.output, args.start)
    except (OSError, RuntimeError, KeyError) as error:
        result = {'status': 'failed', 'error': str(error)}
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))
    return 0 if result['status'] == 'ok' else 1


if __name__ == '__main__':
    raise SystemExit(main())
