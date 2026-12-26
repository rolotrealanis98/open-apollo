"""tools/plugin-mapper: what is mapped again, how the index changes, what the user sees."""
import importlib.util
import io
import json
import sys
import types
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / 'tools/plugin-mapper/plugin_mapper'
spec = importlib.util.spec_from_file_location('plugin_mapper_main', PKG / '__main__.py')
mapper = importlib.util.module_from_spec(spec)
sys.modules['plugin_mapper_main'] = mapper
spec.loader.exec_module(mapper)


def key(dll='a' * 64, sdk='s' * 64, entry=None):
    return mapper.cache_key(dll, sdk, entry or {'family': 'generic', 'latency_samples': 12})


def test_the_plugin_s_own_latency_comes_before_the_listed_one():
    assert mapper.choose_latency(55, 0) == (55, 'plugin')
    assert mapper.choose_latency(0, 55) == (0, 'plugin')
    assert mapper.choose_latency(None, 110) == (110, 'known_good')
    assert mapper.choose_latency(None, None) == (None, 'unknown')


def test_a_plugin_the_vstmain_facts_name_goes_to_that_generator(monkeypatch):
    pytest.importorskip('pefile')       # the discovery modules' own requirements (tools/plugin-mapper/requirements.txt)
    pytest.importorskip('capstone')
    monkeypatch.setattr(sys, 'path', sys.path[:])                        # facts_family adds the discovery directory
    assert mapper.facts_family('UAD Ocean Way Studios') == 'vstmain'
    assert mapper.facts_family('UAD Oxford SuprEsser DS') == 'vstmain'
    assert mapper.facts_family('UAD AMS Neve DFC Channel Strip') is None     # hand-written JUCE facts: its structure decides


def test_juce_and_sonnox_plugins_answer_the_latency_query_too(monkeypatch):
    pytest.importorskip('unicorn')      # run_profile imports the emulator (tools/plugin-mapper/requirements.txt)
    monkeypatch.syspath_prepend(str(PKG / 'executor'))
    import run_profile

    class Handler:                      # a CUADPlugCallbackHandler whose slot 4 answers 22
        handler = 0x1000
        calls = []

        def rq(self, address):
            return {0x1000: 0x2000, 0x2000 + run_profile.HANDLER_LATENCY: 0x3000}[address]

        def call(self, function, *args):
            self.calls.append((function, args))
            return 22

    juce = dict(framework='DSPAudioProcessor', dspap=dict(vstmain=dict(interface_version=0x67)))
    assert run_profile.reported_latency(Handler(), juce) == 22
    assert run_profile.reported_latency(Handler(), dict(framework='DSPAudioProcessor', dspap={})) == 22
    assert run_profile.reported_latency(Handler(), dict(framework='VST2IUADPlug')) == 22
    older = dict(framework='DSPAudioProcessor', dspap=dict(vstmain=dict(interface_version=0x66)))
    assert run_profile.reported_latency(Handler(), older) is None          # slot 4 is its start-up there
    oldest = dict(framework='DSPAudioProcessor', dspap=dict(vstmain=dict(interface_version=0x65)))
    assert run_profile.reported_latency(Handler(), oldest) is None         # older still: not asked
    assert run_profile.reported_latency(Handler(), dict(framework='Softube')) is None


class MissingModule:
    """An import hook: vstmain_profiles fails as it does when the module `name` it imports is not installed."""

    def __init__(self, name):
        self.name = name

    def find_spec(self, fullname, path=None, target=None):
        if fullname == 'vstmain_profiles':
            raise ModuleNotFoundError(f"No module named '{self.name}'", name=self.name)


def test_only_a_missing_requirement_leaves_the_facts_family_undecided(monkeypatch):
    monkeypatch.setattr(sys, 'path', sys.path[:])
    for missing in ('capstone', 'capstone.x86', 'pefile'):
        with monkeypatch.context() as patch:
            patch.delitem(sys.modules, 'vstmain_profiles', raising=False)
            patch.setattr(sys, 'meta_path', [MissingModule(missing)] + sys.meta_path)
            assert mapper.facts_family('UAD Ocean Way Studios') is None
    with monkeypatch.context() as patch:                                # another module missing: a fault
        patch.delitem(sys.modules, 'vstmain_profiles', raising=False)
        patch.setattr(sys, 'meta_path', [MissingModule('some_other_module')] + sys.meta_path)
        with pytest.raises(ModuleNotFoundError, match='some_other_module'):
            mapper.facts_family('UAD Ocean Way Studios')
    monkeypatch.setitem(sys.modules, 'vstmain_profiles', types.ModuleType('vstmain_profiles'))
    with pytest.raises(ImportError, match='KNOWN'):                     # there, but without its facts: a fault
        mapper.facts_family('UAD Ocean Way Studios')

    def fault(name):
        raise ValueError('a fault in vstmain_profiles')
    broken = types.ModuleType('vstmain_profiles')
    broken.__getattr__ = fault
    monkeypatch.setitem(sys.modules, 'vstmain_profiles', broken)
    with pytest.raises(ValueError, match='a fault'):                    # not swallowed: the run stops where it is
        mapper.facts_family('UAD Ocean Way Studios')
    known = types.ModuleType('vstmain_profiles')
    known.KNOWN = {'UAD Ocean Way Studios': {}}
    monkeypatch.setitem(sys.modules, 'vstmain_profiles', known)
    assert mapper.facts_family('UAD Ocean Way Studios') == 'vstmain' and mapper.facts_family('UAD X') is None


def test_a_map_is_current_until_one_of_its_inputs_changes(tmp_path):
    k = key()
    (tmp_path / 'x-mono-runtime-bundle.json').write_text('{}')
    (tmp_path / 'x-stereo-runtime-bundle.json').write_text('{}')
    index = mapper.load_index(tmp_path)
    index['bundles'] = [dict(name='UAD X', layout=lay, file=f'x-{lay}-runtime-bundle.json', key=k)
                        for lay in ('mono', 'stereo')]
    assert mapper.cached(index, tmp_path, 'UAD X', k) == 'built'
    assert mapper.cached(index, tmp_path, 'UAD X', key(dll='b' * 64)) is None           # DLL updated
    assert mapper.cached(index, tmp_path, 'UAD X', key(sdk='t' * 64)) is None           # UAD2SDK updated
    assert mapper.cached(index, tmp_path, 'UAD X', key(entry={'family': 'generic', 'latency_samples': 30})) is None
    assert key()['mapper'] == mapper.MAPPER_VERSION
    (tmp_path / 'x-stereo-runtime-bundle.json').unlink()
    assert mapper.cached(index, tmp_path, 'UAD X', k) is None                            # a map went missing
    assert mapper.cached(index, tmp_path, 'UAD Y', k) is None                            # never mapped


def test_a_failure_is_not_retried_with_the_same_inputs(tmp_path):
    index = mapper.load_index(tmp_path)
    index['failures']['UAD X'] = dict(key=key(), reasons={'mono': 'execution failed'})
    assert mapper.cached(index, tmp_path, 'UAD X', key()) == 'failed'
    assert mapper.cached(index, tmp_path, 'UAD X', key(), retry_failures=True) is None
    assert mapper.cached(index, tmp_path, 'UAD X', key(dll='c' * 64)) is None


def test_v1_index_is_mapped_again(tmp_path):
    (tmp_path / 'index.json').write_text(json.dumps(dict(
        schema='open-apollo-plugin-bundles/1', bundles=[dict(name='UAD X', layout='mono', file='x.json')], failures={'UAD Y': 'x'})))
    index = mapper.load_index(tmp_path)
    assert index['bundles'] == [] and index['failures'] == {}


def test_merge_replaces_one_plugin_only():
    index = dict(schema=mapper.INDEX_SCHEMA, bundles=[
        dict(name='UAD X', layout='mono', file='x-mono'), dict(name='UAD X', layout='stereo', file='x-stereo'),
        dict(name='UAD Y', layout='mono', file='y-mono')],
        failures={'UAD X': dict(key=None, reasons={'stereo': 'old'})}, mono_only=['UAD X'],
        waiting_for_licence=['UAD X', 'UAD Z'])
    result = dict(name='UAD X', key=key(), built=[dict(name='UAD X', layout='mono', file='x-mono', key=key())],
                  failures={'stereo': 'execution failed'}, mono_only=False)
    merged = mapper.merge(index, result)
    assert [(b['name'], b['layout']) for b in merged['bundles']] == [('UAD Y', 'mono'), ('UAD X', 'mono')]
    assert merged['failures'] == {'UAD X': dict(key=key(), reasons={'stereo': 'execution failed'})}
    assert merged['mono_only'] == [] and merged['waiting_for_licence'] == ['UAD Z']


class Clock:
    def __init__(self):
        self.t = 0.0

    def __call__(self):
        return self.t


def test_progress_lines_count_eta_and_markers(tmp_path):
    out, clock = io.StringIO(), Clock()
    p = mapper.Progress(tmp_path, total=4, workers=2, markers=True, stream=out, clock=clock)
    p.finish('UAD Cached', 'cached')
    p.start('UAD A')
    p.start('UAD B')
    clock.t = 40
    p.finish('UAD A', 'mapped')
    clock.t = 50
    p.heartbeat()
    lines = out.getvalue().splitlines()
    assert lines[0] == '1/4: UAD Cached: already mapped'
    assert lines[1].startswith('::progress plugins 1 4 ')
    assert 'Mapping 2/4: UAD A (mono, stereo)…' in lines
    assert any(l.startswith('2/4: UAD A: done 40.0 s · ~') for l in lines)
    assert any(l.startswith('Still mapping UAD B (50 s) · 2/4 done') for l in lines)
    markers = [l.split() for l in lines if l.startswith('::progress')]
    assert all(m[2].isdigit() and m[3] == '4' and m[4].lstrip('-').isdigit() for m in markers)
    state = json.loads((tmp_path / 'progress.json').read_text())
    assert state['done'] == 2 and state['total'] == 4 and state['running'] == ['UAD B'] and state['cached'] == 1
    # ETA: B has ~0 s of its 40 s left (10% floor = 4 s), one more queued at 40 s, over 2 workers.
    assert state['eta_seconds'] == int((4 + 40) / 2)


def test_eta_unknown_before_the_first_map_and_human_text():
    p = mapper.Progress('/nonexistent', total=3, workers=2, stream=io.StringIO())
    assert p.eta() is None and p.human(None) == 'estimating time left'
    assert p.human(30) == '~30 s left' and p.human(600) == '~10 min left'


def test_workers_default_to_cores_minus_one(monkeypatch):
    monkeypatch.delenv('OA_PLUGIN_MAP_WORKERS', raising=False)
    monkeypatch.setattr(mapper.os, 'cpu_count', lambda: 12)
    assert mapper.default_workers() == 11
    monkeypatch.setattr(mapper.os, 'cpu_count', lambda: 1)
    assert mapper.default_workers() == 1
    monkeypatch.setenv('OA_PLUGIN_MAP_WORKERS', '3')
    assert mapper.default_workers() == 3


def test_authorized_file_and_all(tmp_path):
    f = tmp_path / 'names'
    f.write_text('UAD A\n\nUAD B\n')
    assert mapper.authorized_set(str(f)) == {'UAD A', 'UAD B'}
    assert mapper.authorized_set('all') is None


def test_stage_copies_what_mapping_reads(tmp_path):
    root = tmp_path / 'win'
    dlls = root / 'Program Files/Universal Audio/Powered Plugins/UAD-2 Powered Plugins'
    dlls.mkdir(parents=True)
    (root / 'Windows/System32').mkdir(parents=True)
    (root / 'Windows/System32/UAD2SDK.dll').write_bytes(b'sdk')
    names = [e['name'] for e in json.loads(mapper.KNOWN_GOOD.read_text())['plugins']][:2]
    for n in names + ['UAD Not On The List']:
        (dlls / f'{n}.dll').write_bytes(n.encode())
    to = tmp_path / 'staged'
    assert mapper.stage(['--from', str(root), '--to', str(to)]) == 0
    staged = sorted(p.stem for p in (to / 'Program Files/Universal Audio/Powered Plugins/UAD-2 Powered Plugins').glob('*.dll'))
    assert staged == sorted(names)
    assert (to / 'Windows/System32/UAD2SDK.dll').read_bytes() == b'sdk'
    (dlls / f'{names[0]}.dll').unlink()   # uninstalled since
    assert mapper.stage(['--from', str(root), '--to', str(to)]) == 0
    assert not (to / f'Program Files/Universal Audio/Powered Plugins/UAD-2 Powered Plugins/{names[0]}.dll').exists()


CALLS = None


def _fake_learn(path, changes):
    """Stands in for tables.learn_bundle in the mapper's forked workers (reports through a file)."""
    import table_capture
    with open(CALLS, 'a') as f:
        f.write(path.name + '\n')
    digest = mapper.sha(path)
    if 'refused' in path.name:
        return dict(bundle_sha256=digest, status='refused', reason='block 0x5 depends on two continuous controls')
    table_capture.write(table_capture.sidecar_path(path), dict(bundle_sha256=digest, gate={'status': 'pass'}), [1])
    return dict(bundle_sha256=digest, status='pass', bytes=1, changes=changes, seconds=0)


def test_tables_are_learned_once_per_bundle_and_refusals_recorded(tmp_path, monkeypatch):
    global CALLS
    sys.path.insert(0, str(PKG / 'executor'))
    calls = CALLS = tmp_path / 'calls'
    monkeypatch.setattr(mapper, '_learn_tables', _fake_learn)
    files = ['x-mono-runtime-bundle.json', 'refused-mono-runtime-bundle.json']
    for file in files:
        (tmp_path / file).write_text('{}')
    index = mapper.load_index(tmp_path)
    index.update(uad_sdk=str(tmp_path / 'UAD2SDK.dll'),
                 bundles=[dict(name=f'UAD {f[0]}', layout='mono', file=f) for f in files])
    mapper.save(tmp_path / mapper.INDEX, index)

    def run(*extra):
        assert mapper.main(['tables', '--out', str(tmp_path), '--workers', '2', '--changes', '10', *extra]) == 0
        return mapper.load_index(tmp_path)['tables'], sorted(calls.read_text().split()) if calls.exists() else []
    tables, learned = run()
    assert tables[files[0]]['status'] == 'pass' and (tmp_path / (files[0] + '.tables')).is_file()
    assert tables[files[1]] == dict(bundle_sha256=mapper.sha(tmp_path / files[1]), status='refused',
                                    reason='block 0x5 depends on two continuous controls')
    calls.unlink()
    assert run()[1] == []                                          # current tables, same refusal: nothing to do
    assert run('--retry-failures')[1] == [files[1]]
    calls.unlink()
    (tmp_path / files[0]).write_text('{"rebuilt": true}')
    assert run()[1] == [files[0]]                                  # a rebuilt bundle is learned again
