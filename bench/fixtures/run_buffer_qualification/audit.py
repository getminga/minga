#!/usr/bin/env python3
"""Independent source/version/ACK audit for both real frontends."""
import collections
import datetime
import hashlib
import json
import pathlib
import re
import sys


def sha(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024*1024), b''):
            h.update(chunk)
    return h.hexdigest()


def load(path):
    return json.loads(path.read_text())


def main(case, rows, seconds, scenario):
    r = load(case/'result.json')
    coverage = load(case/'coverage.json')  # Unchanged Linux telemetry audit, run first.
    start = load(case/'startup-ready.json')
    unwrapped = load(case/'unwrapped-ready.json')
    final = load(case/'final-ready.json')
    logs = (case/'data/minga/minga.log').read_text(errors='replace')
    launcher = (case/'launcher.log').read_text(errors='replace')
    writes_per_writer = 30 * seconds
    seed = [f'run row {n}\n' for n in range(rows)]
    seed_bytes = ''.join(seed).encode()
    evict_rows = min(10000, rows//5)
    per_block = (rows-evict_rows)//21
    mid, evict_at = 5*per_block-1, 9*per_block
    def written(writer):
        return ''.join(f'{writer} {n} a\n{writer} {n} b\n{writer} {n} c\n' for n in range(writes_per_writer))
    evicted = evict_rows if scenario == 'E' else 0
    expected = (''.join(seed)+written('end') if scenario == 'A' else ''.join(seed[:mid])+written('mid')+''.join(seed[mid:evict_at])+''.join(seed[evict_at+evicted:])+written('end')).encode()
    counts = {'end': writes_per_writer}
    if scenario != 'A': counts['mid'] = writes_per_writer
    if scenario == 'E': counts['evict'] = 1
    versions = list(range(1, sum(counts.values())+1))
    ordered = sorted(r['consumed_versions'], key=lambda x:x['at_us'])
    consumed = [v for x in ordered for v in range(x['version']-x['count']+1, x['version']+1)]
    written_versions = [x['version'] for x in r['writer_versions']]
    git_errors = [l for l in (logs+'\n'+launcher).splitlines() if re.search(r'Minga\.Git\.Tracker terminating|Git\.Stub.*(error|lookup)|table identifier does not refer to an existing ETS table', l, re.I)]
    recovery = [l for l in logs.splitlines() if re.search(r'exhausted stale-buffer|StaleBufferError|Renderer frame .* dropped|stale.buffer retr', l, re.I)]
    diagnostics = {p.name:p.stat().st_size for p in case.glob('*ready.json')}
    ready_wall = datetime.datetime.fromtimestamp((case/'startup-ready.json').stat().st_mtime, datetime.timezone.utc)
    final_wall = datetime.datetime.fromtimestamp((case/'final-ready.json').stat().st_mtime, datetime.timezone.utc)
    measured_wall = ready_wall+datetime.timedelta(microseconds=r['measurement_started_us']-start['ready_at_us'])
    stalls = [l for l in logs.splitlines() if 'stall detected' in l]
    measured_stalls = [l for l in stalls if measured_wall <= datetime.datetime.fromisoformat(l.split(' warning:')[0]) <= final_wall]
    checks = {
        'exit_zero': (case/'exit-status.txt').read_text().strip()=='0',
        'exact_workload': r['writer_counts']==counts and r['seconds']==seconds and r['hz']==30 and r['line_count_before']==rows+1 and r['line_count_after']==rows+1+3*writes_per_writer*(1 if scenario=='A' else 2)-evicted and r['evicted_rows']==evicted and r['decoration_folds']==(0 if scenario=='A' else 20),
        'exact_initial_bytes': (case/'initial.txt').read_bytes()==seed_bytes,
        'exact_final_bytes': (case/'final.txt').read_bytes()==(case/'expected.txt').read_bytes()==expected and r['exact_final_bytes'],
        'exact_chronological_delta_coverage': coverage['exact_consumed_version_coverage'] and consumed==written_versions==versions,
        'matched_ack_coverage': coverage['emitted_frames']>0 and coverage['emitted_frames']==coverage['acknowledged_frames']==r['frames_acknowledged'] and not coverage['unacknowledged_or_unmatched'] and not coverage['ack_without_emit'],
        'ack_bytes_exact': sum(x['bytes'] for x in r['ack_frames'])==coverage['measured_bytes']==r['all_prepared_bytes'],
        'startup_exact_ack_resident_idle': coverage['startup_matched_ack'] and start['resident'] and start['idle'] and start['acknowledged_version']==start['observed_version']==start['source_version']==0 and start['pending_deltas']==0 and start['hydration'] is None and unwrapped['resident'] and unwrapped['idle'] and unwrapped['wrap'] is False,
        'final_exact_ack_resident_idle': coverage['final_matched_ack'] and final['resident'] and final['idle'] and final['acknowledged_version']==final['observed_version']==final['source_version']==len(versions) and final['change_sequence']==len(versions) and final['pending_deltas']==0 and final['hydration'] is None,
        'held_viewport': r['viewport_held'] and r['viewport_before']==r['viewport_after']==start['viewport']==final['viewport'],
        'no_measured_faults': coverage['measured_faults']==coverage['measured_keyframes']==r['full_hydrations']==r['resets']==r['writer_retries']==r['pipeline_exceptions']==0 and not recovery and not measured_stalls,
        'no_git_errors': not git_errors,
        'bounded_diagnostics': max(diagnostics.values())<=4097,
        # Small E is a harness smoke; full scale applies the ticket latency threshold.
        'frame_p95_gate': rows != 50000 or r['frame_us']['p95']<16000,
    }
    if r['frontend'] == 'gui':
        native_start = load(case/'native-startup.json')
        native_final = load(case/'native-final-geometry.json')
        measured_grid = load(case/'native-measured-grid.json')
        port = load(case/'native-port.json')
        ready = load(case/'native-ready.json')
        offline = load(case/'offline-preflight.json')
        pane = native_final['driver']['held_pane']
        before = native_start['driver']['after']
        after = native_final['driver']['placement']
        committed = pane.get('committed', {})
        identity = load(case/'native-external-identity.json')
        checks.update({
            'real_native_port': r['frontend']=='gui' and r['native_frontend']=='macos' and port['port_mode']=='spawn' and port['pid']==ready['native_pid']==before['pid']==after['pid'],
            'background_before_after': before['active'] is False and after['active'] is False and before['activation_policy']==after['activation_policy']=='prohibited' and all(w['level']<0 and not w['in_front_of_frontmost'] for p in (before,after) for w in p['windows']),
            'offline_preflight': offline['ip_loopback_tcp_udp_denied'] and offline['private_unix_socket_works'],
            'exit_and_cleanup': (case/'exit-status.txt').read_text().strip()=='0' and load(case/'cleanup.json')['owned_processes_stopped'],
            'actual_native_pane': pane['windowId']==native_final['held_window_id'] and pane['store'] in ('resident','residentWrapped') and pane['active'] is False and pane['viewport']['rows']>0 and pane['viewport']['cols']>0 and native_final['driver']['presented_frame_seq']>=final['ack_seq'] and ('anchorTop' not in committed or committed['anchorTop']==final['viewport']),
            'no_measured_grid_change': measured_grid['before']==measured_grid['after']==native_final['final_grid'] and measured_grid['measured_grid_changes']==0,
            'exact_owned_pid': identity['state']=='verified' and identity['identity']['pid']==port['pid'] and identity['identity']['executable']==port['executable'],
            'native_viewport_matches': native_final['beam_viewport']['top']==final['viewport'],
        })
    else:
        checks['real_tui'] = r['frontend']=='tui'
        # The historical Linux full-scale receipt used this stricter bound.
        # The scaled readiness probe recorded the queue without gating on it.
        if rows == 50000:
            checks['bounded_editor_mailbox'] = r['editor_queue']['max']<=1
    result = {'all_checks_pass': all(checks.values()), 'checks': checks, 'scenario': scenario,
              'source_rows': rows, 'seconds': seconds, 'provenance': load(case/'provenance.json'),
              'coverage': coverage, 'metrics': {k:v for k,v in r.items() if k not in ('writer_versions','consumed_versions','ack_frames')},
              'consumption_batch_sizes': dict(collections.Counter(x['count'] for x in ordered)),
              'artifacts_sha256': {p.name:sha(p) for p in case.iterdir() if p.is_file() and p.name!='qualification.json'} | {'data/minga/minga.log':sha(case/'data/minga/minga.log')}}
    with (case/'qualification.json').open('x') as f:
        json.dump(result,f,indent=2); f.write('\n')
    print(json.dumps(checks))
    return result['all_checks_pass']


if __name__ == '__main__':
    case, rows, seconds, scenario = sys.argv[1:]
    sys.exit(0 if main(pathlib.Path(case), int(rows), int(seconds), scenario) else 1)
