#!/usr/bin/env python3
"""Inspect/resize only this debug app's private minga-drive JSON socket."""
import argparse
import json
import os
import socket
import sys
import time

LIMIT = 4096

class DriverError(RuntimeError):
    pass


def connect(path, pid):
    deadline = time.monotonic() + 2.0
    while True:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(0.25)
        try:
            sock.connect(path)
        except OSError:
            sock.close()
            if time.monotonic() >= deadline:
                raise DriverError('private driver socket did not open')
            time.sleep(0.05)  # Only socket creation, never production state polling.
            continue
        # Darwin LOCAL_PEERPID identifies the process on this connected socket.
        if sock.getsockopt(0, 0x002) != pid:
            sock.close()
            raise DriverError('driver peer does not match the BEAM-owned native port')
        return sock


def send(sock, reader, action, **fields):
    sock.settimeout(4.5 if action == 'waitFrame' else 2.0)
    sock.sendall((json.dumps(dict(action=action, **fields)) + '\n').encode())
    line = reader.readline(65537)
    if not line or len(line) > 65536 or not line.endswith(b'\n'):
        raise DriverError('missing or oversized driver reply')
    reply = json.loads(line)
    if reply.get('ok') is not True:
        raise DriverError(f'{action} rejected by private driver')
    return reply


def placement(reply, pid):
    if reply.get('pid') != pid or reply.get('active') is not False or reply.get('activationPolicy') != 'prohibited':
        raise DriverError('native app is not in prohibited/background activation policy')
    windows = reply.get('windows', [])
    if not windows or any(w.get('inFrontOfFrontmost') or w.get('level', 0) >= 0 for w in windows):
        raise DriverError('native window not safely parked behind other apps')
    # Do not retain the frontmost app's PID/bundle identity or window positions.
    return {'pid': pid, 'active': False, 'activation_policy': 'prohibited', 'windows': [{'width_points': w['frame'][2], 'height_points': w['frame'][3], 'level': w['level'], 'key': w['key'], 'on_screen_fraction': w['onScreenFraction'], 'in_front_of_frontmost': w['inFrontOfFrontmost']} for w in windows]}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('phase', choices=['before', 'after'])
    parser.add_argument('socket')
    parser.add_argument('pid', type=int)
    parser.add_argument('--cols', type=int)
    parser.add_argument('--rows', type=int)
    parser.add_argument('--size', default='auto', help='auto, unchanged, or width,height in AppKit points')
    parser.add_argument('--window-id', type=int)
    args = parser.parse_args()
    if sys.platform != 'darwin':
        raise DriverError('native driver probe is macOS-only')
    with connect(args.socket, args.pid) as sock, sock.makefile('rb') as reader:
        before = placement(send(sock, reader, 'placement'), args.pid)
        if args.phase == 'before':
            size = None
            reason = 'unchanged requested'
            if args.size == 'auto':
                reason = 'already comparable or no safe single-window estimate'
                if len(before['windows']) == 1 and args.cols and args.rows and (abs(args.cols - 160) > 10 or abs(args.rows - 50) > 5):
                    w = before['windows'][0]
                    guess = (round(w['width_points'] * 160 / args.cols), round(w['height_points'] * 50 / args.rows))
                    if 200 <= guess[0] <= 2400 and 150 <= guess[1] <= 1600:
                        size, reason = guess, 'approximate from observed ready grid and parked window points'
                    else:
                        reason = 'auto estimate outside conservative window-size bounds; record actual grid'
            elif args.size != 'unchanged':
                size = tuple(map(int, args.size.split(',')))
                if len(size) != 2 or not (200 <= size[0] <= 2400 and 150 <= size[1] <= 1600) or len(before['windows']) != 1:
                    raise DriverError('explicit size requires one parked window and safe point dimensions')
                reason = 'explicit AppKit content points'
            sized = None
            if size is not None:
                resized = send(sock, reader, 'resize', width=size[0], height=size[1])
                sized = {'width_points': resized['width'], 'height_points': resized['height']}
            # Existing minga-drive presentation barrier, outside the measured workload.
            presented = send(sock, reader, 'waitFrame', timeoutMs=3000, quietMs=150)
            after = placement(send(sock, reader, 'placement'), args.pid)
            result = {'before': before, 'after': after, 'resize_requested_points': size, 'resize_reply': sized, 'size_reason': reason, 'wait_frame': {k: presented[k] for k in ('frameSeq', 'inputSeq', 'waitedMs')}}
        else:
            # The shared workload already recorded its final committed ACK and detached telemetry.
            # This presentation barrier is post-measurement, not an extra measured frame.
            send(sock, reader, 'waitFrame', timeoutMs=3000, quietMs=150)
            summary = send(sock, reader, 'captureSummary')['editor']
            panes = [p for p in summary.get('panes', []) if p['windowId'] == args.window_id]
            if summary.get('presented') is not True or len(panes) != 1:
                raise DriverError('held run pane not found in actual native presented frame')
            pane = panes[0]
            keys = ('windowId', 'active', 'store', 'viewport', 'originRank', 'topRank', 'localOffsetRows', 'committed')
            result = {'placement': placement(send(sock, reader, 'placement'), args.pid), 'presented_frame_seq': summary['frameSeq'], 'held_pane': {k: pane[k] for k in keys if k in pane}}
        data = json.dumps(result, separators=(',', ':'))
        if len(data.encode()) > LIMIT:
            raise DriverError('driver diagnostic budget exceeded')
        print(data)


if __name__ == '__main__':
    try:
        main()
    except (DriverError, OSError, ValueError, KeyError) as e:
        print(json.dumps({'error': type(e).__name__, 'detail': str(e)[:240]}), file=sys.stderr)
        sys.exit(1)
