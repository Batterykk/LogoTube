/*
 * fluorescent_audio.c
 * Real-time physical-modeling DSP synthesizer for a dying old fluorescent tube
 * (50Hz AC magnetic ballast 100Hz hum, bimetallic starter metallic clicks,
 *  high-voltage arc-strike snaps, 100Hz-modulated plasma sizzle, fixture slap,
 *  and automatic CoreAudio default output device hot-switching).
 */

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define SAMPLE_RATE 48000.0
#define NUM_BUFFERS 3
#define BUFFER_FRAMES 256  /* ~5.3 ms latency */
#define TWO_PI 6.28318530717958647692

enum {
    EVT_STARTER_CLICK = 1,
    EVT_ARC_STRIKE    = 2,
    EVT_COLD_SPARK    = 3,
    EVT_TREMOR_CRACK  = 4,
    EVT_SHUTOFF_POP   = 5,
    EVT_FIXTURE_SLAP  = 6,
};

typedef struct {
    int active;
    int type;
    float intensity;
    int sample_pos;
    int total_samples;
    float pitch_jitter;
    float phase1, phase2, phase3;
    float bp_y1, bp_y2;
} TransientVoice;

#define MAX_VOICES 14

typedef struct {
    AudioQueueRef queue;
    AudioQueueBufferRef buffers[NUM_BUFFERS];
    _Atomic int running;
    int listener_installed;
    pthread_mutex_t lock;

    _Atomic float target_brightness;  /* 0.0 .. 1.0 */
    _Atomic float target_buzz;        /* 0.0 .. 1.0 */
    _Atomic float master_volume;      /* 0.0 .. 1.5 */

    _Atomic uint32_t evt_write_idx;
    _Atomic uint32_t evt_read_idx;
    int evt_type[32];
    float evt_intensity[32];

    float smooth_bright;
    float smooth_buzz;
    double mains_phase;      /* 50 Hz mains phase [0, 1) */
    uint32_t rng_state;

    float hum_lp;
    float sizzle_hp_x1, sizzle_hp_y1;
    float sizzle_lp_y1;

    TransientVoice voices[MAX_VOICES];
} SynthState;

static SynthState g_synth;

static inline float fast_randf(uint32_t *s) {
    uint32_t x = *s;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *s = x;
    return ((float)(int32_t)x) * (1.0f / 2147483648.0f);
}

static void spawn_voice(SynthState *st, int type, float intensity) {
    int slot = -1;
    for (int i = 0; i < MAX_VOICES; i++) {
        if (!st->voices[i].active) {
            slot = i;
            break;
        }
    }
    if (slot < 0) slot = 0;

    TransientVoice *v = &st->voices[slot];
    memset(v, 0, sizeof(*v));
    v->active = 1;
    v->type = type;
    v->intensity = intensity;
    v->pitch_jitter = 1.0f + fast_randf(&st->rng_state) * 0.10f;

    switch (type) {
        case EVT_STARTER_CLICK:
            v->total_samples = (int)(0.032 * SAMPLE_RATE);
            break;
        case EVT_ARC_STRIKE:
            v->total_samples = (int)(0.120 * SAMPLE_RATE);
            break;
        case EVT_COLD_SPARK:
            v->total_samples = (int)(0.055 * SAMPLE_RATE);
            break;
        case EVT_TREMOR_CRACK:
            v->total_samples = (int)(0.038 * SAMPLE_RATE);
            break;
        case EVT_SHUTOFF_POP:
            v->total_samples = (int)(0.075 * SAMPLE_RATE);
            break;
        case EVT_FIXTURE_SLAP:
            v->total_samples = (int)(0.180 * SAMPLE_RATE);
            break;
        default:
            v->active = 0;
            break;
    }
}

static inline float render_voice(TransientVoice *v, uint32_t *rng, double mains_phase) {
    if (!v->active) return 0.0f;

    float t = (float)v->sample_pos / (float)SAMPLE_RATE;
    float noise = fast_randf(rng);
    float out = 0.0f;
    float pj = v->pitch_jitter;

    if (v->type == EVT_STARTER_CLICK) {
        float env_click = expf(-t * 950.0f);
        float env_m1 = expf(-t * 145.0f);
        float env_m2 = expf(-t * 240.0f);
        float env_body = expf(-t * 100.0f);

        float m1 = sinf((float)(TWO_PI * 2950.0 * pj * t)) * env_m1;
        float m2 = sinf((float)(TWO_PI * 5150.0 * pj * t)) * env_m2;
        float body = sinf((float)(TWO_PI * 1380.0 * pj * t)) * env_body;
        float bounce = (t > 0.0032f) ? expf(-(t - 0.0032f) * 700.0f) * noise * 0.45f : 0.0f;

        out = (noise * env_click * 0.70f + m1 * 0.34f + m2 * 0.24f + body * 0.20f + bounce) * v->intensity;
    } else if (v->type == EVT_ARC_STRIKE) {
        float env_snap = expf(-t * 600.0f);
        float env_thump = expf(-t * 75.0f);
        float env_sizzle = expf(-t * 28.0f);
        float env_metal = expf(-t * 180.0f);

        float ac100 = fabsf(sinf((float)(TWO_PI * 50.0 * (mains_phase / 50.0 + t))));
        float arc_gate = 0.35f + 0.65f * ac100 * ac100;

        float hp = noise - v->bp_y1;
        v->bp_y1 = v->bp_y1 * 0.55f + noise * 0.45f;
        float bp = v->bp_y2 * 0.35f + hp * 0.65f;
        v->bp_y2 = bp;

        float click_metal = (sinf((float)(TWO_PI * 3100.0 * pj * t)) * 0.35f
                           + sinf((float)(TWO_PI * 5400.0 * pj * t)) * 0.25f) * env_metal;
        float ballast_jolt = (sinf((float)(TWO_PI * 100.0 * t)) * 0.50f
                            + sinf((float)(TWO_PI * 200.0 * t)) * 0.30f
                            + sinf((float)(TWO_PI * 300.0 * t)) * 0.22f) * env_thump;
        float arc_crackle = bp * env_sizzle * arc_gate * 1.15f;
        float snap = noise * env_snap * 0.85f;

        out = (snap + click_metal + ballast_jolt * 0.65f + arc_crackle) * v->intensity;
    } else if (v->type == EVT_COLD_SPARK) {
        float env_click = expf(-t * 750.0f);
        float env_hiss = expf(-t * 55.0f);
        float hp = noise - v->bp_y1;
        v->bp_y1 = v->bp_y1 * 0.70f + noise * 0.30f;

        float ping = sinf((float)(TWO_PI * 3400.0 * pj * t)) * expf(-t * 220.0f) * 0.25f;
        out = (noise * env_click * 0.30f + ping + hp * env_hiss * 0.42f) * v->intensity;
    } else if (v->type == EVT_TREMOR_CRACK) {
        float env = expf(-t * 110.0f);
        float hp = noise - v->bp_y1;
        v->bp_y1 = v->bp_y1 * 0.60f + noise * 0.40f;
        float buzz100 = sinf((float)(TWO_PI * 300.0 * t)) * 0.28f + sinf((float)(TWO_PI * 600.0 * t)) * 0.16f;
        out = (hp * 0.72f + buzz100) * env * v->intensity;
    } else if (v->type == EVT_SHUTOFF_POP) {
        float env_drop = expf(-t * 48.0f);
        float freq = 100.0f * (0.78f + 0.22f * env_drop);
        v->phase1 += freq / (float)SAMPLE_RATE;
        float hum_tail = (sinf((float)(TWO_PI * v->phase1)) * 0.55f
                        + sinf((float)(TWO_PI * 2.0 * v->phase1)) * 0.25f) * env_drop;
        float tick = sinf((float)(TWO_PI * 2200.0 * pj * t)) * expf(-t * 260.0f) * 0.22f
                   + noise * expf(-t * 850.0f) * 0.32f;
        out = (hum_tail * 0.45f + tick) * v->intensity;
    } else if (v->type == EVT_FIXTURE_SLAP) {
        /* Slapping a hollow sheet-metal fluorescent fixture + slight glass tube rattle! */
        float thud_env = expf(-t * 36.0f);
        float slap_env = expf(-t * 240.0f);
        float metal_env = expf(-t * 22.0f);
        float rattle_env = (t > 0.018f) ? expf(-(t - 0.018f) * 28.0f) * (0.5f + 0.5f * sinf((float)(TWO_PI * 42.0 * t))) : 0.0f;

        float thud = sinf((float)(TWO_PI * (145.0 * expf(-t * 12.0f)) * t)) * thud_env * 0.85f;
        float sheet = (sinf((float)(TWO_PI * 410.0 * pj * t)) * 0.32f
                     + sinf((float)(TWO_PI * 760.0 * pj * t)) * 0.22f
                     + sinf((float)(TWO_PI * 1290.0 * pj * t)) * 0.14f) * metal_env;
        float glass_rattle = (sinf((float)(TWO_PI * 2350.0 * pj * t)) * 0.16f
                            + sinf((float)(TWO_PI * 3880.0 * pj * t)) * 0.12f) * rattle_env;
        float slap_transient = noise * slap_env * 0.55f;

        out = (thud + sheet + glass_rattle + slap_transient) * v->intensity;
    }

    v->sample_pos++;
    if (v->sample_pos >= v->total_samples) {
        v->active = 0;
    }
    return out;
}

static void audio_callback(void *user_data, AudioQueueRef queue, AudioQueueBufferRef buf) {
    SynthState *st = (SynthState *)user_data;
    if (!atomic_load_explicit(&st->running, memory_order_acquire)) return;

    uint32_t r = atomic_load_explicit(&st->evt_read_idx, memory_order_acquire);
    uint32_t w = atomic_load_explicit(&st->evt_write_idx, memory_order_acquire);
    while (r != w) {
        uint32_t idx = r & 31u;
        spawn_voice(st, st->evt_type[idx], st->evt_intensity[idx]);
        r++;
    }
    atomic_store_explicit(&st->evt_read_idx, r, memory_order_release);

    float tgt_b = atomic_load_explicit(&st->target_brightness, memory_order_relaxed);
    float tgt_z = atomic_load_explicit(&st->target_buzz, memory_order_relaxed);
    float vol   = atomic_load_explicit(&st->master_volume, memory_order_relaxed);

    int16_t *out = (int16_t *)buf->mAudioData;
    int frames = BUFFER_FRAMES;
    buf->mAudioDataByteSize = (UInt32)(frames * 2 * sizeof(int16_t));

    const double phase_inc = 50.0 / SAMPLE_RATE;

    for (int i = 0; i < frames; i++) {
        st->smooth_bright += (tgt_b - st->smooth_bright) * 0.012f;
        st->smooth_buzz   += (tgt_z - st->smooth_buzz) * 0.008f;

        float b = st->smooth_bright;
        float z = st->smooth_buzz;

        st->mains_phase += phase_inc;
        if (st->mains_phase >= 1.0) st->mains_phase -= 1.0;

        float p = (float)(st->mains_phase * TWO_PI);

        float h50  = sinf(p);
        float h100 = sinf(2.0f * p);
        float h200 = sinf(4.0f * p + 0.3f);
        float h300 = sinf(6.0f * p + 0.7f);
        float h400 = sinf(8.0f * p + 1.1f);
        float h500 = sinf(10.0f * p + 0.2f);
        float h600 = sinf(12.0f * p + 1.4f);
        float h700 = sinf(14.0f * p + 0.5f);

        float hum_warm = 0.07f * h50 + 0.42f * h100 + 0.22f * h200 + 0.16f * h300 + 0.07f * h400;
        float hum_harsh = 0.20f * h300 + 0.15f * h500 + 0.12f * h600 + 0.08f * h700;

        float raw_hum = hum_warm + hum_harsh * (0.35f + 0.90f * z + 0.65f * fmaxf(0.0f, b - 0.35f));
        st->hum_lp += (raw_hum - st->hum_lp) * 0.24f;

        float hum_gain = (b > 0.005f) ? (0.14f * sqrtf(b) + 0.22f * b) : 0.0f;

        float n = fast_randf(&st->rng_state);
        float hp = 0.78f * (st->sizzle_hp_y1 + n - st->sizzle_hp_x1);
        st->sizzle_hp_x1 = n;
        st->sizzle_hp_y1 = hp;
        st->sizzle_lp_y1 += (hp - st->sizzle_lp_y1) * 0.38f;

        float ac_mod = fabsf(h50);
        float plasma_mod = 0.20f + 0.80f * ac_mod * ac_mod;
        float sizzle_gain = (b > 0.01f) ? (0.018f * b + 0.13f * z * sqrtf(b)) * plasma_mod : 0.0f;

        float sample = st->hum_lp * hum_gain + st->sizzle_lp_y1 * sizzle_gain;

        for (int v = 0; v < MAX_VOICES; v++) {
            if (st->voices[v].active) {
                sample += render_voice(&st->voices[v], &st->rng_state, st->mains_phase);
            }
        }

        sample = tanhf(sample * vol * 1.15f) * 0.88f;

        int16_t s16 = (int16_t)(sample * 32767.0f);
        out[2 * i]     = s16;
        out[2 * i + 1] = s16;
    }

    AudioQueueEnqueueBuffer(queue, buf, 0, NULL);
}

static int start_queue_locked(SynthState *st) {
    AudioStreamBasicDescription fmt;
    memset(&fmt, 0, sizeof(fmt));
    fmt.mSampleRate       = SAMPLE_RATE;
    fmt.mFormatID         = kAudioFormatLinearPCM;
    fmt.mFormatFlags      = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    fmt.mBytesPerPacket   = 4;
    fmt.mFramesPerPacket  = 1;
    fmt.mBytesPerFrame    = 4;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel   = 16;

    OSStatus err = AudioQueueNewOutput(&fmt, audio_callback, st, NULL, NULL, 0, &st->queue);
    if (err != noErr) return (int)err;

    atomic_store_explicit(&st->running, 1, memory_order_release);
    for (int i = 0; i < NUM_BUFFERS; i++) {
        err = AudioQueueAllocateBuffer(st->queue, BUFFER_FRAMES * 4, &st->buffers[i]);
        if (err != noErr) return (int)err;
        audio_callback(st, st->queue, st->buffers[i]);
    }

    err = AudioQueueStart(st->queue, NULL);
    return (int)err;
}

static void stop_queue_locked(SynthState *st) {
    atomic_store_explicit(&st->running, 0, memory_order_release);
    if (st->queue) {
        AudioQueueStop(st->queue, true);
        AudioQueueDispose(st->queue, true);
        st->queue = NULL;
    }
}

static OSStatus default_device_changed(
    AudioObjectID inObjectID,
    UInt32 inNumberAddresses,
    const AudioObjectPropertyAddress inAddresses[],
    void *inClientData
) {
    (void)inObjectID;
    (void)inNumberAddresses;
    (void)inAddresses;
    SynthState *st = (SynthState *)inClientData;
    pthread_mutex_lock(&st->lock);
    if (st->queue != NULL) {
        stop_queue_locked(st);
        start_queue_locked(st);
    }
    pthread_mutex_unlock(&st->lock);
    return noErr;
}

int audio_start(float volume) {
    memset(&g_synth, 0, sizeof(g_synth));
    pthread_mutex_init(&g_synth.lock, NULL);
    g_synth.rng_state = 0x12345678u;
    atomic_store(&g_synth.target_brightness, 0.0f);
    atomic_store(&g_synth.target_buzz, 0.0f);
    atomic_store(&g_synth.master_volume, volume);

    pthread_mutex_lock(&g_synth.lock);
    int err = start_queue_locked(&g_synth);
    if (err == 0) {
        AudioObjectPropertyAddress addr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectAddPropertyListener(kAudioObjectSystemObject, &addr, default_device_changed, &g_synth) == noErr) {
            g_synth.listener_installed = 1;
        }
    }
    pthread_mutex_unlock(&g_synth.lock);
    return err;
}

void audio_set_volume(float volume) {
    if (volume < 0.0f) volume = 0.0f;
    if (volume > 1.5f) volume = 1.5f;
    atomic_store_explicit(&g_synth.master_volume, volume, memory_order_relaxed);
}

void audio_set_lamp(float brightness, float buzz) {
    if (brightness < 0.0f) brightness = 0.0f;
    if (brightness > 1.0f) brightness = 1.0f;
    if (buzz < 0.0f) buzz = 0.0f;
    if (buzz > 1.0f) buzz = 1.0f;
    atomic_store_explicit(&g_synth.target_brightness, brightness, memory_order_relaxed);
    atomic_store_explicit(&g_synth.target_buzz, buzz, memory_order_relaxed);
}

void audio_trigger_event(int event_type, float intensity) {
    uint32_t w = atomic_load_explicit(&g_synth.evt_write_idx, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&g_synth.evt_read_idx, memory_order_acquire);
    if ((w - r) >= 31u) return;
    uint32_t idx = w & 31u;
    g_synth.evt_type[idx] = event_type;
    g_synth.evt_intensity[idx] = intensity;
    atomic_store_explicit(&g_synth.evt_write_idx, w + 1u, memory_order_release);
}

void audio_stop(void) {
    pthread_mutex_lock(&g_synth.lock);
    if (g_synth.listener_installed) {
        AudioObjectPropertyAddress addr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &addr, default_device_changed, &g_synth);
        g_synth.listener_installed = 0;
    }
    stop_queue_locked(&g_synth);
    pthread_mutex_unlock(&g_synth.lock);
}
