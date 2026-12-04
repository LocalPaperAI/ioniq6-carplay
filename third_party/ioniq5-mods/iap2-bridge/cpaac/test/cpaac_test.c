/* cpaac_test.c - desk test of libcpaac.so with the head unit's own GStreamer (avdec_aac), run on the
 * host through the unit's glibc 2.25 loader (test/run.sh). Plays the AirPlay receiver: builds the
 * audioFormats/latency lists through the shim, opens an AAC-LC -> lpcm converter and feeds it packets
 * through an input proc shaped like libAirPlay's (one packet, then 0xffffe5a2 "no more data").
 * Packets are hand-built AAC-LC raw_data_blocks with no spectral data (decode to digital silence),
 * plus a garbage packet, which is enough to check the whole path except the audio content. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <arpa/inet.h>

typedef struct { uint32_t rate, fmt, flags, bpp, fpp, bpf, ch, bits, res; } ASBD;
typedef struct { uint32_t channels, size; void *data; } ABuf;
typedef struct { uint32_t n; ABuf b[1]; } ABL;
typedef struct { int64_t start; uint32_t var_frames, size; } APD;
typedef int32_t (*InProc)(void *, uint32_t *, ABL *, APD **, void *);

int32_t AirPlayInfoArrayAddAudioFormat(void **, uint32_t, const void *, uint64_t, uint64_t);
int32_t AirPlayInfoArrayAddAudioLatency(void **, uint32_t, const void *, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
int32_t AudioConverterNew(const ASBD *, const ASBD *, void **);
void *AirPlayCopyServerInfo(void *, void *, void *);
uint64_t AirPlayGetFeatures(void *);
int32_t AirPlayReceiverSessionControl(void *, uint32_t, const void *, const void *, const void *, void **);
int32_t AirPlayReceiverSessionPlatformControl(void *, uint32_t, const void *, const void *, const void *, void **);
void AirPlayReceiverSessionPlatformFinalize(void *);
int32_t AirPlayReceiverSessionSetup(void *, const void *, void **);
void *CFDataCreate(void *, const void *, long);
int32_t HTTPHeader_AddFieldF(void *, const char *, const char *, ...);
int32_t AirPlayCopyHomeKitPairingIdentity(char **, uint8_t *);
int32_t TXTRecordSetValue(void *, const char *, uint8_t, const void *);
int32_t AudioConverterDispose(void *);
int32_t AudioConverterReset(void *);
int32_t AudioConverterFillComplexBuffer(void *, InProc, void *, uint32_t *, ABL *, APD *);
int32_t _AudioStreamSetProperty(void *, const void *, const void *);
int32_t AirPlayReceiverSessionReadAudio(void *, uint32_t, uint32_t, uint64_t, void *, size_t);
void *CFNumberCreate(void *, long, const void *);
extern char fake_log[];
extern int fake_log_len;

#define NO_MORE ((int32_t)0xffffe5a2)
static int fails;
#define CHECK(c, ...) do { if (c) printf("ok   "); else { printf("FAIL "); fails++; } printf(__VA_ARGS__); printf("\n"); } while (0)

/* ---- AAC-LC raw_data_block without spectral data ---- */
typedef struct { uint8_t b[32]; int bit; } BW;
static void put(BW *w, uint32_t v, int n)
{
	for (int i = n - 1; i >= 0; i--, w->bit++)
		if ((v >> i) & 1) w->b[w->bit / 8] |= (uint8_t)(0x80 >> (w->bit % 8));
}
static void ics(BW *w)
{
	put(w, 100, 8);	/* global_gain */
	put(w, 0, 1);	/* ics_reserved_bit */
	put(w, 0, 2);	/* window_sequence ONLY_LONG */
	put(w, 0, 1);	/* window_shape */
	put(w, 0, 6);	/* max_sfb = 0: no sections, scalefactors or spectral data */
	put(w, 0, 1);	/* predictor_data_present */
	put(w, 0, 3);	/* pulse / tns / gain_control present */
}
static int silent_frame(uint8_t *out, int channels)
{
	BW w = {{0}, 0};
	if (channels == 2) { put(&w, 1, 3); put(&w, 0, 4); put(&w, 0, 1); ics(&w); ics(&w); } /* CPE, no common window */
	else { put(&w, 0, 3); put(&w, 0, 4); ics(&w); }					 /* SCE */
	put(&w, 7, 3);	/* ID_END */
	int n = (w.bit + 7) / 8;
	memcpy(out, w.b, n);
	return n;
}

/* ---- input proc shaped like libAirPlay's (0x11cd9) ---- */
typedef struct { const uint8_t *p; uint32_t len; int given; } Feed;
static int32_t feed(void *conv, uint32_t *np, ABL *io, APD **desc, void *user)
{
	Feed *f = user;
	if (f->given || !f->len) { *np = 0; return NO_MORE; }
	*np = 1;
	io->n = 1;
	io->b[0].data = (void *)f->p;
	io->b[0].size = f->len;
	f->given = 1;
	return 0;
}

static double now_ms(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

/* Opus: 1-byte packets (TOC only, a 0-byte frame) decode to 20 ms of concealment silence */
static void run_opus(uint32_t rate, uint32_t out_rate)
{
	ASBD src = {rate, 0x6f707573, 0, 0, rate / 50, 0, 1, 0, 0};
	ASBD dst = {out_rate, 0x6c70636d, 0xc, 2, 1, 2, 1, 16, 0};
	void *conv = NULL;
	fake_log_len = 0; fake_log[0] = 0;
	int32_t st = AudioConverterNew(&src, &dst, &conv);
	CHECK(st == 0 && conv && !strstr(fake_log, "orig New"), "Opus %u Hz -> %u Hz: converter taken by the shim (st %d)", rate, out_rate, st);
	if (st) return;
	uint8_t toc = 0xF8; /* CELT FB 20 ms, mono, one frame */
	static int16_t pcm[4096];
	uint32_t total = 0, bad = 0, nonzero = 0, want = out_rate / 50;
	for (int i = 0; i < 100; i++) {
		Feed f = {&toc, 1, 0};
		uint32_t frames = 4096;
		ABL out = {1, {{1, sizeof pcm, pcm}}};
		st = AudioConverterFillComplexBuffer(conv, feed, &f, &frames, &out, NULL);
		if (st != 0 || frames == 0 || frames > 2 * want) bad++;
		for (uint32_t k = 0; k < frames; k++) if (pcm[k]) { nonzero++; break; }
		total += frames;
	}
	CHECK(bad == 0 && total > 90 * want && total < 110 * want, "Opus 100 packets -> %u frames (want ~%u, %u odd calls)", total, 100 * want, bad);
	CHECK(nonzero == 0, "Opus concealment is silence (%u calls non-zero)", nonzero);
	AudioConverterDispose(conv);
	CHECK(!strstr(fake_log, "decoder unavailable"), "Opus decoder pipeline came up");
}

static void run_stream(uint32_t rate, uint32_t ch)
{
	ASBD src = {rate, 0x61616320, 0, 0, 1024, 0, ch, 0, 0};
	ASBD dst = {rate, 0x6c70636d, 0xc, 2 * ch, 1, 2 * ch, ch, 16, 0};
	void *conv = NULL;
	fake_log_len = 0; fake_log[0] = 0;
	int32_t st = AudioConverterNew(&src, &dst, &conv);
	CHECK(st == 0 && conv && !strstr(fake_log, "orig New"), "%u Hz x%u: AAC-LC converter taken by the shim (st %d)", rate, ch, st);

	uint8_t pk[32];
	int pl = silent_frame(pk, ch);
	static int16_t pcm[4096 * 2];
	uint32_t total = 0, odd = 0, nonzero = 0;
	double worst = 0, t0 = now_ms();
	for (int i = 0; i < 200; i++) {
		Feed f = {pk, (uint32_t)pl, 0};
		uint32_t frames = 4096;
		memset(pcm, 0x55, sizeof pcm);
		ABL out = {1, {{ch, sizeof pcm, pcm}}};
		double a = now_ms();
		st = AudioConverterFillComplexBuffer(conv, feed, &f, &frames, &out, NULL);
		double d = now_ms() - a;
		if (d > worst) worst = d;
		if (st != 0 || frames != 1024 || out.b[0].size != 1024 * 2 * ch) odd++;
		for (uint32_t k = 0; k < frames * ch; k++) if (pcm[k]) { if (!nonzero && getenv("CPAAC_DUMP")) printf("     call %d: sample[%u]=%d (first 8: %d %d %d %d %d %d %d %d)\n", i, k, pcm[k], pcm[0], pcm[1], pcm[2], pcm[3], pcm[4], pcm[5], pcm[6], pcm[7]); nonzero++; break; }
		total += frames;
	}
	CHECK(odd == 0, "200 packets -> 200 x 1024 frames (%u odd calls, %u frames total)", odd, total);
	CHECK(nonzero == 0, "decoded PCM is digital silence (%u calls with non-zero samples)", nonzero);
	CHECK(worst < 20, "synchronous decode: worst call %.2f ms, avg %.3f ms", worst, (now_ms() - t0) / 200);

	/* the receiver's "no more data" from the input proc: 0 frames, status passed through */
	Feed none = {pk, 0, 0};
	uint32_t frames = 4096;
	ABL out = {1, {{ch, sizeof pcm, pcm}}};
	st = AudioConverterFillComplexBuffer(conv, feed, &none, &frames, &out, NULL);
	CHECK(st == NO_MORE && frames == 0, "empty input proc -> st %d, %u frames", st, frames);

	/* a corrupt packet must not stall or crash: one packet of silence, then decoding goes on */
	uint8_t junk[200];
	for (int i = 0; i < (int)sizeof junk; i++) junk[i] = (uint8_t)(i * 37 + 11);
	Feed fj = {junk, sizeof junk, 0};
	frames = 4096;
	double a = now_ms();
	st = AudioConverterFillComplexBuffer(conv, feed, &fj, &frames, &out, NULL);
	CHECK(st == 0 && frames == 1024, "garbage packet -> st %d, %u frames in %.2f ms", st, frames, now_ms() - a);
	Feed f2 = {pk, (uint32_t)pl, 0};
	frames = 4096;
	st = AudioConverterFillComplexBuffer(conv, feed, &f2, &frames, &out, NULL);
	CHECK(st == 0 && frames == 1024, "valid packet after garbage -> st %d, %u frames", st, frames);

	/* too small an output buffer is refused like the stub refuses it */
	Feed f3 = {pk, (uint32_t)pl, 0};
	frames = 512;
	st = AudioConverterFillComplexBuffer(conv, feed, &f3, &frames, &out, NULL);
	CHECK(st == (int32_t)0xffffe5a9, "512-frame buffer refused (st %d)", st);

	CHECK(AudioConverterReset(conv) == 0, "reset");
	Feed f4 = {pk, (uint32_t)pl, 0};
	frames = 4096;
	st = AudioConverterFillComplexBuffer(conv, feed, &f4, &frames, &out, NULL);
	CHECK(st == 0 && frames == 1024, "decode after reset -> st %d, %u frames", st, frames);
	CHECK(AudioConverterDispose(conv) == 0 && !strstr(fake_log, "orig"), "dispose (not passed on)");
}

/* ---- iAP2 inside the session: the test plays the bridge end of the two FIFOs ---- */
/* ---- microphone: lpcm -> Opus, driven like libAirPlay's loop (AirPlayReceiverSession 0x1c976) ---- */
typedef struct { uint32_t rd, wr, bpf; uint8_t pcm[1 << 20]; } Ring;
static int32_t ring_proc(void *conv, uint32_t *np, ABL *io, APD **desc, void *user)
{
	Ring *r = user;
	uint32_t n = r->wr - r->rd;
	if (!n) { *np = 0; return NO_MORE; }
	if (*np * r->bpf < n) n = *np * r->bpf;
	io->b[0].data = r->pcm + r->rd, io->b[0].size = n;
	r->rd += n;
	*np = n / r->bpf;
	return 0;
}
static void run_mic(uint32_t rate, uint32_t ch, uint32_t fpp)
{
	ASBD src = {rate, 0x6c70636d, 0xc, 2 * ch, 1, 2 * ch, ch, 16, 0}, dst = {rate, 0x6f707573, 0, 0, fpp, 0, ch, 0, 0};
	void *conv = NULL;
	fake_log_len = 0; fake_log[0] = 0;
	int32_t st = AudioConverterNew(&src, &dst, &conv);
	CHECK(st == 0 && conv && !strstr(fake_log, "orig New"), "microphone: lpcm %u Hz x%u -> Opus taken by the shim (st %d)", rate, ch, st);
	if (st || !conv) return;
	static Ring r;
	r.rd = r.wr = 0, r.bpf = 2 * ch;
	enum { NP = 50 };
	static uint8_t pkts[NP][1500];
	uint32_t lens[NP], packets = 0, bad = 0, calls = 0, total = NP * fpp, made = 0;
	while (made < total) { /* a 440 Hz tone, 160 frames at a time as the mic delivers it */
		for (int k = 0; k < 160 && made < total; k++, made++)
			for (uint32_t j = 0; j < ch; j++) {
				int16_t v = (int16_t)(8000 * __builtin_sin(2 * 3.14159265358979 * 440 * made / rate));
				memcpy(r.pcm + r.wr, &v, 2), r.wr += 2;
			}
		while (r.wr > r.rd && calls < 2000) {
			uint32_t np = 1, before = r.rd;
			ABL out = {1, {{ch, sizeof pkts[0] - 12, pkts[packets < NP ? packets : NP - 1] + 12}}};
			APD d = {0, 0, 0};
			st = AudioConverterFillComplexBuffer(conv, ring_proc, &r, &np, &out, &d);
			calls++;
			if (st != 0 && st != NO_MORE) bad++;
			if (np) {
				if (np != 1 || d.start != 0 || !d.size || d.size != out.b[0].size || d.size > 400) bad++;
				if (packets < NP) lens[packets] = d.size;
				packets++;
			}
			if (r.rd == before) { bad++; break; } /* no PCM taken: the receiver would spin */
		}
	}
	CHECK(packets == NP && bad == 0 && r.rd == r.wr, "%u ms of tone -> %u Opus packets (first %u bytes), %u odd, all PCM taken",
	      NP * fpp * 1000 / rate, packets, lens[0], bad);
	CHECK(AudioConverterDispose(conv) == 0 && !strstr(fake_log, "orig"), "microphone converter disposed (not passed on)");
	if (packets != NP) return;
	/* back through the shim's decoder (the unit's avdec_opus): the tone must come out */
	ASBD osrc = {rate, 0x6f707573, 0, 0, fpp, 0, ch, 0, 0}, pcm = {rate, 0x6c70636d, 0xc, 2 * ch, 1, 2 * ch, ch, 16, 0};
	void *dec = NULL;
	if (AudioConverterNew(&osrc, &pcm, &dec) || !dec) { CHECK(0, "Opus decoder for the check"); return; }
	static int16_t outp[2 * 5760];
	double sum = 0;
	uint32_t n = 0, cross = 0;
	int16_t prev = 0;
	for (int i = 0; i < NP; i++) {
		Feed f = {pkts[i] + 12, lens[i], 0};
		uint32_t frames = 5760 / ch;
		ABL out = {1, {{ch, sizeof outp, outp}}};
		AudioConverterFillComplexBuffer(dec, feed, &f, &frames, &out, NULL);
		if (i < 10) continue; /* encoder/decoder start-up */
		for (uint32_t k = 0; k < frames; k++) {
			int16_t v = outp[k * ch];
			sum += (double)v * v, n++;
			if ((v >= 0) != (prev >= 0)) cross++;
			prev = v;
		}
	}
	AudioConverterDispose(dec);
	double rms = n ? __builtin_sqrt(sum / n) : 0, hz = n ? cross * (double)rate / n / 2 : 0;
	CHECK(rms > 3000 && rms < 8000 && hz > 400 && hz < 480, "decoded by avdec_opus: the tone (rms %.0f of 5657, %.0f Hz)", rms, hz);
}

/* a rate Opus does not have: silent frames, nothing crashes */
static void run_mic_fallback(void)
{
	ASBD src = {32000, 0x6c70636d, 0xc, 2, 1, 2, 1, 16, 0}, dst = {32000, 0x6f707573, 0, 0, 640, 0, 1, 0, 0};
	void *conv = NULL;
	fake_log_len = 0; fake_log[0] = 0;
	int32_t st = AudioConverterNew(&src, &dst, &conv);
	CHECK(st == 0 && conv && !strstr(fake_log, "orig New"), "microphone at 32 kHz (no Opus rate): converter still taken (st %d)", st);
	if (st || !conv) return;
	static Ring r;
	r.rd = r.wr = 0, r.bpf = 2;
	r.wr = 640 * 2 * 3;
	uint8_t pkt[64];
	unsigned good = 0;
	for (int i = 0; i < 3; i++) {
		uint32_t np = 1;
		ABL out = {1, {{1, sizeof pkt, pkt}}};
		APD d = {0, 0, 0};
		AudioConverterFillComplexBuffer(conv, ring_proc, &r, &np, &out, &d);
		if (np == 1 && d.size == 3 && pkt[0] == 0xf8 && pkt[1] == 0xff && pkt[2] == 0xfe) good++;
	}
	CHECK(good == 3 && r.rd == r.wr, "  -> silent Opus frames f8 ff fe (%u of 3)", good);
	AudioConverterDispose(conv);
}

static void run_stream_type(void)
{
	long long v102 = 102, v100 = 100, v101 = 101;
	fake_log_len = 0; fake_log[0] = 0;
	_AudioStreamSetProperty((void *)1, "streamType", CFNumberCreate(NULL, 4, &v102));
	_AudioStreamSetProperty((void *)1, "streamType", CFNumberCreate(NULL, 4, &v100));
	_AudioStreamSetProperty((void *)1, "streamType", CFNumberCreate(NULL, 4, &v101));
	_AudioStreamSetProperty((void *)1, "threadPriority", CFNumberCreate(NULL, 4, &v102));
	CHECK(strstr(fake_log, "orig StreamSet streamType=100;CFRelease;orig StreamSet streamType=100;orig StreamSet streamType=101;"
			       "orig StreamSet threadPriority=102;") != NULL,
	      "streamType 102 set as 100 (main-audio device), 100/101 and other properties untouched (%s)", fake_log);
}

static int read_rec(int fd, unsigned char *kind, unsigned char *buf, unsigned *n)
{
	unsigned char h[5];
	size_t got = 0;
	while (got < 5) {
		struct pollfd pf = {fd, POLLIN, 0};
		if (poll(&pf, 1, 1000) <= 0) return -1;
		ssize_t r = read(fd, h + got, 5 - got);
		if (r <= 0) return -1;
		got += (size_t)r;
	}
	*kind = h[0], *n = (unsigned)h[1] << 24 | (unsigned)h[2] << 16 | (unsigned)h[3] << 8 | h[4];
	for (got = 0; got < *n;) {
		struct pollfd pf = {fd, POLLIN, 0};
		if (poll(&pf, 1, 1000) <= 0) return -1;
		ssize_t r = read(fd, buf + got, *n - got);
		if (r <= 0) return -1;
		got += (size_t)r;
	}
	return 0;
}

/* the iAP data stream (type 130): pair-verify session captured, SETUP answered with a listener,
 * frames sealed by Python's `cryptography` (CPAAC_TEST_DS = hex) opened by the unit's CoreUtils,
 * 'comm' packages -> data records */
int32_t PairingSessionDeriveKey(void *, const void *, size_t, const void *, size_t, size_t, void *);
extern char fake_derive[];
typedef struct { unsigned long type; long long v; } TNum;
typedef struct { unsigned long type; int n; const char *k[8]; const void *v[8]; } TDict;
typedef struct { unsigned long type; long n; const void *s[8]; } TArr;
static const void *tget(const TDict *d, const char *k)
{
	for (int i = 0; d && d->type == 9 && i < d->n; i++)
		if (!strcmp(d->k[i], k)) return d->v[i];
	return NULL;
}
static void run_data_stream(int up)
{
	unsigned char key[32], kind, buf[256];
	unsigned n;
	PairingSessionDeriveKey((void *)0x5555, "Control-Salt", 12, "Control-Read-Encryption-Key", 27, 32, key);
	CHECK(strstr(fake_derive, "Control-Salt") != NULL, "pairing key derivation passed on");
	TNum t130 = {10, 130}, seed = {10, -8840445762216148602LL};
	TDict entry = {9, 5, {"type", "clientTypeUUID", "seed", "controlType", "wantsDedicatedSocket"},
		       {&t130, "E9459FD0-BCAD-4C45-820F-1E72447EF2F2", &seed, &t130, &t130}};
	TArr streams = {8, 1, {&entry}};
	TDict req = {9, 1, {"streams"}, {&streams}};
	void *resp = NULL;
	fake_derive[0] = 0;
	CHECK(AirPlayReceiverSessionSetup(NULL, &req, &resp) == 0 && resp, "iAP data stream SETUP passed through");
	if (getenv("CPAAC_OFF")) {
		CHECK(!fake_derive[0], "iAP data stream left to the SDK (switched off)");
		return;
	}
	CHECK(!strcmp(fake_derive, "0x5555 DataStream-Salt9606298311493403014 DataStream-Output-Encryption-Key 32"),
	      "data stream key: captured pair-verify session, unsigned seed in the salt (%s)", fake_derive);
	const TArr *rs = tget(resp, "streams");
	const TDict *re = rs && rs->type == 8 && rs->n == 1 ? rs->s[0] : NULL;
	const TNum *rt = tget(re, "type"), *ri = tget(re, "streamID"), *rp = tget(re, "dataPort");
	int port = rp ? (int)rp->v : 0;
	CHECK(rt && rt->v == 130 && ri && ri->v == 1 && port > 0, "SETUP reply {streams: [{type 130, streamID 1, dataPort %d}]}", port);
	const char *hex = getenv("CPAAC_TEST_DS");
	size_t hl = hex ? strlen(hex) / 2 : 0;
	unsigned char *sealed = malloc(hl + 1);
	for (size_t i = 0; i < hl; i++) {
		int hi = hex[2 * i], lo = hex[2 * i + 1];
		hi = hi <= '9' ? hi - '0' : hi - 'a' + 10, lo = lo <= '9' ? lo - '0' : lo - 'a' + 10;
		sealed[i] = (unsigned char)(hi << 4 | lo);
	}
	int c = socket(AF_INET6, SOCK_STREAM, 0);
	struct sockaddr_in6 a = {.sin6_family = AF_INET6, .sin6_port = htons((uint16_t)port), .sin6_addr = in6addr_loopback};
	int conn = port > 0 && connect(c, (struct sockaddr *)&a, sizeof a) == 0;
	CHECK(conn && hl > 0, "phone side connected to the data port (%zu sealed bytes to send)", hl);
	/* in two writes, split inside a frame */
	if (conn && hl) (void)!write(c, sealed, hl / 2 + 3), usleep(20000), (void)!write(c, sealed + hl / 2 + 3, hl - hl / 2 - 3);
	int r1 = read_rec(up, &kind, buf, &n);
	CHECK(r1 == 0 && kind == 2 && n == 10 && !memcmp(buf, "hello-iap2", 10), "first 'comm' package -> data record (%d, kind %u, %u bytes)", r1, kind, n);
	int r2 = read_rec(up, &kind, buf, &n);
	CHECK(r2 == 0 && kind == 2 && n == 6 && !memcmp(buf, "second", 6), "non-'comm' package skipped, second 'comm' package spans frames -> record (%d, %u bytes)", r2, n);
	close(c);
	free(sealed);
}

static void run_tunnel(void)
{
	const char *dir = getenv("CPAAC_TEST_RUN");
	char up_p[512], down_p[512];
	snprintf(up_p, sizeof up_p, "%s/cptun.up", dir ? dir : "."), snprintf(down_p, sizeof down_p, "%s/cptun.down", dir ? dir : ".");
	int up = open(up_p, O_RDWR | O_NONBLOCK), down = open(down_p, O_RDWR);
	CHECK(up >= 0 && down >= 0, "tunnel FIFOs open (bridge end)");
	if (up < 0 || down < 0) return;
	int session;
	unsigned char kind, buf[256];
	unsigned n;
	fake_log_len = 0; fake_log[0] = 0;
	AirPlayReceiverSessionPlatformControl(&session, 0, "startSession", NULL, NULL, NULL);
	CHECK(strstr(fake_log, "orig PlatformControl startSession") && read_rec(up, &kind, buf, &n) == 0 && kind == 1 && n == 0,
	      "startSession passed on + session-start record to the bridge");
	struct { unsigned long type; long n; unsigned char *p; } blob = {7, 5, (unsigned char *)"hello"};
	struct { void *data; } params = {&blob};
	fake_log_len = 0; fake_log[0] = 0;
	int32_t st = AirPlayReceiverSessionControl(&session, 0, "iAPSendMessage", NULL, &params, NULL);
	CHECK(st == 0 && !strstr(fake_log, "orig") && read_rec(up, &kind, buf, &n) == 0 && kind == 2 && n == 5 && !memcmp(buf, "hello", 5),
	      "phone iAPSendMessage -> data record to the bridge, not passed on (%s)", fake_log);
	st = AirPlayReceiverSessionPlatformControl(&session, 0, "iAPSendMessage", NULL, &params, NULL);
	CHECK(st == 0 && !strstr(fake_log, "orig") && read_rec(up, &kind, buf, &n) == 0 && kind == 2 && n == 5, "same via PlatformControl");
	run_data_stream(up);
	AirPlayReceiverSessionControl(&session, 0, "duckAudio", NULL, NULL, NULL);
	CHECK(strstr(fake_log, "orig SessionControl duckAudio") != NULL, "other session commands passed on");
	fake_log_len = 0; fake_log[0] = 0;
	unsigned char rec_out[9] = {0, 0, 0, 5, 'w', 'o', 'r', 'l', 'd'};
	CHECK(write(down, rec_out, sizeof rec_out) == sizeof rec_out, "bridge record written");
	for (int i = 0; i < 100 && !strstr(fake_log, "send world"); i++) usleep(10000);
	CHECK(strstr(fake_log, "send world") != NULL, "bridge record -> SendiAPMessage to the phone (%s)", fake_log);
	fake_log_len = 0; fake_log[0] = 0;
	AirPlayReceiverSessionPlatformFinalize(&session);
	CHECK(strstr(fake_log, "orig Finalize") && read_rec(up, &kind, buf, &n) == 0 && kind == 3, "session end record + finalize passed on");
	close(up), close(down);
}

/* playout check: the 102 session fields as libAirPlay keeps them (see the shim); 500 reads of 1024
 * frames at 48 kHz with the newest audio 500 ms ahead, except one read 1024 frames short, 3 glitches,
 * one sample-time jump and a latency change. Checked in the log by run.sh. */
static void field(uint8_t *s, unsigned off, uint32_t v) { memcpy(s + off, &v, 4); }
static void run_playout(void)
{
	static uint8_t s[0x2000];
	static int16_t pcm[1024 * 2];
	field(s, 0x61c, 48000), field(s, 0x624, 4), field(s, 0xc90, 5000), field(s, 0x1a10, 48000), field(s, 0x18f4, 48000);
	field(s, 0x394, 0);
	int32_t st = AirPlayReceiverSessionReadAudio(s, 100, 0, 0, pcm, sizeof pcm); /* not 102: not looked at */
	uint32_t latency = 48000;
	for (uint32_t i = 0; i < 500 && st == 0; i++) {
		uint32_t t = 5000 + i * 1024 + (i >= 100 ? 512 : 0);
		int32_t margin = i == 200 ? -1024 : 24000;
		if (i == 200) field(s, 0x1a68, 3);
		if (i == 300) field(s, 0x1a10, latency = 24000);
		field(s, 0x1a24, (t - 5000) - latency + margin);
		field(s, 0x1a2c, (t - 5000) - latency);
		st = AirPlayReceiverSessionReadAudio(s, 102, t, 0, pcm, sizeof pcm);
	}
	CHECK(st == 0, "playout check: 500 reads passed through (st %d)", st);
}

int main(void)
{
	void *arr = NULL;
	/* the order libCarPlayAppFramework's getAudioFormats uses */
	AirPlayInfoArrayAddAudioFormat(&arr, 100, "compatibility", 0x54, 0x8854);
	AirPlayInfoArrayAddAudioFormat(&arr, 101, "compatibility", 0, 0x8000);
	AirPlayInfoArrayAddAudioFormat(&arr, 100, "alert", 0, 0x8000);
	AirPlayInfoArrayAddAudioFormat(&arr, 100, "default", 0x50, 0x50);
	AirPlayInfoArrayAddAudioFormat(&arr, 100, "media", 0, 0x8800);
	AirPlayInfoArrayAddAudioFormat(&arr, 100, "telephony", 0x54, 0x54);
	AirPlayInfoArrayAddAudioFormat(&arr, 100, "speechRecognition", 0x40, 0x40);
	AirPlayInfoArrayAddAudioFormat(&arr, 101, "default", 0, 0x8000);
	printf("formats: %s\n", fake_log);
	CHECK(strstr(fake_log, "fmt 100 media in=0 out=8800;fmt 102 media in=0 out=800000;") != NULL, "102/media AAC-LC 48k entry follows 100/media");
	CHECK(strstr(fake_log, "fmt 100 default in=30000050 out=30000050;") && strstr(fake_log, "fmt 100 alert in=0 out=70008000;") &&
	      strstr(fake_log, "fmt 100 telephony in=30000054 out=30000054;") && strstr(fake_log, "fmt 100 speechRecognition in=30000040 out=30000040;") &&
	      strstr(fake_log, "fmt 101 default in=0 out=70008000;") && strstr(fake_log, "fmt 100 compatibility in=54 out=8854;") &&
	      strstr(fake_log, "fmt 101 compatibility in=0 out=8000;"),
	      "Opus 16/24k both ways on the in/out entries (echo canceller rates), 16/24/48k out on alert/101 default, compatibility stock");
	int n102 = 0;
	for (char *p = fake_log; (p = strstr(p, "fmt 102")); p++) n102++;
	CHECK(n102 == 1, "exactly one 102 entry (%d)", n102);
	{	/* stick iap2_opus48 -> cpaac.opus48: 48 kHz on the microphone entries as well */
		char fl[512];
		const char *dir = getenv("CPAAC_TEST_RUN");
		snprintf(fl, sizeof fl, "%s/cpaac.opus48", dir ? dir : ".");
		int fd = open(fl, O_WRONLY | O_CREAT, 0644);
		if (fd >= 0) close(fd);
		fake_log_len = 0; fake_log[0] = 0;
		AirPlayInfoArrayAddAudioFormat(&arr, 100, "telephony", 0x54, 0x54);
		AirPlayInfoArrayAddAudioFormat(&arr, 100, "alert", 0, 0x8000);
		unlink(fl);
		CHECK(strstr(fake_log, "fmt 100 telephony in=70000054 out=70000054;fmt 100 alert in=0 out=70008000;") != NULL,
		      "with cpaac.opus48: Opus 16/24/48k on telephony too (%s)", fake_log);
	}
	{	/* stick iap2_alertpcm -> cpaac.alertpcm: the output-only entries stay the car's PCM */
		char fl[512];
		const char *dir = getenv("CPAAC_TEST_RUN");
		snprintf(fl, sizeof fl, "%s/cpaac.alertpcm", dir ? dir : ".");
		int fd = open(fl, O_WRONLY | O_CREAT, 0644);
		if (fd >= 0) close(fd);
		fake_log_len = 0; fake_log[0] = 0;
		AirPlayInfoArrayAddAudioFormat(&arr, 100, "alert", 0, 0x8000);
		AirPlayInfoArrayAddAudioFormat(&arr, 100, "telephony", 0x54, 0x54);
		AirPlayInfoArrayAddAudioFormat(&arr, 101, "default", 0, 0x8000);
		unlink(fl);
		CHECK(strstr(fake_log, "fmt 100 alert in=0 out=8000;fmt 100 telephony in=30000054 out=30000054;fmt 101 default in=0 out=8000;") != NULL,
		      "with cpaac.alertpcm: alert/101 default PCM only, telephony keeps Opus (%s)", fake_log);
	}

	fake_log_len = 0; fake_log[0] = 0;
	AirPlayInfoArrayAddAudioLatency(&arr, 100, "compatibility", 0, 0, 0, 0, 1000);
	AirPlayInfoArrayAddAudioLatency(&arr, 100, "default", 0, 0, 0, 0, 2000);
	AirPlayInfoArrayAddAudioLatency(&arr, 100, "media", 0, 0, 0, 0, 3000);
	AirPlayInfoArrayAddAudioLatency(&arr, 101, "default", 0, 0, 0, 0, 4000);
	printf("latencies: %s\n", fake_log);
	CHECK(strstr(fake_log, "lat 100 default out=2000;lat 102 default out=2000;") && strstr(fake_log, "lat 100 media out=3000;lat 102 media out=3000;")
	      && !strstr(fake_log, "lat 102 compatibility") && !strstr(fake_log, "lat 102 default out=4000"), "latencies mirrored for 100/default + 100/media only");

	/* converters the shim must leave alone go to the original */
	ASBD pcm = {16000, 0x6c70636d, 0xc, 2, 1, 2, 1, 16, 0}, eld = {16000, 0x61616365, 0, 0, 480, 0, 1, 0, 0};
	void *c = NULL;
	fake_log_len = 0; fake_log[0] = 0;
	AudioConverterNew(&pcm, &eld, &c);
	AudioConverterDispose(c);
	CHECK(strstr(fake_log, "orig New;orig Dispose;") != NULL, "lpcm -> AAC-ELD encoder passed to the original (%s)", fake_log);
	fake_log_len = 0; fake_log[0] = 0;
	AudioConverterNew(&eld, &pcm, &c);
	CHECK(strstr(fake_log, "orig New") != NULL, "AAC-ELD decoder passed to the original");

	/* /info diagnostics pass the reply through untouched (the dump itself is checked in run.sh) */
	fake_log_len = 0; fake_log[0] = 0;
	void *info = AirPlayCopyServerInfo(NULL, NULL, NULL);
	CHECK(info != NULL && strstr(fake_log, "orig CopyServerInfo;CFRelease;"), "/info reply passed through and dumped (%s)", fake_log);
	uint64_t ft = AirPlayGetFeatures(NULL);
	CHECK(AirPlayGetFeatures(NULL) == ft && (ft == 0x6144540380ULL || ft == 0x6104040280ULL), "features 0x%llx (LIVI bits 8/20/22/30 added unless switched off)", (unsigned long long)ft);

	void *resp = NULL;
	CHECK(AirPlayReceiverSessionSetup(NULL, NULL, &resp) == 0 && resp != NULL, "SETUP passed through (logged)");

	/* session SETUP: the offered features named in cpaac.ids come back as enabledFeatures */
	struct { unsigned long type; long n; const char *s[8]; } offered = {8, 3, {"viewAreas", "iAPChannel", "hevc"}};
	struct { unsigned long type; int n; const char *k[8]; const void *v[8]; } sreq = {9, 1, {"features"}, {&offered}}, *sresp;
	extern char fake_setup_reply[];
	fake_log_len = 0; fake_log[0] = 0;
	resp = NULL;
	CHECK(AirPlayReceiverSessionSetup(NULL, &sreq, &resp) == 0 && resp, "session SETUP passed through");
	sresp = resp;
	if (getenv("CPAAC_OFF")) {
		CHECK(resp == (void *)fake_setup_reply && !strstr(fake_log, "MutableCopy"), "session SETUP reply untouched (switched off)");
	} else {
		const struct { unsigned long type; long n; const char *s[8]; } *ef = NULL;
		for (int i = 0; sresp && i < sresp->n; i++)
			if (strcmp(sresp->k[i], "enabledFeatures") == 0) ef = sresp->v[i];
		CHECK(resp != (void *)fake_setup_reply && strstr(fake_log, "MutableCopy") && ef && ef->n == 1 &&
		      strcmp(ef->s[0], "iAPChannel") == 0 && sresp->n == 3,
		      "session SETUP reply: copy + enabledFeatures [iAPChannel] (altScreen not offered -> left out), ports kept");
		/* a stream SETUP (no "features") and a second pass over a reply that has it are left alone */
		void *r2 = NULL;
		struct { unsigned long type; int n; const char *k[8]; const void *v[8]; } streq = {9, 1, {"streams"}, {&offered}};
		fake_log_len = 0; fake_log[0] = 0;
		AirPlayReceiverSessionSetup(NULL, &streq, &r2);
		CHECK(!strstr(fake_log, "MutableCopy"), "stream SETUP reply untouched");
	}
	fake_log_len = 0; fake_log[0] = 0;
	int32_t hr = HTTPHeader_AddFieldF((void *)0x1234, "Server", "AirTunes/%s", "320.17.6");
	HTTPHeader_AddFieldF(NULL, "X-Float", "%d %s %.2f", 42, "x", 1.5);
	HTTPHeader_AddFieldF(NULL, "X-Many", "%d %d %d %d %d %d %d %d", 1, 2, 3, 4, 5, 6, 7, 8);
	HTTPHeader_AddFieldF(NULL, "Server", "Other/%s", "1");
	printf("headers: %s\n", fake_log);
	const char *want_srv = getenv("CPAAC_OFF") ? "hdr Server: AirTunes/320.17.6;" : "hdr Server: AirTunes/950.7.1;";
	CHECK(hr == 7 && strstr(fake_log, want_srv), "Server header version (%s), return value passed back", want_srv);
	CHECK(strstr(fake_log, "hdr X-Float: 42 x 1.50;") && strstr(fake_log, "hdr X-Many: 1 2 3 4 5 6 7 8;") &&
	      strstr(fake_log, "hdr Server: Other/1;"), "other HTTPHeader_AddFieldF calls untouched (float + stack args)");
	/* receiver identity: key file for the bridge; Bonjour TXT values in line with /info */
	char *pi = NULL;
	CHECK(AirPlayCopyHomeKitPairingIdentity(&pi, NULL) == 0 && pi && !strcmp(pi, "1b240e48-test-pi"), "pairing identity passed through (pi %s)", pi ? pi : "?");
	{
		char pkf[512], got[256] = {0};
		const char *dir = getenv("CPAAC_TEST_RUN");
		snprintf(pkf, sizeof pkf, "%s/cpaac.pk", dir ? dir : ".");
		int fd = open(pkf, O_RDONLY);
		if (fd >= 0) (void)!read(fd, got, sizeof got - 1), close(fd);
		CHECK(!strcmp(got, "pk=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\npi=1b240e48-test-pi\n"),
		      "receiver public key written for the bridge (%s)", got);
	}
	fake_log_len = 0; fake_log[0] = 0;
	TXTRecordSetValue(NULL, "deviceid", 17, "00:00:00:00:00:00");
	TXTRecordSetValue(NULL, "features", 18, "0x44540380,0x61");
	TXTRecordSetValue(NULL, "pi", 16, "1b240e48-test-pi");
	TXTRecordSetValue(NULL, "srcvers", 8, "320.17.6");
	printf("txt: %s\n", fake_log);
	if (getenv("CPAAC_OFF"))
		CHECK(!strcmp(fake_log, "txt deviceid=00:00:00:00:00:00;txt features=0x44540380,0x61;txt pi=1b240e48-test-pi;txt srcvers=320.17.6;"),
		      "Bonjour TXT untouched (switched off)");
	else
		CHECK(!strcmp(fake_log, "txt deviceid=02:00:00:00:00:80;txt features=0x44540380,0x61;txt pi=1b240e48-test-pi;"
					"txt pk=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f;txt srcvers=950.7.1;"),
		      "Bonjour TXT: deviceid from cpaac.ids, pk added after pi, srcvers as in /info, rest untouched");
	run_tunnel();
	run_stream_type();
	run_mic(24000, 1, 480);	/* what the phone chose for Siri (runs 30, 31) */
	run_mic(48000, 1, 960);	/* and for the other mic streams (run 31) */
	run_mic(16000, 1, 320);
	run_mic(48000, 2, 480);	/* 10 ms stereo */
	run_mic(16000, 1, 960);	/* 60 ms */
	run_mic_fallback();
	run_opus(16000, 16000);
	run_opus(24000, 24000);
	run_opus(48000, 16000);
	run_stream(44100, 2);
	run_stream(48000, 2);
	run_stream(44100, 1);
	run_playout();
	printf("%s: %d failure(s)\n", fails ? "FAILED" : "PASSED", fails);
	return fails != 0;
}
