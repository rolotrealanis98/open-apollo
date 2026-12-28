"""Strip construction requires an actual rate acknowledgement and settled clock."""
import csrc
import khost


def test_rate_gate_matches_clock_ack_and_avoids_reads_when_disconnected():
    code = khost.PREFIX + r'''
#define UA_REG_NOTIF_RATE_INFO 0xc07c
#define ua_write(ua, reg, val) ((void)0)
#define ua_audio_clock_written(ua, idx) ((void)0)
static bool post_start_clock = true, rate_ack_real = true;
struct ua_audio { bool connected; u32 sample_rate, rate_acked, rate_ack_sent, rate_index; };
struct pci_dev { int dev; };
struct ua_device {
    struct mutex lock;
    atomic_t shutdown;
    struct ua_audio audio;
    struct pci_dev *pdev;
    bool aceface_done;
    unsigned int num_dsps;
    struct { bool rings_allocated; } dsp[2];
};
static u32 rate_info;
static unsigned int reads, sends, full;
static u32 ua_read(struct ua_device *ua,u32 reg)
{ (void)ua; assert(reg==UA_REG_NOTIF_RATE_INFO); reads++; return rate_info; }
static int ua_dsp_ring_send_raw(struct ua_device *ua, unsigned int dsp,
                                u32 cmd, u32 rate, u32 w2, u32 w3)
{
    lockdep_assert_held(&ua->lock);
    assert(dsp == sends++ % 2 && cmd == 0x001A0002 && rate == 48000 && !w2 && !w3);
    return full & BIT(dsp) ? -ENOSPC : 0;
}
'''
    audio = csrc.source('ua_audio.c')
    code += csrc.extract(csrc.source('ua_dsp.c'), 'int ua_dsp_send_rate_ack(')
    code += csrc.extract(audio, 'static unsigned int ua_rate_hz(')
    code += csrc.extract(audio, 'static int ua_audio_rate_ack_send(')
    code += csrc.extract(audio, 'static void ua_audio_post_start_clock(')
    code += csrc.extract(audio, 'bool ua_audio_plugin_rate_ready(') + r'''
int main(void)
{
    struct pci_dev pci = {0};
    struct ua_device ua = { .pdev = &pci, .num_dsps = 2, .aceface_done = true };
    ua.dsp[0].rings_allocated = ua.dsp[1].rings_allocated = true;
    ua.audio.sample_rate=48000; ua.audio.rate_index=2;
    ua.audio.rate_acked=96000; rate_info=0x401;
    mutex_lock(&ua.lock);
    assert(!ua_audio_plugin_rate_ready(&ua) && !reads);
    ua.audio.connected=true;
    assert(!ua_audio_plugin_rate_ready(&ua) && !reads);
    assert(!ua_audio_rate_ack_send(&ua, 48000, "initial"));
    assert(!ua_audio_plugin_rate_ready(&ua));
    rate_info=0x200; assert(!ua_audio_plugin_rate_ready(&ua));
    rate_info=0xffffffff; assert(!ua_audio_plugin_rate_ready(&ua));
    rate_info=0x201; assert(ua_audio_plugin_rate_ready(&ua));
    /* A previous successful send at the same rate cannot cover a partial one. */
    for (unsigned int i = 0; i < ua.num_dsps; i++) {
        unsigned int prior = reads;
        full = BIT(i);
        assert(ua_audio_rate_ack_send(&ua, 48000, "full") == -ENOSPC);
        assert(!ua.audio.rate_acked && !ua_audio_plugin_rate_ready(&ua) && reads == prior);
        full = 0;
        rate_ack_real = false;
        ua_audio_post_start_clock(&ua);
        assert(!ua.audio.rate_acked);
        rate_ack_real = true;
        ua_audio_post_start_clock(&ua);
        assert(ua_audio_plugin_rate_ready(&ua));
        ua_audio_post_start_clock(&ua); /* already sent, no duplicate */
    }
    assert(ua.audio.rate_ack_sent == 5 && sends == 10);
    unsigned int before=reads;
    ua.shutdown.counter=1;
    assert(!ua_audio_plugin_rate_ready(&ua) && reads==before);
    mutex_unlock(&ua.lock);
    return 0;
}
'''
    csrc.build_and_run(code)
