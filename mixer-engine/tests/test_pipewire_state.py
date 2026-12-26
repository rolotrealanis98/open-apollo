"""Settings › PIPEWIRE: /openapollo/pipewire/* from a synthetic pw-dump
(tests/fixtures/pipewire_dump.json) and pw-metadata writes."""

import copy
import json
from pathlib import Path
from unittest.mock import Mock

import pipewire_state as pw
import pytest
from fake_hw_daemon import FixturePipeWire
from protocol import Command
from state_tree import StateTree
from ua_mixer_daemon import RUNTIME_PROPERTIES, MixerClient, MixerDaemon

DUMP = json.loads((Path(__file__).parent / "fixtures" /
                   "pipewire_dump.json").read_text())

TOP = """\
S   ID  QUANT   RATE    WAIT    BUSY   W/Q   B/Q  ERR FORMAT           NAME
C  101      0      0    ---     ---   ---   ---     0                  alsa_input.pci-test.pro-input-0
S   ID  QUANT   RATE    WAIT    BUSY   W/Q   B/Q  ERR FORMAT           NAME
R  101    512  48000  21.3us   9.6us  0.02  0.01    3   S32LE 22 48000 alsa_input.pci-test.pro-input-0
R  100      0      0   0.0us   0.0us  ???   ???     1   S32LE 24 48000  + alsa_output.pci-test.pro-output-0
R  140      0      0   0.0us   0.0us  ???   ???     7   S16LE 2 44100 alsa_output.pci-other.analog-stereo
"""


def state(objs=None, top=""):
    fake = FixturePipeWire(copy.deepcopy(DUMP if objs is None else objs))
    calls = []
    fake.log = calls.append
    run = (lambda cmd, env: top if cmd[0] == "pw-top" else fake.run(cmd, env))
    s = pw.PipeWireState(run=run, locate=lambda card: ({}, "pipewire (4242)"))
    return s, calls


def test_fixture_lists_the_apollo_nodes_and_their_streams():
    s, _ = state()
    v = s.poll()
    nodes = json.loads(v["Nodes"])
    # the ALSA nodes first; the other card is not the Apollo's
    assert [n["name"] for n in nodes] == [
        "alsa_output.pci-test.pro-output-0", "alsa_input.pci-test.pro-input-0",
        "apollo_mic_1", "apollo_monitor"]
    assert nodes[0] == {"id": 100, "name": "alsa_output.pci-test.pro-output-0",
                        "description": "Apollo Test Pro", "class": "Audio/Sink",
                        "state": "running", "channels": 24, "rate": 0,
                        "quantum": 0}
    assert (nodes[2]["channels"], nodes[3]["quantum"]) == (1, 256)
    streams = json.loads(v["Streams"])
    # two links of one loopback make one row; the other app is left out
    assert [(x["app"], x["direction"], x["target"], x["pid"]) for x in streams] == [
        ("Test Mic 1", "capture", "Apollo Test Pro", 0),
        ("Test Monitor L/R", "playback", "Apollo Test Pro", 0),
        ("Test Player", "playback", "Test Monitor L/R", 4242)]
    assert (v["Available"], v["Rate"], v["Quantum"], v["MinQuantum"],
            v["MaxQuantum"], v["ForceQuantum"], v["Xruns"], v["Owner"]) == (
        True, 48000, 1024, 32, 2048, 0, 0, "pipewire (4242)")
    assert json.loads(v["AllowedRates"]) == [44100, 48000, 96000]


def test_pw_top_gives_the_running_quantum_and_xruns():
    rows = pw.parse_top(TOP)
    assert rows[101] == {"quantum": 512, "rate": 48000, "err": 3}
    assert rows[100]["rate"] == 48000       # from FORMAT while RATE is 0
    s, _ = state(top=TOP)
    v = s.poll()
    # the output node follows its driver (the input); the other card's
    # xruns are not counted
    assert (v["Quantum"], v["Xruns"]) == (512, 4)
    assert json.loads(v["Nodes"])[1]["quantum"] == 512


def test_without_pipewire_nothing_is_available():
    s = pw.PipeWireState(run=lambda cmd, env: None,
                         locate=lambda card: ({}, ""))
    v = s.poll()
    assert (v["Available"], v["Nodes"], v["Streams"], v["Quantum"]) == (
        False, "[]", "[]", 0)
    assert s.force("ForceQuantum", 256) is None
    # no socket, no owner: not even pw-dump runs
    s = pw.PipeWireState(run=Mock(), locate=lambda card: (None, ""))
    assert not s.poll()["Available"] and not s.run.called


def test_force_quantum_and_rate_go_through_pw_metadata():
    s, calls = state()
    s.poll()
    assert s.force("ForceQuantum", 256) == {"ForceQuantum": 256, "Quantum": 256}
    assert calls == [{"hw": "pw-metadata", "args": ["clock.force-quantum", "256"]}]
    assert s.poll()["ForceQuantum"] == 256      # the fixture took it
    for bad in (300, 16, 32, 4096, True, "x", 256.5):
        assert s.force("ForceQuantum", bad) is None, bad
    assert s.force("ForceQuantum", "0") == {"ForceQuantum": 0}
    assert s.force("ForceRate", 96000.0) == {"ForceRate": 96000, "Rate": 96000}
    assert s.force("ForceRate", 32000) is None
    assert s.force("Rate", 48000) is None       # read-only
    assert len(calls) == 3


def test_get_setting_parses_pw_metadata():
    out = ("Found \"settings\" metadata 44\n"
           "update: id:0 key:'clock.rate' value:'48000' type:''\n")
    assert pw.get_setting("clock.rate", {}, lambda cmd, env: out) == "48000"
    assert pw.get_setting("clock.rate", {}, lambda cmd, env: None) is None


class Writer:
    def __init__(self):
        self.frames = []

    def get_extra_info(self, name):
        return ("127.0.0.1", 4710)

    def write(self, data):
        self.frames.append(data)


def daemon(available=True):
    tree = StateTree()
    for path in [*pw.PROPERTIES, "/BufferSize"]:
        tree.add_runtime_property(path, copy.deepcopy(RUNTIME_PROPERTIES[path]))
    tree._schedule_save = Mock()
    d = MixerDaemon(tree, None)
    s, calls = state() if available else (
        pw.PipeWireState(run=lambda c, e: None, locate=lambda c: ({}, "")), [])
    d.pipewire = s
    d._publish_pipewire(s.poll())
    client = MixerClient(None, Writer())
    return d, client, calls


def test_daemon_publishes_the_poll_and_buffer_size():
    d, _, _ = daemon()
    v = d.state.get_value
    assert v("/openapollo/pipewire/Available/value") is True
    assert v("/BufferSize/value") == 1024
    assert "/openapollo/pipewire/Nodes/value" not in d.state._dirty
    assert d.state.is_readonly("/openapollo/pipewire/Nodes/value")


def test_daemon_set_force_quantum_and_buffer_size():
    d, client, calls = daemon()
    d._handle_set(client, Command("set", "/openapollo/pipewire/ForceQuantum/value", 256,
                                  raw_params={"func_id": "3"}))
    assert d.state.get_value("/openapollo/pipewire/ForceQuantum/value") == 256
    assert d.state.get_value("/BufferSize/value") == 256
    # Settings › HARDWARE › BUFFER SIZE forces the quantum
    d._handle_set(client, Command("set", "/BufferSize/value", 512))
    assert calls[-1]["args"] == ["clock.force-quantum", "512"]
    assert d.state.get_value("/openapollo/pipewire/ForceQuantum/value") == 512
    # refused: the value stays, the client gets the engine's error
    d._handle_set(client, Command("set", "/openapollo/pipewire/ForceQuantum/value", 300,
                                  raw_params={"func_id": "4"}))
    assert d.state.get_value("/openapollo/pipewire/ForceQuantum/value") == 512
    assert b"Unable to set value." in client.writer.frames[-1]
    assert len(calls) == 2


def test_daemon_buffer_size_without_pipewire_is_only_stored():
    d, client, _ = daemon(available=False)
    assert d.state.get_value("/openapollo/pipewire/Available/value") is False
    d._handle_set(client, Command("set", "/BufferSize/value", 512))
    assert d.state.get_value("/BufferSize/value") == 512
    d._handle_set(client, Command("set", "/openapollo/pipewire/ForceQuantum/value", 256,
                                  raw_params={"func_id": "5"}))
    assert d.state.get_value("/openapollo/pipewire/ForceQuantum/value") == 0


def test_daemon_polls_only_while_subscribed():
    import asyncio
    d, _, _ = daemon()
    d.pipewire.poll = Mock(return_value={"Xruns": 9})

    async def tick():
        d._poll_pipewire()
        if d._pw_task:
            await d._pw_task
    asyncio.run(tick())
    assert not d.pipewire.poll.called
    d.state.subscribe("c1", "/openapollo/pipewire/Xruns/value")
    asyncio.run(tick())
    assert d.state.get_value("/openapollo/pipewire/Xruns/value") == 9
    asyncio.run(tick())                 # not again within 2 s
    assert d.pipewire.poll.call_count == 1


def test_min_quantum_follows_the_period_timer_floor():
    params = {}
    read = params.get
    def v2(card):
        return True
    assert pw.apollo_min_quantum(48000, read, 3, v2) == 64   # no driver: 1 ms
    params.update(period_irq="Y", period_irq_floor_us="500")
    assert pw.apollo_min_quantum(48000, read, 3, v2) == 32
    assert pw.apollo_min_quantum(44100, read, 3, v2) == 32
    assert pw.apollo_min_quantum(96000, read, 3, v2) == 64
    assert pw.apollo_min_quantum("x", read, 3, v2) == 32         # 48 kHz assumed
    params["period_irq_floor_us"] = "100"                 # clamped to 250
    assert pw.apollo_min_quantum(192000, read, 3, v2) == 64
    params["period_irq"] = "N"                            # the hrtimer's 1 ms
    assert pw.apollo_min_quantum(48000, read, 3, v2) == 64


def test_min_quantum_needs_the_cards_period_interrupt(tmp_path):
    """period_irq=1 with a 500 us floor still means the 1 ms hrtimer on a
    card without the interrupt block (fw_v2 0): 48 frames at 48 kHz, so 64."""
    read = {"period_irq": "Y", "period_irq_floor_us": "500"}.get
    (tmp_path / "card3").mkdir()
    (tmp_path / "card4").mkdir()
    (tmp_path / "card3" / "period_irq").write_text("period_irq 1\nfw_v2 1\n")
    (tmp_path / "card4" / "period_irq").write_text("period_irq 1\nfw_v2 0\n")
    def v2(card):
        return pw.card_fw_v2(card, root=str(tmp_path))
    assert pw.apollo_min_quantum(48000, read, 3, v2) == 32
    assert pw.apollo_min_quantum(48000, read, 4, v2) == 64
    assert pw.apollo_min_quantum(48000, read, 5, v2) == 64     # no such card
    assert pw.apollo_min_quantum(48000, read, None, v2) == 64  # card unknown


def test_force_quantum_32_needs_the_short_floor(tmp_path, monkeypatch):
    monkeypatch.setattr(pw, "DRIVER_PARAMS", str(tmp_path))
    monkeypatch.setattr(pw, "ASOUND", str(tmp_path))
    (tmp_path / "card3").mkdir()
    (tmp_path / "card3" / "period_irq").write_text("fw_v2 0\n")
    s, calls = state()
    s.poll(3)
    assert s.force("ForceQuantum", 32) is None
    (tmp_path / "period_irq").write_text("Y\n")
    (tmp_path / "period_irq_floor_us").write_text("500\n")
    assert s.force("ForceQuantum", 32) is None            # a v1 card
    (tmp_path / "card3" / "period_irq").write_text("fw_v2 1\n")
    assert s.force("ForceQuantum", 32) == {"ForceQuantum": 32, "Quantum": 32}
    assert calls == [{"hw": "pw-metadata", "args": ["clock.force-quantum", "32"]}]


def test_driver_delay_comp(tmp_path):
    read = {"input_strips": "Y", "input_delay_comp": "200"}.get
    assert pw.driver_delay_comp(read) == 200
    assert pw.driver_delay_comp({"input_strips": "N", "input_delay_comp": "0"}.get) is None
    assert pw.driver_delay_comp({"input_strips": "Y"}.get) is None   # older driver
    (tmp_path / "input_delay_comp").write_text("0\n")
    assert pw.set_driver_delay_comp(100, root=str(tmp_path))
    assert (tmp_path / "input_delay_comp").read_text() == "100\n"
    assert not pw.set_driver_delay_comp(100, root=str(tmp_path / "missing"))


def node(i, name, cls, latency=None, card=3):
    info = {"props": {"alsa.driver_name": "ua_apollo", "node.name": name,
                      "media.class": cls, "api.alsa.pcm.card": card}}
    if latency is not None:
        info["params"] = {"ProcessLatency": [latency]}
    return {"id": i, "type": "PipeWire:Interface:Node", "info": info}


def test_latency_updates_only_where_it_differs():
    objs = [node(97, "alsa_output.x", "Audio/Sink",
                 {"quantum": 0.0, "rate": 0, "ns": 166667}),
            node(98, "alsa_input.x", "Audio/Source",
                 {"quantum": 0.0, "rate": 77, "ns": 0}),
            {"id": 5, "type": "PipeWire:Interface:Node",
             "info": {"props": {"node.name": "other", "media.class": "Audio/Sink"}}}]
    assert pw.latency_updates(objs, 3, 77, 48) == [(97, 48)]
    assert pw.latency_updates(objs, 3, 277, 48) == [(97, 48), (98, 277)]
    assert pw.latency_updates([node(1, "a", "Audio/Source")], 3, 77, 48) == [(1, 77)]
    assert pw.latency_updates(None, 3, 77, 48) == []
    assert pw.latency_updates(objs, None, 277, 48) == []     # card unknown


def test_node_card():
    assert pw.node_card({"api.alsa.pcm.card": 3}) == 3
    assert pw.node_card({"api.alsa.pcm.card": "4"}) == 4
    assert pw.node_card({"api.alsa.path": "hw:5,0"}) == 5
    assert pw.node_card({"api.alsa.pcm.card": True}) is None
    assert pw.node_card({}) is None


@pytest.fixture
def two_cards():
    """pw-dump of one PipeWire with two Apollos: card 3 (nodes 97/98) and
    card 4 (nodes 197/198), every node at the same ProcessLatency."""
    lat = {"quantum": 0.0, "rate": 0, "ns": 0}
    return json.dumps([
        node(97, "alsa_output.a", "Audio/Sink", lat, card=3),
        node(98, "alsa_input.a", "Audio/Source", lat, card=3),
        node(197, "alsa_output.b", "Audio/Sink", lat, card=4),
        node(198, "alsa_input.b", "Audio/Source", lat, card=4)])


def test_sync_latency_touches_only_the_requested_card(two_cards):
    """Each Apollo's daemon sets its own card's nodes: card 3's figures
    never land on card 4's nodes, which its own daemon keeps."""
    ran = []

    def run(cmd, env):
        ran.append(cmd)
        return two_cards if cmd[0] == "pw-dump" else ""
    s = pw.PipeWireState(run=run, locate=lambda card: ({}, ""))
    assert s.sync_latency(3, 100, 50) == [(97, 50), (98, 100)]
    assert s.sync_latency(4, 200, 60) == [(197, 60), (198, 200)]
    set_nodes = [c[2] for c in ran if c[:2] == ["pw-cli", "set-param"]]
    assert set_nodes == ["97", "98", "197", "198"]
    assert s.sync_latency(None, 100, 50) == []


def test_sync_latency_sets_process_latency_with_pw_cli():
    dump = json.dumps([node(97, "alsa_output.x", "Audio/Sink",
                            {"quantum": 0.0, "rate": 0, "ns": 166667}),
                       node(98, "alsa_input.x", "Audio/Source",
                            {"quantum": 0.0, "rate": 77, "ns": 0})])
    ran = []

    def run(cmd, env):
        ran.append(cmd)
        return dump if cmd[0] == "pw-dump" else ""
    s = pw.PipeWireState(run=run, locate=lambda card: ({}, ""))
    assert s.sync_latency(3, 77, 48) == [(97, 48)]
    assert ran[1] == ["pw-cli", "set-param", "97", "ProcessLatency",
                      "{ rate: 48, ns: 0, quantum: 0.0 }"]
    s = pw.PipeWireState(run=run, locate=lambda card: (None, ""))
    assert s.sync_latency(3, 77, 48) == []

