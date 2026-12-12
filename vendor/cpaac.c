/* cpaac.c - wireless CarPlay media audio & session shim for Hyundai/Kia Gen5W_L (AppProjection).
 *
 * Over Wi-Fi the iPhone sends media audio on AirPlay stream type 102 ("MainHigh") as AAC-LC, and
 * only if the receiver advertises it in /info audioFormats. This wired-only SKU lacks both:
 *   1. libCarPlayAppFramework's getAudioFormats emits 8 fixed PCM entries (types 100/101), no 102;
 *   2. libCarPlayMediaFramework's AudioConverter is a stub ('aac ' -> 'lpcm' returns silence).
 *
 * Loaded into AppProjection by bind-mounting over /app/lib/libCarPlayAppFramework.so (which the
 * loader reaches via the trusted /usr/lib symlink even under AT_SECURE=1). AppProjection itself
 * remains the unmodified, signature-checked binary, while this shim links the genuine framework
 * copy by absolute path.
 *
 * Responsibilities:
 *   - Format/latency advertisement: adds type 102 AAC-LC 48 kHz + Opus (16/24 kHz for mic streams
 *     to match the car's echo canceller, 16/24/48 kHz for output-only).
 *   - Audio codecs: decodes AAC-LC / Opus via the unit's GStreamer (avdec_aac / avdec_opus);
 *     encodes microphone PCM -> Opus via statically linked libopus.
 *   - Main-audio routing: maps stream type 102 -> 100 in _AudioStreamSetProperty so media plays
 *     through plug:main_mixer instead of alt-audio.
 *   - Identity & features: sets AirPlay feature bits (8, 20, 22, 30), fills /info deviceID,
 *     bluetoothIDs, sourceVersion, extendedFeatures, and fixes Bonjour TXT records.
 *   - In-session iAP2: bridges iAPSendMessage and the encrypted type-130 data stream to iap2bt.
 *   - Playout fix (2026-12-06): exact-frame timeline (frames=1) + per-handle smoothed snd_pcm_delay
 *     EMA (ema_ms=500) to eliminate 1 ms quantisation and 18 ms burst swings.
 *
 * Kill switch: /run/iap2bt/cpaac.off disables all hooks cleanly.
 * Diagnostics: /run/iap2bt/cpaac.diag enables optional PCM spectral checks and WAV capture.
 *
 * Compile-time options:
 *   -DCPAAC_ALSA_WRITE_HOOKS=1   Enable ALSA write/hw_params diagnostic hooks (off by default).
 *   -DCPAAC_IAP2_LOG_MAX=N       Max /tmp/iAp2Socket frames to hex-log (default 2000).
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <opus.h>

#ifndef CPAAC_ALSA_WRITE_HOOKS
#define CPAAC_ALSA_WRITE_HOOKS 0
#endif
#ifndef CPAAC_IAP2_LOG_MAX
#define CPAAC_IAP2_LOG_MAX 2000
#endif

#define EXPORT __attribute__((visibility("default")))
#define FOURCC(a, b, c, d) (((uint32_t)(a) << 24) | ((uint32_t)(b) << 16) | ((uint32_t)(c) << 8) | (uint32_t)(d))
#define FMT_AAC FOURCC('a', 'a', 'c', ' ')
#define FMT_OPUS FOURCC('o', 'p', 'u', 's')
#define FMT_LPCM FOURCC('l', 'p', 'c', 'm')
#define PROP_MAGIC_COOKIE FOURCC('d', 'm', 'g', 'c')
#define AAC_LC_44K_STEREO (1ULL << 22)
#define AAC_LC_48K_STEREO (1ULL << 23)
#define OPUS_MONO_16K_24K ((1ULL << 28) | (1ULL << 29))
#define OPUS_MONO_ALL (OPUS_MONO_16K_24K | (1ULL << 30))
#define ERR_PARAM ((int32_t)0xffffe5a9)
#define ERR_FORMAT ((int32_t)0xffffe5b1)
#define CONV_MAGIC 0x63706161u
#define FRAMES_PER_PACKET 1024

#ifndef CPAAC_RUNDIR
#define CPAAC_RUNDIR "/run/iap2bt"
#endif
#define OFF_FLAG CPAAC_RUNDIR "/cpaac.off"
#define DIAG_FLAG CPAAC_RUNDIR "/cpaac.diag"
#define LOG_FILE CPAAC_RUNDIR "/cpaac.log"
#define LOG_MAX_BYTES (4u * 1024u * 1024u)
#define OPUS48_FLAG CPAAC_RUNDIR "/cpaac.opus48"
#define ALERTPCM_FLAG CPAAC_RUNDIR "/cpaac.alertpcm"
#define DISPLAY_CONF CPAAC_RUNDIR "/cpaac.display"
#define MARGIN_CONF CPAAC_RUNDIR "/cpaac.margin"
#define SMOOTH_CONF CPAAC_RUNDIR "/cpaac.smooth"
#define DELAY_CONF CPAAC_RUNDIR "/cpaac.delay"
#define NP_DOWN CPAAC_RUNDIR "/cpnp.down"
#define NP_MAX (2u * 1024u * 1024u + 1024u)
#define FRAMES_DEFAULT 1
#define DELAY_DEFAULT_MS 500
#define WAV_DIR CPAAC_RUNDIR
#define WAV_SECONDS 15
#define WAV_FILES 4

/* AirPlay SDK (POSIX) audio types, layouts confirmed in libAirPlay AirPlayAudioFormatToASBD and at
 * the FillComplexBuffer call site (AirPlayReceiverSession, 0x16a5b). */
typedef struct {
	uint32_t rate, fmt, flags, bytes_per_packet, frames_per_packet, bytes_per_frame, channels, bits, reserved;
} ASBD;
typedef struct { uint32_t channels, size; void *data; } ABuf;
typedef struct { uint32_t n; ABuf b[1]; } ABL;
typedef struct { int64_t start; uint32_t var_frames, size; } APD;
typedef int32_t (*InProc)(void *conv, uint32_t *io_packets, ABL *io_data, APD **out_desc, void *user);

/* ---- logging & cached hot-path config ---- */
static pthread_mutex_t g_log_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_log_capped;

static double mono_ms(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static void L(const char *f, ...)
{
	char b[512];
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	int n = snprintf(b, sizeof b, "[%5ld.%03ld] ", (long)ts.tv_sec, ts.tv_nsec / 1000000);
	va_list ap;
	va_start(ap, f);
	n += vsnprintf(b + n, sizeof b - n - 1, f, ap);
	va_end(ap);
	if (n > (int)sizeof b - 2) n = sizeof b - 2;
	b[n++] = '\n';
	pthread_mutex_lock(&g_log_mu);
	int fd = open(LOG_FILE, O_WRONLY | O_APPEND | O_CLOEXEC);
	if (fd >= 0) {
		off_t sz = lseek(fd, 0, SEEK_END);
		if (sz >= (off_t)LOG_MAX_BYTES) {
			if (!g_log_capped) {
				static const char cap_msg[] = "[cpaac] log size cap reached (4 MB) - further logging paused\n";
				(void)!write(fd, cap_msg, sizeof cap_msg - 1);
				g_log_capped = 1;
			}
		} else {
			g_log_capped = 0;
			(void)!write(fd, b, (size_t)n);
		}
		close(fd);
	}
	pthread_mutex_unlock(&g_log_mu);
}

static int disabled(void) { return access(OFF_FLAG, F_OK) == 0; }
static int diag_enabled(void) { return access(DIAG_FLAG, F_OK) == 0; }

/* key=value lines in a run-dir config file (space/tab/CR trimmed); 1 and *out when found */
static int conf_get(const char *path, const char *key, long *out)
{
	FILE *f = fopen(path, "r");
	if (!f) return 0;
	char line[160];
	int found = 0;
	while (fgets(line, sizeof line, f)) {
		char *eq = strchr(line, '=');
		if (!eq) continue;
		*eq = 0;
		char *k = line, *e;
		while (*k == ' ' || *k == '\t') k++;
		e = k + strlen(k);
		while (e > k && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\r' || e[-1] == '\n')) *--e = 0;
		if (strcmp(k, key)) continue;
		*out = strtol(eq + 1, NULL, 0);
		found = 1;
		break;
	}
	fclose(f);
	return found;
}

/* Cached view of hot-path flags/configs (refreshed at most once per second) so audio callbacks
 * never do per-frame fopen/access syscalls. */
typedef struct {
	pthread_mutex_t mu;
	double last_ms;
	int init;
	int off;
	long frames;
	long smooth_ms;
	long delay_ema_ms;
} HotCfg;

static HotCfg g_cfg = {PTHREAD_MUTEX_INITIALIZER, 0, 0, 0, FRAMES_DEFAULT, 0, DELAY_DEFAULT_MS};

static void hot_cfg_get(int *off, long *frames, long *smooth_ms, long *delay_ema_ms)
{
	double now = mono_ms();
	pthread_mutex_lock(&g_cfg.mu);
	if (!g_cfg.init || (now - g_cfg.last_ms) >= 1000.0) {
		g_cfg.off = access(OFF_FLAG, F_OK) == 0;
		long fm = FRAMES_DEFAULT;
		if (conf_get(SMOOTH_CONF, "frames", &fm) && fm == 0) fm = 0;
		g_cfg.frames = fm;
		long sm = 0;
		if (conf_get(SMOOTH_CONF, "max_ms", &sm) && sm < 0) sm = 0;
		g_cfg.smooth_ms = sm;
		long ema = DELAY_DEFAULT_MS;
		if (conf_get(DELAY_CONF, "ema_ms", &ema) && ema < 0) ema = 0;
		g_cfg.delay_ema_ms = ema;
		g_cfg.last_ms = now;
		g_cfg.init = 1;
	}
	if (off) *off = g_cfg.off;
	if (frames) *frames = g_cfg.frames;
	if (smooth_ms) *smooth_ms = g_cfg.smooth_ms;
	if (delay_ema_ms) *delay_ema_ms = g_cfg.delay_ema_ms;
	pthread_mutex_unlock(&g_cfg.mu);
}

/* ---- the originals ---- */
static void *next(const char *name)
{
	void *p = dlsym(RTLD_NEXT, name);
	if (!p) L("no original %s", name);
	return p;
}

/* ---- format advertisement ---- */
typedef int32_t (*AddFmtFn)(void **arr, uint32_t type, const void *audio_type, uint64_t in, uint64_t out);
typedef int32_t (*AddLatFn)(void **arr, uint32_t type, const void *audio_type, uint32_t rate, uint32_t size,
			    uint32_t channels, uint32_t in_us, uint32_t out_us);
typedef const char *(*CFCStrFn)(const void *s, uint32_t enc);

static int is_type(const void *cfstr, const char *want)
{
	static CFCStrFn cstr;
	if (!cstr) cstr = (CFCStrFn)dlsym(RTLD_DEFAULT, "CFStringGetCStringPtr");
	const char *s = (cfstr && cstr) ? cstr(cfstr, 0x08000100 /* kCFStringEncodingUTF8 */) : NULL;
	return s && strcmp(s, want) == 0;
}

EXPORT int32_t AirPlayInfoArrayAddAudioFormat(void **arr, uint32_t type, const void *audio_type, uint64_t in, uint64_t out)
{
	static AddFmtFn real;
	if (!real) real = (AddFmtFn)next("AirPlayInfoArrayAddAudioFormat");
	if (!real) return ERR_PARAM;
	/* as LIVI's receiver: Opus (mono) next to the PCM of the default/alert/telephony/speechRecognition
	 * and 101/default entries, on BOTH sides of the in/out ones. Over Wi-Fi the phone fails the whole
	 * table without it - "Error in creating formats for type 100 / telephony", kParamErr, "Buffered
	 * audio is not supported", no audio SETUP - with Opus out only (run 27) and with stock PCM both
	 * ways (run 29) alike. Opus out is decoded here, Opus in encoded (libopus). The entries with a
	 * microphone get 16/24 kHz only: the car's echo canceller (TseECNR) has tuning files up to 24 kHz
	 * (/etc/ecnr/.../CarPlay_{8000,16000,24000}hz.tsf), and the phone picks the highest rate, so a
	 * 48 kHz call ran with "LGTSE_FilterInit Error", ECNR off: the far end heard itself (run 32).
	 * cpaac.opus48 (stick iap2_opus48) offers 48 kHz there too. Output-only entries keep all three. */
	int both = type == 100 && in && (is_type(audio_type, "default") || is_type(audio_type, "telephony") ||
					 is_type(audio_type, "speechRecognition"));
	int out_only = (type == 100 && is_type(audio_type, "alert")) || (type == 101 && is_type(audio_type, "default"));
	if (!disabled() && out_only && !both && access(ALERTPCM_FLAG, F_OK) == 0) {
		L("audioFormats: %u/%s out 0x%llx - PCM only, no Opus (cpaac.alertpcm)", type,
		  type == 101 ? "default" : "alert", (unsigned long long)out);
		out_only = 0;
	}
	if (!disabled() && (both || out_only)) {
		uint64_t opus = both && access(OPUS48_FLAG, F_OK) != 0 ? OPUS_MONO_16K_24K : OPUS_MONO_ALL;
		L("audioFormats: %u/%s in 0x%llx -> 0x%llx, out 0x%llx -> 0x%llx (+Opus)", type,
		  is_type(audio_type, "default") ? "default" : is_type(audio_type, "alert") ? "alert" :
		  is_type(audio_type, "telephony") ? "telephony" : "speechRecognition",
		  (unsigned long long)in, (unsigned long long)(both ? in | opus : in),
		  (unsigned long long)out, (unsigned long long)(out | opus));
		if (both) in |= opus;
		out |= opus;
	}
	int32_t st = real(arr, type, audio_type, in, out);
	if (st == 0 && type == 100 && is_type(audio_type, "media") && !disabled()) {
		int32_t s2 = real(arr, 102, audio_type, 0, AAC_LC_48K_STEREO);
		L("audioFormats: added type 102 media AAC-LC 48k (status %d; 100/media out=0x%llx)", s2,
		  (unsigned long long)out);
	}
	return st;
}

EXPORT int32_t AirPlayInfoArrayAddAudioLatency(void **arr, uint32_t type, const void *audio_type, uint32_t rate,
					       uint32_t size, uint32_t channels, uint32_t in_us, uint32_t out_us)
{
	static AddLatFn real;
	if (!real) real = (AddLatFn)next("AirPlayInfoArrayAddAudioLatency");
	if (!real) return ERR_PARAM;
	int32_t st = real(arr, type, audio_type, rate, size, channels, in_us, out_us);
	if (st == 0 && type == 100 && (is_type(audio_type, "media") || is_type(audio_type, "default")) && !disabled()) {
		int32_t s2 = real(arr, 102, audio_type, rate, size, channels, in_us, out_us);
		L("audioLatencies: mirrored 100/%s (out %u us) to 102 (status %d)",
		  is_type(audio_type, "media") ? "media" : "default", out_us, s2);
	}
	return st;
}

/* Diagnostics only: the framework's /info screen entry. The call site in
 * libCarPlayAppFramework (getScreenDisplays) fills 9 arguments: the info array, a display id
 * (CFString built from a UUID), a flags word assembled from CarPlayAppFrameworkPrivate fields
 * (0x2/0x4/0x8/0x10), and six numbers taken from the display struct (offsets 0x48, 0x44, 0x8,
 * 0x14, 0x10, 0xc). Logging them shows the resolution/DPI the phone is offered over AirPlay,
 * to compare with the iAP2 DisplayInfo the wired path gets. Behaviour is unchanged. */
typedef int32_t (*AddScreenFn)(void **, const void *, uint32_t, uint32_t, uint32_t, uint32_t,
                               uint32_t, uint32_t, uint32_t);
EXPORT int32_t AirPlayInfoArrayAddScreenDisplay(void **arr, const void *id, uint32_t a, uint32_t b,
                                                uint32_t c, uint32_t d, uint32_t e, uint32_t f, uint32_t g)
{
	static AddScreenFn real;
	if (!real) real = (AddScreenFn)next("AirPlayInfoArrayAddScreenDisplay");
	if (!real) return ERR_PARAM;
	CFCStrFn cstr = (CFCStrFn)dlsym(RTLD_DEFAULT, "CFStringGetCStringPtr");
	const char *s = (id && cstr) ? cstr(id, 0x08000100 /* kCFStringEncodingUTF8 */) : NULL;
	long v;
	int ov = 0;
	if (!disabled()) {
		/* flags = the word built from CarPlayAppFrameworkPrivate (0x2/0x4/0x8/0x10). A wired iAP2
		 * session seeds the display struct with the real panel values and it persists in the process,
		 * which is why the scale comes out right after plugging the cable once; with the wired
		 * reference captured we can seed the same word here and have it right from boot. */
		if (conf_get(DISPLAY_CONF, "flags", &v)) { a = (uint32_t)v; ov = 1; }
		/* n1..n6 are the six numbers AS LOGGED: the flags word is `a`, so n1 -> b ... n6 -> g. The
		 * old build wrote n1 into `a` (the flags) and shifted the rest, so n5=292 n6=110 landed on
		 * the height and the physical width (720 -> 292, 243 -> 110) and mangled the geometry
		 * instead of setting the panel: that is the "smaller screen" the override was blamed for. */
		if (conf_get(DISPLAY_CONF, "n1", &v)) { b = (uint32_t)v; ov = 1; }
		if (conf_get(DISPLAY_CONF, "n2", &v)) { c = (uint32_t)v; ov = 1; }
		if (conf_get(DISPLAY_CONF, "n3", &v)) { d = (uint32_t)v; ov = 1; }
		if (conf_get(DISPLAY_CONF, "n4", &v)) { e = (uint32_t)v; ov = 1; }
		if (conf_get(DISPLAY_CONF, "n5", &v)) { f = (uint32_t)v; ov = 1; }
		if (conf_get(DISPLAY_CONF, "n6", &v)) { g = (uint32_t)v; ov = 1; }
	}
	L("screenDisplay: id='%s' flags=0x%x n1=%u n2=%u n3=%u n4=%u n5=%u n6=%u%s",
	  s ? s : "?", a, b, c, d, e, f, g, ov ? " (cpaac.display)" : "");
	return real(arr, id, a, b, c, d, e, f, g);
}

/* ---- diagnostics: what the phone is actually told ----
 * libAirPlay calls both through its PLT, so we see every /info reply (the audioFormats and
 * audioLatencies as finally serialised, the features word, ...). The first few replies go to the
 * log as a hex binary plist (the unit's CoreUtils CF-lite cannot write XML); the result is passed
 * back untouched. */
typedef void *(*CopyInfoFn)(void *, void *, void *, void *, void *, void *);
typedef uint64_t (*GetFeaturesFn)(void *, void *, void *, void *, void *, void *);
typedef void *(*PlistDataFn)(void *alloc, const void *plist, long format, unsigned long opts, void **err);
#define INFO_DUMPS 6
/* AirPlay feature bits this libAirPlay (built without AAC) leaves out but LIVI's working wireless
 * receiver sets: 8 = screen rotate, 20 = audio format 3 (AAC-LC), 22 = unencrypted audio, 30 = RAOP.
 * Without bit 20 the phone may well ignore our 102/AAC-LC audioFormats entry. */
#define FEATURES_ADD ((1ULL << 8) | (1ULL << 20) | (1ULL << 22) | (1ULL << 30))

static void log_raw(const char *p, long n)
{
	pthread_mutex_lock(&g_log_mu);
	int fd = open(LOG_FILE, O_WRONLY | O_APPEND | O_CLOEXEC);
	if (fd >= 0) {
		while (n > 0) {
			ssize_t w = write(fd, p, (size_t)n);
			if (w <= 0) break;
			p += w, n -= w;
		}
		(void)!write(fd, "\n", 1);
		close(fd);
	}
	pthread_mutex_unlock(&g_log_mu);
}

/* one plist into the log as a "bplist-hex:" line (decode with plistlib) */
static void dump_plist(const char *what, int n_, const void *plist)
{
	PlistDataFn mk = (PlistDataFn)dlsym(RTLD_DEFAULT, "CFPropertyListCreateData");
	long (*len)(const void *) = (long (*)(const void *))dlsym(RTLD_DEFAULT, "CFDataGetLength");
	const char *(*ptr)(const void *) = (const char *(*)(const void *))dlsym(RTLD_DEFAULT, "CFDataGetBytePtr");
	void (*rel)(const void *) = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
	void *bp = (plist && mk && len && ptr && rel) ? mk(NULL, plist, 200 /* kCFPropertyListBinaryFormat_v1_0 */, 0, NULL) : NULL;
	if (!bp) {
		L("%s #%d: %s", what, n_, plist ? "could not serialise" : "(none)");
		return;
	}
	long n = len(bp);
	const unsigned char *p = (const unsigned char *)ptr(bp);
	char *hex = malloc(2 * n + 16);
	if (hex) {
		static const char dig[] = "0123456789abcdef";
		long k = 0;
		memcpy(hex, "bplist-hex: ", 12), k = 12;
		for (long i = 0; i < n; i++) hex[k++] = dig[p[i] >> 4], hex[k++] = dig[p[i] & 15];
		L("%s #%d (%ld bytes binary plist):", what, n_, n);
		log_raw(hex, k);
		free(hex);
	}
	rel(bp);
}

/* ---- receiver identity in /info ----
 * AppProjection hands the framework no HU Bluetooth address and an all-zero device ID, so /info says
 * deviceID "00:00:00:00:00:00" and has no bluetoothIDs, while the bridge's iAP2 CarPlayStartSession
 * names the receiver by its wlan0 MAC (as LIVI does, whose /info carries the same deviceID plus the
 * accessory's Bluetooth MAC). The bridge script writes both into IDS_FILE; we fill them in (only a
 * zero/missing deviceID and a missing bluetoothIDs are touched). */
#define IDS_FILE CPAAC_RUNDIR "/cpaac.ids"

static int mac_ok(const char *m)
{
	for (int i = 0; i < 17; i++)
		if (i % 3 == 2 ? m[i] != ':' : !((m[i] >= '0' && m[i] <= '9') || (m[i] >= 'A' && m[i] <= 'F') || (m[i] >= 'a' && m[i] <= 'f')))
			return 0;
	return m[17] == 0 && strcmp(m, "00:00:00:00:00:00") != 0;
}

static void ids_value(const char *buf, const char *key, char out[18])
{
	out[0] = 0;
	const char *p = strstr(buf, key);
	if (!p) return;
	p += strlen(key);
	size_t n = strcspn(p, "\r\n \t");
	if (n != 17) return;
	memcpy(out, p, 17), out[17] = 0;
	if (!mac_ok(out)) out[0] = 0;
}

/* "sourceVersion=950.7.1" from IDS_FILE: digits and dots only, empty = keep the car's */
static char g_srcvers[16];
static void load_srcvers(void)
{
	char buf[256] = {0};
	int fd = open(IDS_FILE, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return;
	(void)!read(fd, buf, sizeof buf - 1);
	close(fd);
	const char *p = strstr(buf, "sourceVersion=");
	if (!p) return;
	p += 14;
	size_t n = strspn(p, "0123456789.");
	if (n == 0 || n >= sizeof g_srcvers || (p[n] && p[n] != '\n' && p[n] != '\r')) return;
	memcpy(g_srcvers, p, n), g_srcvers[n] = 0;
}

static void fix_ids(void *info)
{
	char buf[256] = {0}, dev[18], bt[18];
	int fd = open(IDS_FILE, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return;
	(void)!read(fd, buf, sizeof buf - 1);
	close(fd);
	ids_value(buf, "deviceID=", dev);
	ids_value(buf, "bluetoothID=", bt);
	void *(*str)(void *, const char *, uint32_t) = (void *(*)(void *, const char *, uint32_t))dlsym(RTLD_DEFAULT, "CFStringCreateWithCString");
	const void *(*get)(const void *, const void *) = (const void *(*)(const void *, const void *))dlsym(RTLD_DEFAULT, "CFDictionaryGetValue");
	void (*set)(void *, const void *, const void *) = (void (*)(void *, const void *, const void *))dlsym(RTLD_DEFAULT, "CFDictionarySetValue");
	int32_t (*append)(void **, const char *, size_t) = (int32_t (*)(void **, const char *, size_t))dlsym(RTLD_DEFAULT, "CFArrayEnsureCreatedAndAppendCString");
	void (*rel)(const void *) = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
	if (!str || !get || !set || !append || !rel) {
		L("ids: CoreUtils functions missing - /info left as is");
		return;
	}
	if (dev[0]) {
		void *k = str(NULL, "deviceID", 0x08000100), *v = str(NULL, dev, 0x08000100);
		const void *cur = k ? get(info, k) : NULL;
		if (k && v && (!cur || is_type(cur, "00:00:00:00:00:00"))) {
			set(info, k, v);
			L("ids: deviceID %s -> %s", cur ? "00:00:00:00:00:00" : "(none)", dev);
		}
		if (k) rel(k);
		if (v) rel(v);
	}
	if (g_srcvers[0]) {
		void *k = str(NULL, "sourceVersion", 0x08000100), *v = str(NULL, g_srcvers, 0x08000100);
		if (k && v) {
			set(info, k, v);
			static int said;
			if (!said++) L("ids: sourceVersion -> %s", g_srcvers);
		}
		if (k) rel(k);
		if (v) rel(v);
	}
	if (bt[0]) {
		void *k = str(NULL, "bluetoothIDs", 0x08000100), *arr = NULL;
		if (k && !get(info, k) && append(&arr, bt, (size_t)-1) == 0 && arr) {
			set(info, k, arr);
			L("ids: bluetoothIDs (none) -> [%s]", bt);
		}
		if (arr) rel(arr);
		if (k) rel(k);
	}
	/* extendedFeatures: LIVI's /info always has [vocoderInfo, enhancedRequestCarUI], this SDK none;
	 * "extendedFeatures=a,b" in IDS_FILE (the script's default; stick iap2_noextfeat = empty) */
	const char *x = strstr(buf, "extendedFeatures=");
	char want[96];
	size_t xn = x ? strcspn(x + 17, "\r\n") : 0;
	if (xn > 0 && xn < sizeof want) {
		memcpy(want, x + 17, xn), want[xn] = 0;
		void *k = str(NULL, "extendedFeatures", 0x08000100), *arr = NULL;
		int ok = k && !get(info, k);
		char *saveptr = NULL;
		for (char *tok = strtok_r(want, ",", &saveptr); ok && tok; tok = strtok_r(NULL, ",", &saveptr))
			ok = append(&arr, tok, (size_t)-1) == 0;
		if (ok && arr) {
			set(info, k, arr);
			static int said;
			if (!said++) L("ids: extendedFeatures (none) -> [%.*s]", (int)xn, x + 17);
		}
		if (arr) rel(arr);
		if (k) rel(k);
	}
}

/* ---- the receiver's identity: public key for the bridge, Bonjour TXT in line with /info ----
 * LIVI hands the phone its receiver's Ed25519 public key twice: in iAP2 CarPlayStartSession
 * (publicKey) and in the _airplay._tcp TXT record (pk). This SDK advertises no pk (TXT keys
 * deviceid, features, fv, flags, model, pi, srcvers) and its deviceid there is 00:00:00:00:00:00
 * while the shim's /info says the wlan0 MAC; the bridge could not learn the key (run 26:
 * CarPlayStartSession pk_len=0). libAirPlay gets "pi" through AirPlayCopyHomeKitPairingIdentity
 * (outIdentifier, outPK[32]) via the PLT; the shim asks the same function for the key and writes
 * "pk=<hex>\npi=<id>" to PK_FILE for the bridge, then fixes the TXT values as they are set. */
#define PK_FILE CPAAC_RUNDIR "/cpaac.pk"
typedef int32_t (*CopyIdentFn)(char **out_id, uint8_t *out_pk);
static char g_pk_hex[65];

EXPORT int32_t AirPlayCopyHomeKitPairingIdentity(char **out_id, uint8_t *out_pk)
{
	static CopyIdentFn real;
	if (!real) real = (CopyIdentFn)next("AirPlayCopyHomeKitPairingIdentity");
	if (!real) return ERR_PARAM;
	int32_t st = real(out_id, out_pk);
	if (st == 0 && !g_pk_hex[0]) {
		uint8_t pk_local[32];
		uint8_t *pk_src = out_pk;
		char *id_local = NULL;
		const char *id_src = (out_id && *out_id) ? *out_id : NULL;
		int ok = (pk_src != NULL);
		if (!ok) {
			if (real(&id_local, pk_local) == 0) {
				pk_src = pk_local;
				if (!id_src) id_src = id_local;
				ok = 1;
			}
		}
		if (ok) {
			for (int i = 0; i < 32; i++) snprintf(g_pk_hex + 2 * i, 3, "%02x", pk_src[i]);
			char buf[256];
			int n = snprintf(buf, sizeof buf, "pk=%s\npi=%s\n", g_pk_hex, id_src ? id_src : "");
			int fd = open(PK_FILE ".tmp", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
			if (fd >= 0) {
				(void)!write(fd, buf, (size_t)n);
				close(fd);
				rename(PK_FILE ".tmp", PK_FILE);
			}
			L("identity: receiver pi %s, public key %.16s... -> %s", id_src ? id_src : "?", g_pk_hex, fd >= 0 ? PK_FILE : "(not written)");
		}
		free(id_local);
	}
	return st;
}

typedef int32_t (*TxtSetFn)(void *txt, const char *key, uint8_t len, const void *value);
EXPORT int32_t TXTRecordSetValue(void *txt, const char *key, uint8_t len, const void *value)
{
	static TxtSetFn real;
	if (!real) real = (TxtSetFn)next("TXTRecordSetValue");
	if (!real) return -65540;	/* kDNSServiceErr_BadParam */
	if (!key || disabled()) return real(txt, key, len, value);
	if (strcmp(key, "deviceid") == 0 && len == 17 && value && memcmp(value, "00:00:00:00:00:00", 17) == 0) {
		char buf[256] = {0}, dev[18];
		int fd = open(IDS_FILE, O_RDONLY | O_CLOEXEC);
		if (fd >= 0) (void)!read(fd, buf, sizeof buf - 1), close(fd);
		ids_value(buf, "deviceID=", dev);
		if (dev[0]) {
			L("Bonjour TXT: deviceid 00:00:00:00:00:00 -> %s (as in /info)", dev);
			return real(txt, key, 17, dev);
		}
	}
	if (strcmp(key, "srcvers") == 0 && g_srcvers[0]) {
		L("Bonjour TXT: srcvers %.*s -> %s", (int)len, value ? (const char *)value : "", g_srcvers);
		return real(txt, key, (uint8_t)strlen(g_srcvers), g_srcvers);
	}
	int32_t st = real(txt, key, len, value);
	if (st == 0 && strcmp(key, "pi") == 0 && g_pk_hex[0]) {
		int32_t s2 = real(txt, "pk", 64, g_pk_hex);
		L("Bonjour TXT: pk %.16s... added (%d)", g_pk_hex, s2);
	}
	return st;
}

EXPORT void *AirPlayCopyServerInfo(void *a, void *b, void *c, void *d, void *e, void *f)
{
	static CopyInfoFn real;
	static int dumps;
	if (!real) real = (CopyInfoFn)next("AirPlayCopyServerInfo");
	if (!real) return NULL;
	void *info = real(a, b, c, d, e, f);
	if (info && !disabled()) fix_ids(info);
	if (!info || dumps >= INFO_DUMPS) return info;
	dumps++;
	dump_plist("/info reply", dumps, info);
	return info;
}

EXPORT uint64_t AirPlayGetFeatures(void *a, void *b, void *c, void *d, void *e, void *f)
{
	static GetFeaturesFn real;
	static uint64_t last = ~0ULL;
	if (!real) real = (GetFeaturesFn)next("AirPlayGetFeatures");
	if (!real) return 0;
	uint64_t v = real(a, b, c, d, e, f), out = disabled() ? v : v | FEATURES_ADD;
	if (out != last) L("features = 0x%llx -> 0x%llx", (unsigned long long)v, (unsigned long long)out);
	last = out;
	return out;
}

/* ---- iAP2 inside the CarPlay session ----
 * Once wireless CarPlay runs, the phone has the car drop Bluetooth (disableBluetooth), which closes
 * the bridge's iAP2 link; like LIVI, the accessory's iAP2 then has to go on inside the session: the
 * phone's iAP2 bytes come as "iAPSendMessage" session commands (which this framework rejects as
 * unsupported) and ours go back with AirPlayReceiverSessionSendiAPMessage. We carry them between
 * the session and the bridge's two FIFOs (iap2-bridge/src/tunnel.rs has the record format):
 *   TUN_UP   us -> bridge: [kind u8][len u32 BE][bytes]; 1 = session started, 2 = phone data, 3 = ended
 *   TUN_DOWN bridge -> us: [len u32 BE][bytes], each one sent as one iAPSendMessage
 * No FIFOs (the script makes them unless the stick says iap2_notunnel) = everything passed on. */
#define TUN_UP CPAAC_RUNDIR "/cptun.up"
#define TUN_DOWN CPAAC_RUNDIR "/cptun.down"
#define TUN_MAX (1 << 20)
typedef int32_t (*SessCtlFn)(void *session, uint32_t flags, const void *cmd, const void *qual, const void *params, void **out);
typedef void (*SessFinFn)(void *session);
typedef int32_t (*SendIapFn)(void *session, const void *data, void *completion, void *ctx);

static pthread_mutex_t g_tun_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_sess_mu = PTHREAD_RECURSIVE_MUTEX_INITIALIZER_NP;
static pthread_once_t g_tun_once = PTHREAD_ONCE_INIT;
static int g_tun_up = -1;
static void *g_session;
static unsigned long g_tun_in, g_tun_out, g_tun_fail;

static const void *cfkey(const char *s)
{
	void *(*str)(void *, const char *, uint32_t) = (void *(*)(void *, const char *, uint32_t))dlsym(RTLD_DEFAULT, "CFStringCreateWithCString");
	return str ? str(NULL, s, 0x08000100) : NULL;
}

static int read_full(int fd, void *p, size_t n)
{
	while (n) {
		ssize_t r = read(fd, p, n);
		if (r <= 0) {
			if (r < 0 && errno == EINTR) continue;
			return -1;
		}
		p = (char *)p + r, n -= (size_t)r;
	}
	return 0;
}

/* bridge -> phone */
static void *tun_down_thread(void *arg)
{
	int fd = (int)(intptr_t)arg;
	SendIapFn send = (SendIapFn)dlsym(RTLD_DEFAULT, "AirPlayReceiverSessionSendiAPMessage");
	void *(*mk)(void *, const void *, long) = (void *(*)(void *, const void *, long))dlsym(RTLD_DEFAULT, "CFDataCreate");
	void (*rel)(const void *) = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
	unsigned char *buf = malloc(TUN_MAX);
	if (!send || !mk || !rel || !buf) {
		L("tunnel: SendiAPMessage/CFDataCreate missing - bridge->phone direction off");
		free(buf);
		close(fd);
		return NULL;
	}
	for (;;) {
		unsigned char h[4];
		if (read_full(fd, h, 4)) { sleep(1); continue; }
		uint32_t n = (uint32_t)h[0] << 24 | (uint32_t)h[1] << 16 | (uint32_t)h[2] << 8 | h[3];
		if (n > TUN_MAX || read_full(fd, buf, n)) {
			L("tunnel: bad record from the bridge (%u bytes) - direction off", n);
			free(buf);
			close(fd);
			return NULL;
		}
		void *d = mk(NULL, buf, n);
		int32_t st = -1;
		int had_session = 0;
		pthread_mutex_lock(&g_sess_mu);
		if (g_session) {
			had_session = 1;
			st = d ? send(g_session, d, NULL, NULL) : -1;
		}
		pthread_mutex_unlock(&g_sess_mu);
		if (d) rel(d);
		if (!had_session) {
			L("tunnel: %u bytes from the bridge with no session - dropped", n);
			continue;
		}
		g_tun_out++;
		if (st != 0) g_tun_fail++;
		if (g_tun_out <= 3 || (st != 0 && g_tun_fail <= 5) || g_tun_out % 500 == 0)
			L("tunnel: -> phone %u bytes (SendiAPMessage %d; %lu out, %lu failed, %lu in)", n, st, g_tun_out, g_tun_fail, g_tun_in);
	}
}

static void tun_open(void)
{
	int up = open(TUN_UP, O_RDWR | O_NONBLOCK | O_CLOEXEC), down = up >= 0 ? open(TUN_DOWN, O_RDWR | O_CLOEXEC) : -1;
	pthread_t t;
	if (up < 0 || down < 0) {
		if (up >= 0) close(up);
		L("tunnel: no FIFOs at %s - iAP2 inside the session off", TUN_UP);
		return;
	}
	if (pthread_create(&t, NULL, tun_down_thread, (void *)(intptr_t)down) != 0) {
		close(up), close(down);
		L("tunnel: thread failed - off");
		return;
	}
	pthread_detach(t);
	g_tun_up = up;
	L("tunnel: FIFOs open - iAP2 inside the CarPlay session on");
}

/* phone/session -> bridge; never blocks the AirPlay thread for long */
static int tun_send(uint8_t kind, const void *data, uint32_t n)
{
	pthread_once(&g_tun_once, tun_open);
	if (g_tun_up < 0) return -1;
	unsigned char h[5] = {kind, (unsigned char)(n >> 24), (unsigned char)(n >> 16), (unsigned char)(n >> 8), (unsigned char)n};
	const unsigned char *parts[2] = {h, data};
	size_t lens[2] = {5, n};
	int ok = 0, waited = 0;
	pthread_mutex_lock(&g_tun_mu);
	for (int i = 0; i < 2 && waited < 1000; i++) {
		size_t off = 0;
		while (off < lens[i] && waited < 1000) {
			ssize_t w = write(g_tun_up, parts[i] + off, lens[i] - off);
			if (w > 0) { off += (size_t)w; continue; }
			if (w < 0 && errno != EAGAIN && errno != EINTR) { waited = 1000; break; }
			struct pollfd pf = {g_tun_up, POLLOUT, 0};
			poll(&pf, 1, 50), waited += 50;
		}
		ok = off == lens[i];
	}
	pthread_mutex_unlock(&g_tun_mu);
	if (!ok) L("tunnel: bridge not reading - %u bytes (kind %u) lost", n, kind);
	return ok ? 0 : -1;
}

static int is_session_data(const void *params, const unsigned char **p, long *n)
{
	static const void *k_data;
	const void *(*get)(const void *, const void *) = (const void *(*)(const void *, const void *))dlsym(RTLD_DEFAULT, "CFDictionaryGetValue");
	unsigned long (*tid)(const void *) = (unsigned long (*)(const void *))dlsym(RTLD_DEFAULT, "CFGetTypeID");
	unsigned long (*dtid)(void) = (unsigned long (*)(void))dlsym(RTLD_DEFAULT, "CFDataGetTypeID");
	long (*len)(const void *) = (long (*)(const void *))dlsym(RTLD_DEFAULT, "CFDataGetLength");
	const unsigned char *(*ptr)(const void *) = (const unsigned char *(*)(const void *))dlsym(RTLD_DEFAULT, "CFDataGetBytePtr");
	if (!k_data) k_data = cfkey("data");
	if (!params || !k_data || !get || !tid || !dtid || !len || !ptr) return 0;
	const void *d = get(params, k_data);
	if (!d || tid(d) != dtid()) return 0;
	*p = ptr(d), *n = len(d);
	return *n >= 0;
}

typedef const void *(*SessCopyPropFn)(void *session, uint32_t flags, const void *prop, void *qual, int32_t *out_err);
typedef uint8_t (*CFNumValFn)(const void *num, long type, void *out);
static SessCopyPropFn g_sess_copy_prop;
static CFNumValFn g_cf_num_val;
static void (*g_cf_rel)(const void *);
static const void *g_k_tt;
static pthread_once_t g_tt_once = PTHREAD_ONCE_INIT;

static void init_sess_tt(void)
{
	g_sess_copy_prop = (SessCopyPropFn)dlsym(RTLD_DEFAULT, "AirPlayReceiverSessionCopyProperty");
	g_cf_num_val = (CFNumValFn)dlsym(RTLD_DEFAULT, "CFNumberGetValue");
	g_cf_rel = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
	g_k_tt = cfkey("transportType");
}

/* AirPlay NetTransportType (libAirPlay AirPlayReceiverSessionSendiAPMessage): WiFi=0x02, BTLE=0x20,
 * WiFiDirect=0x40 are wireless; USB=0x08, Ethernet=0x01, Direct=0x10 are wired. If unavailable
 * (e.g. NULL test session or unit-test stubs without CopyProperty), treat as wireless. */
static int session_is_wireless(void *session)
{
	if (!session) return 1;
	pthread_once(&g_tt_once, init_sess_tt);
	if (!g_sess_copy_prop || !g_cf_num_val || !g_cf_rel || !g_k_tt) return 1;
	int32_t err = 0;
	const void *v = g_sess_copy_prop(session, 0, g_k_tt, NULL, &err);
	if (!v) return 1;
	int32_t tt = 0;
	int ok = (err == 0) && g_cf_num_val(v, 3 /* kCFNumberSInt32Type */, &tt) != 0;
	g_cf_rel(v);
	if (!ok) return 1;
	return tt == 0x02 || tt == 0x20 || tt == 0x40;
}

/* returns 1 if the command was ours (iAPSendMessage carried to the bridge) */
static int session_command(void *session, const void *cmd, const void *params, const char *via)
{
	static char seen[24][32];
	static int nseen;
	static CFCStrFn cstr;
	if (!cstr) cstr = (CFCStrFn)dlsym(RTLD_DEFAULT, "CFStringGetCStringPtr");
	const char *name = cmd && cstr ? cstr(cmd, 0x08000100) : NULL;
	if (!name) return 0;
	int known = 0;
	for (int i = 0; i < nseen; i++) known |= strcmp(seen[i], name) == 0;
	if (!known && nseen < 24) {
		snprintf(seen[nseen++], sizeof seen[0], "%s", name);
		L("session command \"%s\" (via %s)", name, via);
	}
	if (disabled()) return 0;
	if (strcmp(name, "startSession") == 0) {
		if (!session_is_wireless(session)) {
			L("tunnel: wired session %p - leaving iAP2 to USB", session);
			return 0;
		}
		pthread_mutex_lock(&g_sess_mu);
		g_session = session;
		pthread_mutex_unlock(&g_sess_mu);
		tun_send(1, NULL, 0);
		return 0;
	}
	if (strcmp(name, "iAPSendMessage") != 0) return 0;
	if (!session_is_wireless(session)) return 0;
	const unsigned char *p;
	long n;
	if (!is_session_data(params, &p, &n)) {
		L("tunnel: iAPSendMessage without a data blob - passed on");
		return 0;
	}
	pthread_mutex_lock(&g_sess_mu);
	if (!g_session) g_session = session;
	pthread_mutex_unlock(&g_sess_mu);
	if (tun_send(2, p, (uint32_t)n) != 0) return 0;
	if (++g_tun_in <= 3 || g_tun_in % 500 == 0) L("tunnel: <- phone %ld bytes (%lu in)", n, g_tun_in);
	return 1;
}

EXPORT int32_t AirPlayReceiverSessionControl(void *session, uint32_t flags, const void *cmd, const void *qual, const void *params, void **out)
{
	static SessCtlFn real;
	if (!real) real = (SessCtlFn)next("AirPlayReceiverSessionControl");
	if (session_command(session, cmd, params, "SessionControl")) return 0;
	return real ? real(session, flags, cmd, qual, params, out) : ERR_PARAM;
}

EXPORT int32_t AirPlayReceiverSessionPlatformControl(void *session, uint32_t flags, const void *cmd, const void *qual, const void *params, void **out)
{
	static SessCtlFn real;
	if (!real) real = (SessCtlFn)next("AirPlayReceiverSessionPlatformControl");
	if (session_command(session, cmd, params, "PlatformControl")) return 0;
	return real ? real(session, flags, cmd, qual, params, out) : ERR_PARAM;
}

EXPORT void AirPlayReceiverSessionPlatformFinalize(void *session)
{
	static SessFinFn real;
	if (!real) real = (SessFinFn)next("AirPlayReceiverSessionPlatformFinalize");
	int ended = 0;
	pthread_mutex_lock(&g_sess_mu);
	if (session && session == g_session) {
		g_session = NULL;
		ended = 1;
	}
	pthread_mutex_unlock(&g_sess_mu);
	if (ended) {
		tun_send(3, NULL, 0);
		L("tunnel: session ended (%lu in, %lu out, %lu failed)", g_tun_in, g_tun_out, g_tun_fail);
	}
	if (real) real(session);
}

/* the phone's SETUP requests (session, then streams) and the receiver's replies, for comparing
 * with LIVI's receiver (which e.g. answers the phone's offered "features" with "enabledFeatures") */
#define SETUP_DUMPS 8
typedef int32_t (*SessSetupFn)(void *session, const void *request, void **response);

/* The session SETUP reply of this SDK carries no "enabledFeatures": the phone offers iAPChannel
 * (iAP2 inside the session) and is never told it was accepted. LIVI echoes it (with viewAreas) and
 * gets audio over Wi-Fi; this car gets audio only over USB, where iAP2 has its own link. Echo the
 * features named by "enabledFeatures=a,b" in IDS_FILE that the phone offered (session SETUP only). */
static void enable_features(const void *request, void **response)
{
	char buf[256] = {0}, want[96];
	int fd = open(IDS_FILE, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return;
	(void)!read(fd, buf, sizeof buf - 1);
	close(fd);
	const char *p = strstr(buf, "enabledFeatures=");
	if (!p) return;
	p += 16;
	size_t n = strcspn(p, "\r\n");
	if (n == 0 || n >= sizeof want) return;
	memcpy(want, p, n), want[n] = 0;
	void *(*str)(void *, const char *, uint32_t) = (void *(*)(void *, const char *, uint32_t))dlsym(RTLD_DEFAULT, "CFStringCreateWithCString");
	const void *(*get)(const void *, const void *) = (const void *(*)(const void *, const void *))dlsym(RTLD_DEFAULT, "CFDictionaryGetValue");
	void (*set)(void *, const void *, const void *) = (void (*)(void *, const void *, const void *))dlsym(RTLD_DEFAULT, "CFDictionarySetValue");
	void *(*mcopy)(void *, long, const void *) = (void *(*)(void *, long, const void *))dlsym(RTLD_DEFAULT, "CFDictionaryCreateMutableCopy");
	long (*count)(const void *) = (long (*)(const void *))dlsym(RTLD_DEFAULT, "CFArrayGetCount");
	const void *(*at)(const void *, long) = (const void *(*)(const void *, long))dlsym(RTLD_DEFAULT, "CFArrayGetValueAtIndex");
	unsigned long (*tid)(const void *) = (unsigned long (*)(const void *))dlsym(RTLD_DEFAULT, "CFGetTypeID");
	unsigned long (*atid)(void) = (unsigned long (*)(void))dlsym(RTLD_DEFAULT, "CFArrayGetTypeID");
	int32_t (*append)(void **, const char *, size_t) = (int32_t (*)(void **, const char *, size_t))dlsym(RTLD_DEFAULT, "CFArrayEnsureCreatedAndAppendCString");
	void (*rel)(const void *) = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
	if (!str || !get || !set || !mcopy || !count || !at || !tid || !atid || !append || !rel) {
		L("enabledFeatures: CoreUtils functions missing - SETUP reply left as is");
		return;
	}
	void *kf = str(NULL, "features", 0x08000100), *ke = str(NULL, "enabledFeatures", 0x08000100);
	const void *offered = kf ? get(request, kf) : NULL;
	void *arr = NULL, *copy = NULL;
	char said[96] = "";
	if (!offered || tid(offered) != atid() || !ke || get(*response, ke)) goto out;
	char *saveptr = NULL;
	for (char *tok = strtok_r(want, ",", &saveptr); tok; tok = strtok_r(NULL, ",", &saveptr)) {
		long i, c = count(offered);
		for (i = 0; i < c && !is_type(at(offered, i), tok); i++) ;
		if (i == c) continue;
		if (append(&arr, tok, (size_t)-1) != 0) goto out;
		snprintf(said + strlen(said), sizeof said - strlen(said), "%s%s", said[0] ? ", " : "", tok);
	}
	if (!arr || !(copy = mcopy(NULL, 0, *response))) goto out;
	set(copy, ke, arr);
	rel(*response);
	*response = copy;
	L("enabledFeatures: [%s] added to the session SETUP reply", said);
out:
	if (arr) rel(arr);
	if (kf) rel(kf);
	if (ke) rel(ke);
}

/* ---- the iAP data stream (type 130) ----
 * Once told iAPChannel is enabled, the phone sends its iAP2 bytes on a stream of its own: a SETUP
 * {type 130, clientTypeUUID E9459FD0-..., seed, wantsDedicatedSocket} for a TCP connection to the
 * receiver. This SDK has no type 130 (it answers {} and the phone tears the session down, run 24),
 * so the shim serves it as LIVI does (livi-cp iap_tunnel.rs): a listener, reply {type 130,
 * streamID 1, dataPort}; the phone's side is ChaCha20-Poly1305 frames [len u16 LE][ct][tag 16]
 * (aad = the 2 length bytes, 64-bit nonce = frame counter) under HKDF-SHA512(pair-verify secret,
 * "DataStream-Salt<seed>", "DataStream-Output-Encryption-Key"), carrying packages
 * [size u32 BE][kind][0 x8][type][reply token u64][0 x4][body]; 'comm' bodies are iAP2 bytes and
 * go to the bridge as tunnel data records. Our replies still go as iAPSendMessage (as LIVI's). */
#define IAP_STREAM_UUID "E9459FD0-BCAD-4C45-820F-1E72447EF2F2"
typedef int32_t (*DeriveFn)(void *ps, const void *salt, size_t salt_len, const void *info, size_t info_len,
			    size_t key_len, void *out);
static void *g_pairing;		/* pair-verify session of the connection that derived control keys */

EXPORT int32_t PairingSessionDeriveKey(void *ps, const void *salt, size_t salt_len, const void *info, size_t info_len,
				       size_t key_len, void *out)
{
	static DeriveFn real;
	if (!real) real = (DeriveFn)next("PairingSessionDeriveKey");
	if (!real) return ERR_PARAM;
	if (salt && salt_len == 12 && memcmp(salt, "Control-Salt", 12) == 0 && ps != g_pairing) {
		g_pairing = ps;
		L("pairing: control keys derived (session %p) - kept for the iAP data stream", ps);
	}
	return real(ps, salt, salt_len, info, info_len, key_len, out);
}

typedef int32_t (*OpenFn)(const uint8_t *key, const uint8_t *nonce, const void *aad, size_t aad_len,
			  const void *ct, size_t ct_len, void *pt, const uint8_t *tag);
struct ds { int lfd; unsigned gen; uint8_t key[32]; };
static volatile unsigned g_ds_gen;
static unsigned long g_ds_in;

static void ds_packages(unsigned char *plain, size_t *have)
{
	size_t off = 0;
	while (*have - off >= 32) {
		const unsigned char *h = plain + off;
		uint32_t size = (uint32_t)h[0] << 24 | (uint32_t)h[1] << 16 | (uint32_t)h[2] << 8 | h[3];
		if (size < 32 || size > (1u << 22)) {
			L("iAP data stream: implausible package size %u - dropping the buffer", size);
			*have = 0;
			return;
		}
		if (*have - off < size) break;
		if (memcmp(h + 16, "comm", 4) == 0 && size > 32) {
			if (++g_ds_in <= 3 || g_ds_in % 500 == 0) L("iAP data stream: <- phone %u bytes (%lu in)", size - 32, g_ds_in);
			tun_send(2, h + 32, size - 32);
		} else if (g_ds_in < 3) {
			L("iAP data stream: package '%.4s' kind '%.4s' (%u bytes) skipped", (const char *)h + 16, (const char *)h + 4, size - 32);
		}
		off += size;
	}
	memmove(plain, plain + off, *have - off);
	*have -= off;
}

static void *ds_thread(void *arg)
{
	struct ds *d = arg;
	OpenFn open_frame = (OpenFn)dlsym(RTLD_DEFAULT, "chacha20_poly1305_decrypt_all_64x64");
	unsigned char *sealed = malloc(0x4000 + 18 + 65536), *plain = malloc(1u << 23);
	while (open_frame && sealed && plain && d->gen == g_ds_gen) {
		struct pollfd pf = {d->lfd, POLLIN, 0};
		int pr = poll(&pf, 1, 500);
		if (pr == 0) continue;
		if (pr < 0) {
			if (errno == EINTR) continue;
			break;
		}
		if (d->gen != g_ds_gen) break;
		int cfd = accept(d->lfd, NULL, NULL);
		if (cfd < 0) {
			if (errno == EINTR || errno == EAGAIN) continue;
			break;
		}
		if (d->gen != g_ds_gen) { close(cfd); break; }
		L("iAP data stream: phone connected");
		size_t have = 0, phave = 0;
		uint64_t ctr = 0;
		for (;;) {
			ssize_t r = read(cfd, sealed + have, 0x4000 + 18 + 65536 - have);
			if (r <= 0) break;
			have += (size_t)r;
			size_t off = 0;
			int bad = 0;
			while (have - off >= 2) {
				size_t len = sealed[off] | (size_t)sealed[off + 1] << 8;
				if (have - off < 2 + len + 16) break;
				unsigned char nonce[8];
				for (int i = 0; i < 8; i++) nonce[i] = (unsigned char)(ctr >> (8 * i));
				if (phave + len > (1u << 23) ||
				    open_frame(d->key, nonce, sealed + off, 2, sealed + off + 2, len, plain + phave, sealed + off + 2 + len) != 0) {
					bad = 1;
					break;
				}
				ctr++, phave += len, off += 2 + len + 16;
			}
			if (bad) {
				L("iAP data stream: frame %llu failed to decrypt - closing", (unsigned long long)ctr);
				break;
			}
			memmove(sealed, sealed + off, have - off);
			have -= off;
			ds_packages(plain, &phave);
		}
		close(cfd);
		L("iAP data stream: connection closed (%llu frames)", (unsigned long long)ctr);
	}
	if (!open_frame) L("iAP data stream: chacha20_poly1305_decrypt_all_64x64 missing");
	close(d->lfd);
	free(sealed), free(plain), free(d);
	return NULL;
}

/* the SETUP's streams[] entry for the iAP data stream, if any: its seed */
static int iap_stream_seed(const void *request, uint64_t *seed)
{
	void *(*str)(void *, const char *, uint32_t) = (void *(*)(void *, const char *, uint32_t))dlsym(RTLD_DEFAULT, "CFStringCreateWithCString");
	const void *(*get)(const void *, const void *) = (const void *(*)(const void *, const void *))dlsym(RTLD_DEFAULT, "CFDictionaryGetValue");
	long (*count)(const void *) = (long (*)(const void *))dlsym(RTLD_DEFAULT, "CFArrayGetCount");
	const void *(*at)(const void *, long) = (const void *(*)(const void *, long))dlsym(RTLD_DEFAULT, "CFArrayGetValueAtIndex");
	int (*num)(const void *, long, void *) = (int (*)(const void *, long, void *))dlsym(RTLD_DEFAULT, "CFNumberGetValue");
	void (*rel)(const void *) = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
	if (!str || !get || !count || !at || !num || !rel) return 0;
	void *ks = str(NULL, "streams", 0x08000100), *kt = str(NULL, "type", 0x08000100),
	     *ku = str(NULL, "clientTypeUUID", 0x08000100), *kd = str(NULL, "seed", 0x08000100);
	int found = 0;
	const void *streams = ks ? get(request, ks) : NULL;
	for (long i = 0; streams && kt && ku && kd && i < count(streams) && !found; i++) {
		const void *e = at(streams, i), *t = get(e, kt), *u = get(e, ku), *sd = get(e, kd);
		int64_t type = 0, v = 0;
		if (t && num(t, 4 /* kCFNumberSInt64Type */, &type) && type == 130 && u && is_type(u, IAP_STREAM_UUID) &&
		    sd && num(sd, 4, &v))
			*seed = (uint64_t)v, found = 1;
	}
	if (ks) rel(ks);
	if (kt) rel(kt);
	if (ku) rel(ku);
	if (kd) rel(kd);
	return found;
}

/* {streams: [{type: 130, streamID: 1, dataPort: port}]} */
static void *ds_reply(int port)
{
	void *(*str)(void *, const char *, uint32_t) = (void *(*)(void *, const char *, uint32_t))dlsym(RTLD_DEFAULT, "CFStringCreateWithCString");
	void *(*mdict)(void *, long, const void *, const void *) = (void *(*)(void *, long, const void *, const void *))dlsym(RTLD_DEFAULT, "CFDictionaryCreateMutable");
	void *(*marr)(void *, long, const void *) = (void *(*)(void *, long, const void *))dlsym(RTLD_DEFAULT, "CFArrayCreateMutable");
	void (*add)(void *, const void *) = (void (*)(void *, const void *))dlsym(RTLD_DEFAULT, "CFArrayAppendValue");
	void *(*mnum)(void *, long, const void *) = (void *(*)(void *, long, const void *))dlsym(RTLD_DEFAULT, "CFNumberCreate");
	void (*set)(void *, const void *, const void *) = (void (*)(void *, const void *, const void *))dlsym(RTLD_DEFAULT, "CFDictionarySetValue");
	void (*rel)(const void *) = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
	const void *kcb = dlsym(RTLD_DEFAULT, "kCFLDictionaryKeyCallBacksCFLTypes"),
		   *vcb = dlsym(RTLD_DEFAULT, "kCFLDictionaryValueCallBacksCFLTypes"),
		   *acb = dlsym(RTLD_DEFAULT, "kCFLArrayCallBacksCFLTypes");
	if (!str || !mdict || !marr || !add || !mnum || !set || !rel || !kcb || !vcb || !acb) return NULL;
	void *top = mdict(NULL, 0, kcb, vcb), *arr = marr(NULL, 0, acb), *e = mdict(NULL, 0, kcb, vcb);
	const char *keys[3] = {"type", "streamID", "dataPort"};
	int64_t vals[3] = {130, 1, port};
	void *k = NULL;
	if (!top || !arr || !e) goto fail;
	for (int i = 0; i < 3; i++) {
		void *kk = str(NULL, keys[i], 0x08000100), *n = mnum(NULL, 4, &vals[i]);
		if (kk && n) set(e, kk, n);
		if (kk) rel(kk);
		if (n) rel(n);
	}
	add(arr, e);
	if ((k = str(NULL, "streams", 0x08000100))) set(top, k, arr), rel(k);
	rel(e), rel(arr);
	return top;
fail:
	if (top) rel(top);
	if (arr) rel(arr);
	if (e) rel(e);
	return NULL;
}

static void data_stream_setup(const void *request, void **response)
{
	uint64_t seed = 0;
	if (!iap_stream_seed(request, &seed)) return;
	static DeriveFn derive;
	if (!derive) derive = (DeriveFn)next("PairingSessionDeriveKey");
	if (!g_pairing || !derive) {
		L("iAP data stream: SETUP but no pair-verify session seen - left to the SDK");
		return;
	}
	struct ds *d = calloc(1, sizeof *d);
	char salt[48];
	int n = snprintf(salt, sizeof salt, "DataStream-Salt%llu", (unsigned long long)seed);
	static const char info[] = "DataStream-Output-Encryption-Key";
	if (!d || derive(g_pairing, salt, (size_t)n, info, sizeof info - 1, 32, d->key) != 0) {
		L("iAP data stream: key derivation failed");
		free(d);
		return;
	}
	d->lfd = socket(AF_INET6, SOCK_STREAM | SOCK_CLOEXEC, 0);
	int no = 0, yes = 1;
	struct sockaddr_in6 a = {.sin6_family = AF_INET6};
	socklen_t al = sizeof a;
	if (d->lfd < 0 || setsockopt(d->lfd, IPPROTO_IPV6, IPV6_V6ONLY, &no, sizeof no) != 0 ||
	    setsockopt(d->lfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes) != 0 || bind(d->lfd, (struct sockaddr *)&a, sizeof a) != 0 ||
	    listen(d->lfd, 2) != 0 || getsockname(d->lfd, (struct sockaddr *)&a, &al) != 0) {
		L("iAP data stream: listener failed (errno %d)", errno);
		if (d->lfd >= 0) close(d->lfd);
		free(d);
		return;
	}
	int port = ntohs(a.sin6_port);
	void *reply = ds_reply(port);
	if (!reply) {
		L("iAP data stream: could not build the SETUP reply");
		close(d->lfd), free(d);
		return;
	}
	d->gen = ++g_ds_gen;	/* an earlier listener's thread ends at its next accept */
	pthread_t t;
	if (pthread_create(&t, NULL, ds_thread, d) != 0) {
		L("iAP data stream: thread failed");
		close(d->lfd), free(d);
		void (*rel)(const void *) = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
		if (rel) rel(reply);
		return;
	}
	pthread_detach(t);
	void (*rel)(const void *) = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
	if (*response && rel) rel(*response);
	*response = reply;
	L("iAP data stream: SETUP answered - listening on port %d (seed %llu)", port, (unsigned long long)seed);
}

EXPORT int32_t AirPlayReceiverSessionSetup(void *session, const void *request, void **response)
{
	static SessSetupFn real;
	static int dumps;
	if (!real) real = (SessSetupFn)next("AirPlayReceiverSessionSetup");
	if (!real) return ERR_PARAM;
	int32_t st = real(session, request, response);
	if (st == 0 && request && response && !disabled()) {
		if (session_is_wireless(session)) {
			if (*response) enable_features(request, response);
			data_stream_setup(request, response);
		} else {
			static void *last_wired;
			if (__atomic_exchange_n(&last_wired, session, __ATOMIC_RELAXED) != session)
				L("SETUP: wired session %p - leaving enabledFeatures/type-130 untouched", session);
		}
	}
	if (dumps < SETUP_DUMPS) {
		dumps++;
		L("SETUP #%d: status %d", dumps, st);
		dump_plist("SETUP request", dumps, request);
		dump_plist("SETUP response", dumps, response ? *response : NULL);
	}
	return st;
}

/* ---- the RTSP "Server: AirTunes/<version>" header ----
 * libAirPlay adds it with HTTPHeader_AddFieldF(hdr, "Server", "AirTunes/%s", "320.17.6") (libCoreUtils,
 * variadic, through the PLT). Our entry point is a tail-jump trampoline: it saves the argument
 * registers (and xmm0-7), asks srv_arg() whether this is that header, swaps the 4th argument (the version) if so,
 * restores everything and jumps to the real function - every other call passes untouched. */
__attribute__((visibility("hidden"))) void *g_addf_real;
__attribute__((visibility("hidden"), used)) const char *srv_arg(const char *name, const char *fmt, const char *arg)
{
	if (!g_addf_real) g_addf_real = dlsym(RTLD_NEXT, "HTTPHeader_AddFieldF");
	if (g_srcvers[0] && name && fmt && strcmp(name, "Server") == 0 && strcmp(fmt, "AirTunes/%s") == 0 && !disabled()) {
		static int said;
		if (!said++) L("RTSP Server header: AirTunes/%s -> AirTunes/%s", arg ? arg : "?", g_srcvers);
		return g_srcvers;
	}
	return arg;
}
__asm__(
	".text\n"
	".globl HTTPHeader_AddFieldF\n"
	".type HTTPHeader_AddFieldF,@function\n"
	"HTTPHeader_AddFieldF:\n"
	/* 7 pushes + 128 bytes keep the stack 16-byte aligned for the call; xmm0-7 carry float varargs */
	"	push %rdi\n	push %rsi\n	push %rdx\n	push %rcx\n	push %r8\n	push %r9\n	push %rax\n"
	"	sub $128, %rsp\n"
	"	movdqu %xmm0, 0(%rsp)\n	movdqu %xmm1, 16(%rsp)\n	movdqu %xmm2, 32(%rsp)\n	movdqu %xmm3, 48(%rsp)\n"
	"	movdqu %xmm4, 64(%rsp)\n	movdqu %xmm5, 80(%rsp)\n	movdqu %xmm6, 96(%rsp)\n	movdqu %xmm7, 112(%rsp)\n"
	"	mov %rsi, %rdi\n	mov %rdx, %rsi\n	mov %rcx, %rdx\n"
	"	call srv_arg\n"
	"	mov %rax, 152(%rsp)\n" /* the saved rcx: 128 + 3 * 8 */
	"	movdqu 0(%rsp), %xmm0\n	movdqu 16(%rsp), %xmm1\n	movdqu 32(%rsp), %xmm2\n	movdqu 48(%rsp), %xmm3\n"
	"	movdqu 64(%rsp), %xmm4\n	movdqu 80(%rsp), %xmm5\n	movdqu 96(%rsp), %xmm6\n	movdqu 112(%rsp), %xmm7\n"
	"	add $128, %rsp\n"
	"	pop %rax\n	pop %r9\n	pop %r8\n	pop %rcx\n	pop %rdx\n	pop %rsi\n	pop %rdi\n"
	"	jmp *g_addf_real(%rip)\n"
	".size HTTPHeader_AddFieldF, .-HTTPHeader_AddFieldF\n");

/* ---- GStreamer, looked up at run time (1.8.3 on the unit) ---- */
typedef struct {
	void (*eos)(void *sink, void *user);
	int (*new_preroll)(void *sink, void *user);
	int (*new_sample)(void *sink, void *user);
	void *reserved[4];
} AppSinkCallbacks;

static struct {
	int ok;
	int (*init_check)(int *, char ***, void **);
	void *(*parse_launch)(const char *, void **);
	void *(*bin_get_by_name)(void *, const char *);
	void *(*element_get_static_pad)(void *, const char *);
	int (*element_set_state)(void *, int);
	void *(*pad_new)(const char *, int);
	int (*pad_set_active)(void *, int);
	int (*pad_link)(void *, void *);
	int (*pad_push)(void *, void *);
	int (*pad_push_event)(void *, void *);
	void *(*event_new_stream_start)(const char *);
	void *(*event_new_caps)(void *);
	void *(*event_new_segment)(const void *);
	void *(*segment_new)(void);
	void (*segment_init)(void *, int);
	void (*segment_free)(void *);
	void *(*caps_from_string)(const char *);
	void *(*buffer_new_allocate)(void *, size_t, void *);
	size_t (*buffer_fill)(void *, size_t, const void *, size_t);
	size_t (*buffer_extract)(void *, size_t, void *, size_t);
	size_t (*buffer_get_sizes_range)(void *, unsigned, int, size_t *, size_t *);
	void (*mini_object_unref)(void *);
	void (*object_unref)(void *);
	void (*app_sink_set_callbacks)(void *, AppSinkCallbacks *, void *, void (*)(void *));
	void *(*app_sink_pull_sample)(void *);
	void *(*sample_get_buffer)(void *);
} G;

static int gst_load(void)
{
	static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
	pthread_mutex_lock(&mu);
	if (!G.ok) {
#define S(f, n) if (!(*(void **)&G.f = dlsym(RTLD_DEFAULT, n))) { L("gst: missing %s", n); goto out; }
		S(init_check, "gst_init_check") S(parse_launch, "gst_parse_launch") S(bin_get_by_name, "gst_bin_get_by_name")
		S(element_get_static_pad, "gst_element_get_static_pad") S(element_set_state, "gst_element_set_state")
		S(pad_new, "gst_pad_new") S(pad_set_active, "gst_pad_set_active") S(pad_link, "gst_pad_link")
		S(pad_push, "gst_pad_push") S(pad_push_event, "gst_pad_push_event")
		S(event_new_stream_start, "gst_event_new_stream_start") S(event_new_caps, "gst_event_new_caps")
		S(event_new_segment, "gst_event_new_segment") S(segment_new, "gst_segment_new")
		S(segment_init, "gst_segment_init") S(segment_free, "gst_segment_free")
		S(caps_from_string, "gst_caps_from_string") S(buffer_new_allocate, "gst_buffer_new_allocate")
		S(buffer_fill, "gst_buffer_fill") S(buffer_extract, "gst_buffer_extract")
		S(buffer_get_sizes_range, "gst_buffer_get_sizes_range") S(mini_object_unref, "gst_mini_object_unref")
		S(object_unref, "gst_object_unref") S(app_sink_set_callbacks, "gst_app_sink_set_callbacks")
		S(app_sink_pull_sample, "gst_app_sink_pull_sample") S(sample_get_buffer, "gst_sample_get_buffer")
#undef S
		if (!G.init_check(NULL, NULL, NULL)) { L("gst: gst_init_check failed"); goto out; }
		G.ok = 1;
	}
out:
	pthread_mutex_unlock(&mu);
	return G.ok;
}

/* ---- our converter ---- */
typedef struct {
	uint32_t magic;
	uint32_t codec;		/* FMT_AAC or FMT_OPUS */
	uint32_t pkt_frames;	/* output frames one packet decodes to (the silence fill) */
	ASBD src, dst;
	uint8_t asc[64];
	size_t asc_len;
	void *pipe, *srcpad, *sink;
	int broken;		/* pipeline could not be built: output silence */
	pthread_mutex_t mu;
	uint8_t *pcm;		/* decoded, not yet handed out */
	size_t pcm_len, pcm_cap;
	unsigned long packets, frames_out, silent, errors;
	struct {		/* audio check on the decoded PCM, see check_audio */
		double hp_x[2], hp_y[2], prev;	/* high-pass state (mid), previous mid sample */
		double mid, side, hp, diff, n;	/* this window */
		double t_mid, t_side, t_hp, t_diff, n_tot, t_quiet; /* the whole stream */
		double t_n;				/* frames into this window */
		double b0, b1, b2, a1, a2, fc;
	} ac;
	int enc;		/* lpcm -> Opus (microphone), see enc_fill; pcm then holds one packet's input */
	OpusEncoder *opus;	/* NULL: no encoder for the format, silent frames */
	uint8_t frame[16];	/* the silent Opus packet */
	size_t frame_len;
	uint32_t pending;	/* input frames taken towards the next packet */
	unsigned long bytes;
	double worst_ms;
	int wav_fd;		/* fd + 1 of the decoded-PCM recording, 0 = none (see wav_open) */
	uint32_t wav_frames, wav_max;
	char wav_name[64];
} Conv;

#define MAXCONV 16
static Conv *g_convs[MAXCONV];
static pthread_mutex_t g_convs_mu = PTHREAD_MUTEX_INITIALIZER;
static Conv *ours(void *p)
{
	Conv *c = NULL;
	pthread_mutex_lock(&g_convs_mu);
	for (int i = 0; i < MAXCONV; i++) if (g_convs[i] && g_convs[i] == p) c = g_convs[i];
	pthread_mutex_unlock(&g_convs_mu);
	return c;
}
static int reg(Conv *c, int add)
{
	int ok = 0;
	pthread_mutex_lock(&g_convs_mu);
	for (int i = 0; i < MAXCONV && !ok; i++)
		if (add ? !g_convs[i] : g_convs[i] == c) { g_convs[i] = add ? c : NULL; ok = 1; }
	pthread_mutex_unlock(&g_convs_mu);
	return ok;
}

static int freq_index(uint32_t rate)
{
	static const uint32_t t[] = {96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000};
	for (int i = 0; i < 12; i++) if (t[i] == rate) return i;
	return -1;
}

static int on_sample(void *sink, void *user)
{
	Conv *c = user;
	void *s = G.app_sink_pull_sample(sink);
	if (!s) return 0;
	void *buf = G.sample_get_buffer(s);
	size_t n = buf ? G.buffer_get_sizes_range(buf, 0, -1, NULL, NULL) : 0;
	pthread_mutex_lock(&c->mu);
	if (n && c->pcm_len + n > c->pcm_cap) {
		size_t cap = (c->pcm_len + n) * 2;
		uint8_t *p = realloc(c->pcm, cap);
		if (p) { c->pcm = p; c->pcm_cap = cap; }
	}
	if (n && c->pcm_len + n <= c->pcm_cap) c->pcm_len += G.buffer_extract(buf, 0, c->pcm + c->pcm_len, n);
	pthread_mutex_unlock(&c->mu);
	G.mini_object_unref(s);
	return 0; /* GST_FLOW_OK */
}

static void pipe_down(Conv *c)
{
	if (c->pipe) { G.element_set_state(c->pipe, 1 /* NULL */); G.object_unref(c->pipe); }
	if (c->srcpad) G.object_unref(c->srcpad);
	if (c->sink) G.object_unref(c->sink);
	c->pipe = c->srcpad = c->sink = NULL;
}

static int pipe_up(Conv *c)
{
	if (c->pipe) return 1;
	if (c->broken || !gst_load()) { c->broken = 1; return 0; }
	char hex[2 * sizeof c->asc + 1], desc[640];
	for (size_t i = 0; i < c->asc_len; i++) snprintf(hex + 2 * i, 3, "%02x", c->asc[i]);
	hex[2 * c->asc_len] = 0;
	/* libavcodec's Opus decoder always outputs 48 kHz, hence the resampler for Opus only */
	snprintf(desc, sizeof desc,
		 "%s name=d ! audioconvert dithering=none noise-shaping=none ! %saudio/x-raw,format=S16LE,layout=interleaved,rate=%u,channels=%u"
		 " ! appsink name=k sync=false async=false enable-last-sample=false",
		 c->codec == FMT_OPUS ? "avdec_opus" : "avdec_aac", c->codec == FMT_OPUS ? "audioresample ! " : "",
		 c->dst.rate, c->dst.channels);
	void *err = NULL, *dec = NULL, *sinkpad = NULL, *caps = NULL, *seg = NULL;
	c->pipe = G.parse_launch(desc, &err);
	if (!c->pipe || err) { L("gst: parse_launch failed (%s)", err ? "error" : "null"); goto fail; }
	dec = G.bin_get_by_name(c->pipe, "d");
	c->sink = G.bin_get_by_name(c->pipe, "k");
	sinkpad = dec ? G.element_get_static_pad(dec, "sink") : NULL;
	c->srcpad = G.pad_new("cpaac_src", 1 /* GST_PAD_SRC */);
	if (!dec || !c->sink || !sinkpad || !c->srcpad) { L("gst: element/pad lookup failed"); goto fail; }
	AppSinkCallbacks cb = {0};
	cb.new_sample = on_sample;
	G.app_sink_set_callbacks(c->sink, &cb, c, NULL);
	G.pad_set_active(c->srcpad, 1);
	int lr = G.pad_link(c->srcpad, sinkpad);
	if (lr != 0) { L("gst: pad_link -> %d", lr); goto fail; }
	int sr = G.element_set_state(c->pipe, 4 /* PLAYING */);
	if (sr == 0 /* FAILURE */) { L("gst: set PLAYING failed"); goto fail; }
	char cs[400];
	if (c->codec == FMT_OPUS) /* gst-libav 1.8 has no Opus caps mapping: its sink pad takes unknown/unknown */
		snprintf(cs, sizeof cs, "unknown/unknown,rate=(int)48000,channels=(int)%u", c->src.channels);
	else
		snprintf(cs, sizeof cs,
			 "audio/mpeg,mpegversion=(int)4,stream-format=(string)raw,rate=(int)%u,channels=(int)%u,codec_data=(buffer)%s",
			 c->src.rate, c->src.channels, hex);
	caps = G.caps_from_string(cs);
	seg = G.segment_new();
	if (!caps || !seg) { L("gst: caps/segment failed"); goto fail; }
	G.segment_init(seg, 3 /* GST_FORMAT_TIME */);
	G.pad_push_event(c->srcpad, G.event_new_stream_start("cpaac"));
	G.pad_push_event(c->srcpad, G.event_new_caps(caps));
	G.pad_push_event(c->srcpad, G.event_new_segment(seg));
	G.mini_object_unref(caps);
	G.segment_free(seg);
	G.object_unref(sinkpad);
	G.object_unref(dec);
	L("decoder up: %s -> S16LE %u Hz x%u (set_state %d)", cs, c->dst.rate, c->dst.channels, sr);
	return 1;
fail:
	if (caps) G.mini_object_unref(caps);
	if (seg) G.segment_free(seg);
	if (sinkpad) G.object_unref(sinkpad);
	if (dec) G.object_unref(dec);
	pipe_down(c);
	c->broken = 1;
	L("decoder unavailable - this stream plays silence");
	return 0;
}

/* The microphone side, lpcm -> Opus. The unit has no Opus encoder (FFmpeg 3.0, no libopus), and its
 * stub returns success for lpcm -> 'opus' without ever storing the converter (AudioConverterNew
 * 0x16d22), so libAirPlay used a converter that was never made: AppProjection died with SIGSEGV 1.4 ms
 * after Siri opened the microphone (run 30). This one encodes with libopus (compiled in, see build.sh),
 * one packet per pkt_frames of PCM taken at the receiver's pace. If the encoder cannot be made for the
 * format, it sends a silent Opus packet instead (Siri/calls run, the phone hears nothing): a CELT frame
 * whose range-coded payload is ff fe decodes to digital silence (its first symbol is the silence flag);
 * 2.5..20 ms is one frame, longer is a code-3 packet of 20 ms frames. */
static size_t opus_silence(uint32_t frames, uint32_t rate, uint32_t channels, uint8_t *p, size_t cap)
{
	uint32_t q = rate ? (uint32_t)((uint64_t)frames * 400 / rate) : 8; /* in 2.5 ms */
	uint8_t s = channels == 2 ? 4 : 0;
	int lm = q == 1 ? 0 : q == 2 ? 1 : q == 4 ? 2 : q == 8 ? 3 : -1;
	if (lm >= 0 || q % 8 || q / 8 > 48 || 2 + 2 * (q / 8) > cap) {
		p[0] = (uint8_t)(((28 + (lm >= 0 ? lm : 3)) << 3) | s); /* CELT-only fullband, code 0 */
		p[1] = 0xff, p[2] = 0xfe;
		return 3;
	}
	p[0] = (uint8_t)((31 << 3) | s | 3);	/* CELT fullband 20 ms, code 3: M CBR frames */
	p[1] = (uint8_t)(q / 8);
	for (uint32_t i = 0; i < q / 8; i++) p[2 + 2 * i] = 0xff, p[3 + 2 * i] = 0xfe;
	return 2 + 2 * (q / 8);
}

/* An encoder for 16-bit native PCM at one of Opus' rates, same rate and channels in and out, and a
 * frame length Opus has (2.5, 5, 10, 20, 40 or 60 ms); voice tuning, 24 kbit/s per channel. */
static OpusEncoder *mic_encoder(const ASBD *src, const ASBD *dst, uint32_t frames, int *kbps)
{
	uint32_t r = dst->rate, q = (uint32_t)((uint64_t)frames * 400 / r);
	if (src->rate != r || src->channels != dst->channels || src->bits != 16 || src->bytes_per_frame != 2 * src->channels ||
	    (src->flags & 2 /* big-endian */) || (uint64_t)q * r != (uint64_t)frames * 400 ||
	    !(q == 1 || q == 2 || q == 4 || q == 8 || q == 16 || q == 24) ||
	    !(r == 8000 || r == 12000 || r == 16000 || r == 24000 || r == 48000))
		return NULL;
	int err = 0;
	OpusEncoder *e = opus_encoder_create((opus_int32)r, (int)dst->channels, OPUS_APPLICATION_VOIP, &err);
	if (!e || err != OPUS_OK) return NULL;
	*kbps = 24 * (int)dst->channels;
	opus_encoder_ctl(e, OPUS_SET_BITRATE(*kbps * 1000));
	opus_encoder_ctl(e, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
	opus_encoder_ctl(e, OPUS_SET_COMPLEXITY(5));
	return e;
}

static void decode_time(double ms);

/* ---- audio check: what the phone sends, measured on the decoded PCM ----
 * Spotify sounded bad after some calls (runs 31, 33) although format, bitrate and packet sizes on
 * the wire were the same as when it sounded fine, so the difference is in the audio itself. Per
 * 10 s window and per stream: level (dBFS), stereo width (side/mid energy, dB; voice-processed
 * audio collapses to mono), treble (energy above ~11 kHz over all, 2nd-order Butterworth high-pass,
 * dB; voice processing cuts it) and the RMS frequency (from the first-difference energy: a sine of
 * f Hz gives f). Quiet windows (below -55 dBFS) are counted, not measured. */
#define AC_WINDOW_S 10
/* ---- the decoded PCM of a 48 kHz Opus stream as a WAV file (see WAV_DIR) ---- */
static void wav_header(Conv *c)
{
	uint32_t ch = c->dst.channels, rate = c->dst.rate, data = c->wav_frames * 2 * ch;
	uint8_t h[44];
	memcpy(h, "RIFF", 4);
	uint32_t v[] = {36 + data};
	memcpy(h + 4, v, 4);
	memcpy(h + 8, "WAVEfmt ", 8);
	uint32_t fmt_len = 16, byte_rate = rate * 2 * ch;
	uint16_t pcm = 1, chs = (uint16_t)ch, align = (uint16_t)(2 * ch), bits = 16;
	memcpy(h + 16, &fmt_len, 4);
	memcpy(h + 20, &pcm, 2);
	memcpy(h + 22, &chs, 2);
	memcpy(h + 24, &rate, 4);
	memcpy(h + 28, &byte_rate, 4);
	memcpy(h + 32, &align, 2);
	memcpy(h + 34, &bits, 2);
	memcpy(h + 36, "data", 4);
	memcpy(h + 40, &data, 4);
	(void)!pwrite(c->wav_fd - 1, h, sizeof h, 0);
}
static void wav_open(Conv *c)
{
	static unsigned n;
	snprintf(c->wav_name, sizeof c->wav_name, WAV_DIR "/cpaac-%u.wav", n++ % WAV_FILES + 1);
	int fd = open(c->wav_name, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
	if (fd < 0) { L("recording: cannot create %s (errno %d)", c->wav_name, errno); return; }
	c->wav_fd = fd + 1;
	c->wav_frames = 0;
	c->wav_max = c->dst.rate * WAV_SECONDS;
	wav_header(c);
	lseek(fd, 44, SEEK_SET); /* pwrite leaves the offset alone: the PCM goes after the header */
	L("recording the decoded stream to %s (first %u s)", c->wav_name, WAV_SECONDS);
}
static void wav_write(Conv *c, const void *p, uint32_t frames)
{
	if (!c->wav_fd || c->wav_frames >= c->wav_max) return;
	if (frames > c->wav_max - c->wav_frames) frames = c->wav_max - c->wav_frames;
	(void)!write(c->wav_fd - 1, p, (size_t)frames * 2 * c->dst.channels);
	c->wav_frames += frames;
	if (c->wav_frames >= c->wav_max) wav_header(c);
}
static void wav_close(Conv *c)
{
	if (!c->wav_fd) return;
	wav_header(c);
	close(c->wav_fd - 1);
	L("recording: %s, %.1f s", c->wav_name, (double)c->wav_frames / c->dst.rate);
	c->wav_fd = 0;
}

static void check_init(Conv *c)
{
	double fs = c->dst.rate, fc = fs * 0.23 < 11000 ? fs * 0.23 : 11000; /* 11 kHz, lower for 16/24 kHz */
	double w = 2 * M_PI * fc / fs, cw = cos(w), al = sin(w) / (2 * M_SQRT1_2), a0 = 1 + al;
	memset(&c->ac, 0, sizeof c->ac);
	c->ac.b0 = (1 + cw) / 2 / a0, c->ac.b1 = -(1 + cw) / a0, c->ac.b2 = c->ac.b0;
	c->ac.a1 = -2 * cw / a0, c->ac.a2 = (1 - al) / a0, c->ac.fc = fc;
}
static void check_line(Conv *c, const char *what, double mid, double side, double hp, double diff, double n, double quiet)
{
	if (n < 1) {
		L("audio check (%s): quiet (%.0f s below -55 dBFS)", what, quiet);
		return;
	}
	double fs = c->dst.rate, r = diff / (mid + 1e-9) / 4;
	double rmsf = fs / M_PI * asin(sqrt(r < 1 ? r : 1));
	char width[48] = "";
	if (c->dst.channels == 2) {
		double w = 10 * log10((side + 1e-9) / (mid + 1e-9));
		snprintf(width, sizeof width, ", stereo width %s%.1f dB", w < -50 ? "mono, " : "", w);
	}
	L("audio check (%s, %.1f s%s): level %.1f dBFS%s, treble >%.1f kHz %.1f dB, rms frequency %.0f Hz",
	  what, n / fs, quiet > 0 ? ", quiet parts left out" : "", 10 * log10(mid / n / (32768.0 * 32768.0) + 1e-20), width,
	  c->ac.fc / 1000, 10 * log10((hp + 1e-9) / (mid + 1e-9)), rmsf);
}
static void check_audio(Conv *c, const int16_t *p, uint32_t frames)
{
	uint32_t ch = c->dst.channels;
	double mid = 0, side = 0, hp = 0, diff = 0;
	for (uint32_t i = 0; i < frames; i++) {
		double l = p[i * ch], r = ch == 2 ? p[i * ch + 1] : l, m = (l + r) / 2, sd = (l - r) / 2;
		double y = c->ac.b0 * m + c->ac.b1 * c->ac.hp_x[0] + c->ac.b2 * c->ac.hp_x[1] - c->ac.a1 * c->ac.hp_y[0] -
			   c->ac.a2 * c->ac.hp_y[1];
		c->ac.hp_x[1] = c->ac.hp_x[0], c->ac.hp_x[0] = m, c->ac.hp_y[1] = c->ac.hp_y[0], c->ac.hp_y[0] = y;
		mid += m * m, side += sd * sd, hp += y * y, diff += (m - c->ac.prev) * (m - c->ac.prev);
		c->ac.prev = m;
	}
	if (frames && mid / frames < 32768.0 * 32768.0 * 3.16e-6) /* -55 dBFS */
		c->ac.t_quiet += (double)frames / c->dst.rate;
	else
		c->ac.mid += mid, c->ac.side += side, c->ac.hp += hp, c->ac.diff += diff, c->ac.n += frames;
	c->ac.t_n += frames; /* window clock: all decoded frames */
	if (c->ac.t_n >= (double)AC_WINDOW_S * c->dst.rate) {
		if (c->ac.n > 0) check_line(c, "10 s window", c->ac.mid, c->ac.side, c->ac.hp, c->ac.diff, c->ac.n, 0);
		c->ac.t_mid += c->ac.mid, c->ac.t_side += c->ac.side, c->ac.t_hp += c->ac.hp, c->ac.t_diff += c->ac.diff;
		c->ac.t_n = 0, c->ac.mid = c->ac.side = c->ac.hp = c->ac.diff = 0;
		c->ac.n_tot += c->ac.n, c->ac.n = 0;
	}
}
static void check_done(Conv *c)
{
	c->ac.t_mid += c->ac.mid, c->ac.t_side += c->ac.side, c->ac.t_hp += c->ac.hp, c->ac.t_diff += c->ac.diff;
	c->ac.n_tot += c->ac.n;
	check_line(c, "whole stream", c->ac.t_mid, c->ac.t_side, c->ac.t_hp, c->ac.t_diff, c->ac.n_tot, c->ac.t_quiet);
}

/* libAirPlay's microphone loop (AirPlayReceiverSession 0x1c976) asks for one packet into the space
 * after the RTP header, feeds PCM from its ring through the input proc (0x11c50: up to the frames
 * asked for, 0xffffe5a2 when the ring is empty), sends packet_desc.size bytes when a packet came out,
 * and calls again while the ring has data. */
static int32_t enc_fill(Conv *c, void *conv, InProc proc, void *user, uint32_t *io_packets, ABL *out, APD *out_desc)
{
	if (!io_packets || !*io_packets || !out || out->n < 1 || !out->b[0].data || out->b[0].size < c->frame_len)
		return ERR_PARAM;
	uint32_t bpf = c->src.bytes_per_frame ? c->src.bytes_per_frame : 2 * c->src.channels;
	int32_t st = 0;
	while (c->pending < c->pkt_frames) {
		uint32_t n = c->pkt_frames - c->pending;
		ABL in = {1, {{c->src.channels, 0, NULL}}};
		APD *pd = NULL;
		st = proc(conv, &n, &in, &pd, user);
		if (st != 0 || n == 0) break;
		if (c->opus && in.b[0].data) {
			size_t len = (size_t)n * bpf;
			if (len > in.b[0].size) len = in.b[0].size;
			memcpy(c->pcm + (size_t)c->pending * bpf, in.b[0].data, len);
			if (len < (size_t)n * bpf) memset(c->pcm + (size_t)c->pending * bpf + len, 0, (size_t)n * bpf - len);
		}
		c->pending += n;
	}
	if (c->pending < c->pkt_frames) {
		*io_packets = 0;
		out->b[0].size = 0;
		return st;
	}
	c->pending = 0;
	int n = -1;
	if (c->opus) {
		double t0 = mono_ms();
		uint32_t cap = out->b[0].size < 1500 ? out->b[0].size : 1500;
		n = opus_encode(c->opus, (const opus_int16 *)c->pcm, (int)c->pkt_frames, out->b[0].data, (opus_int32)cap);
		double ms = mono_ms() - t0;
		if (ms > c->worst_ms) c->worst_ms = ms;
		if (n < 0 && c->errors++ < 5) L("microphone: opus_encode -> %d - sending silence", n);
	}
	if (n <= 0) {
		memcpy(out->b[0].data, c->frame, c->frame_len);
		n = (int)c->frame_len;
		c->silent++;
	}
	out->b[0].size = (uint32_t)n;
	*io_packets = 1;
	if (out_desc) { out_desc->start = 0; out_desc->var_frames = 0; out_desc->size = (uint32_t)n; }
	c->packets++;
	c->frames_out += c->pkt_frames;
	c->bytes += (unsigned long)n;
	if (c->packets == 1 || c->packets % 2000 == 0)
		L("microphone: %lu Opus packets (%lu silent), avg %lu bytes, worst encode %.2f ms", c->packets, c->silent,
		  c->bytes / c->packets, c->worst_ms);
	return 0;
}

typedef int32_t (*NewFn)(const ASBD *, const ASBD *, void **);
typedef int32_t (*ConvFn)(void *);
typedef int32_t (*SetPropFn)(void *, uint32_t, uint32_t, const void *);
typedef int32_t (*FillFn)(void *, InProc, void *, uint32_t *, ABL *, APD *);

EXPORT int32_t AudioConverterNew(const ASBD *src, const ASBD *dst, void **out)
{
	static NewFn real;
	if (!real) real = (NewFn)next("AudioConverterNew");
	if (src && dst && out && src->fmt == FMT_LPCM && dst->fmt == FMT_OPUS && dst->rate &&
	    (dst->channels == 1 || dst->channels == 2) && !disabled()) {
		Conv *c = calloc(1, sizeof *c);
		if (c) {
			c->magic = CONV_MAGIC;
			c->codec = FMT_OPUS;
			c->enc = 1;
			c->src = *src;
			c->dst = *dst;
			uint32_t opus_frames = dst->frames_per_packet ? dst->frames_per_packet : dst->rate / 50;
			c->pkt_frames = opus_frames;
			if (src->rate && src->rate != dst->rate) /* input frames per packet at the PCM rate */
				c->pkt_frames = (uint32_t)((uint64_t)c->pkt_frames * src->rate / dst->rate);
			if (!c->pkt_frames) c->pkt_frames = 1;
			c->frame_len = opus_silence(opus_frames, dst->rate, dst->channels, c->frame, sizeof c->frame);
			int kbps = 0;
			c->opus = mic_encoder(src, dst, opus_frames, &kbps);
			if (c->opus && !(c->pcm = calloc(c->pkt_frames, src->bytes_per_frame))) {
				opus_encoder_destroy(c->opus);
				c->opus = NULL;
			}
			pthread_mutex_init(&c->mu, NULL);
			if (reg(c, 1)) {
				*out = c;
				if (c->opus)
					L("AudioConverterNew: lpcm %u Hz x%u -> Opus %u Hz x%u (%u frames/packet) - encoding with %s, "
					  "%d kbit/s voice", src->rate, src->channels, dst->rate, dst->channels, c->pkt_frames,
					  opus_get_version_string(), kbps);
				else
					L("AudioConverterNew: lpcm %u Hz x%u/%u -> Opus %u Hz x%u (%u frames/packet) - no encoder for this "
					  "format: silent Opus frames (%02x %02x %02x..., %zu bytes), the phone hears no microphone",
					  src->rate, src->channels, src->bits, dst->rate, dst->channels, c->pkt_frames, c->frame[0],
					  c->frame[1], c->frame[2], c->frame_len);
				return 0;
			}
			if (c->opus) opus_encoder_destroy(c->opus);
			free(c->pcm);
			free(c);
		}
	}
	int opus = src && src->fmt == FMT_OPUS && (src->rate == 16000 || src->rate == 24000 || src->rate == 48000);
	if (src && dst && out && (src->fmt == FMT_AAC || opus) && dst->fmt == FMT_LPCM && dst->bits == 16 &&
	    (dst->channels == 1 || dst->channels == 2) && dst->bytes_per_frame == 2 * dst->channels && dst->rate &&
	    freq_index(src->rate) >= 0 && (src->channels == 1 || src->channels == 2) && !disabled()) {
		Conv *c = calloc(1, sizeof *c);
		if (c) {
			c->magic = CONV_MAGIC;
			c->codec = src->fmt;
			c->src = *src;
			c->dst = *dst;
			uint32_t fpp = src->frames_per_packet ? src->frames_per_packet : opus ? src->rate / 50 : FRAMES_PER_PACKET;
			c->pkt_frames = (uint32_t)((uint64_t)fpp * dst->rate / src->rate);
			if (!c->pkt_frames) c->pkt_frames = 1;
			int fi = freq_index(src->rate);	/* AudioSpecificConfig: AAC-LC (2), rate index, channels */
			c->asc[0] = (uint8_t)((2 << 3) | (fi >> 1));
			c->asc[1] = (uint8_t)(((fi & 1) << 7) | (src->channels << 3));
			c->asc_len = 2;
			check_init(c);
			pthread_mutex_init(&c->mu, NULL);
			if (reg(c, 1)) {
				*out = c;
				L("AudioConverterNew: %s %u Hz x%u (%u frames/packet) -> lpcm %u Hz x%u/16 - decoding with %s",
				  opus ? "Opus" : "AAC-LC", src->rate, src->channels, fpp, dst->rate, dst->channels,
				  opus ? "avdec_opus" : "avdec_aac");
				if (opus && src->rate == 48000 && diag_enabled() && access(OPUS48_FLAG, F_OK) != 0) wav_open(c);
				pipe_up(c); /* now, on the setup thread: the first build loads plugins (~0.1 s) */
				return 0;
			}
			free(c);
		}
	}
	/* the ones left to the unit's stub; an encoder among them "succeeds" without a converter (see
	 * opus_silence), so this line explains a crash right after it */
	if (src && dst && !disabled())
		L("AudioConverterNew: %c%c%c%c %u Hz x%u -> %c%c%c%c %u Hz x%u - left to the unit's converter",
		  (int)(src->fmt >> 24), (int)(src->fmt >> 16 & 0xff), (int)(src->fmt >> 8 & 0xff), (int)(src->fmt & 0xff),
		  src->rate, src->channels, (int)(dst->fmt >> 24), (int)(dst->fmt >> 16 & 0xff),
		  (int)(dst->fmt >> 8 & 0xff), (int)(dst->fmt & 0xff), dst->rate, dst->channels);
	return real ? real(src, dst, out) : ERR_FORMAT;
}

EXPORT int32_t AudioConverterDispose(void *conv)
{
	static ConvFn real;
	Conv *c = ours(conv);
	if (!c) {
		if (!real) real = (ConvFn)next("AudioConverterDispose");
		return real ? real(conv) : 0;
	}
	reg(c, 0);
	if (c->enc)
		L("AudioConverterDispose: microphone, %lu Opus packets (%lu silent), avg %lu bytes, worst encode %.2f ms, "
		  "%lu encode errors", c->packets, c->silent, c->packets ? c->bytes / c->packets : 0, c->worst_ms, c->errors);
	else {
		L("AudioConverterDispose: %lu packets, %lu frames out, %lu silent, %lu decode misses", c->packets,
		  c->frames_out, c->silent, c->errors);
		if (diag_enabled()) check_done(c);
		wav_close(c);
	}
	if (c->opus) opus_encoder_destroy(c->opus);
	pipe_down(c);
	free(c->pcm);
	pthread_mutex_destroy(&c->mu);
	free(c);
	return 0;
}

EXPORT int32_t AudioConverterReset(void *conv)
{
	static ConvFn real;
	Conv *c = ours(conv);
	if (!c) {
		if (!real) real = (ConvFn)next("AudioConverterReset");
		return real ? real(conv) : 0;
	}
	pipe_down(c); /* rebuilt on the next packet: drops decoder state after a flush/seek */
	pthread_mutex_lock(&c->mu);
	c->pcm_len = 0;
	c->pending = 0;
	if (c->opus) opus_encoder_ctl(c->opus, OPUS_RESET_STATE);
	pthread_mutex_unlock(&c->mu);
	return 0;
}

EXPORT int32_t AudioConverterSetProperty(void *conv, uint32_t prop, uint32_t size, const void *data)
{
	static SetPropFn real;
	Conv *c = ours(conv);
	if (!c) {
		if (!real) real = (SetPropFn)next("AudioConverterSetProperty");
		return real ? real(conv, prop, size, data) : 0;
	}
	if (prop == PROP_MAGIC_COOKIE && data && size >= 2 && size <= sizeof c->asc) {
		memcpy(c->asc, data, size);
		c->asc_len = size;
		pipe_down(c);
		L("AudioConverterSetProperty: magic cookie %u bytes", size);
	}
	return 0;
}

EXPORT int32_t AudioConverterFillComplexBuffer(void *conv, InProc proc, void *user, uint32_t *io_frames, ABL *out,
					       APD *out_desc)
{
	static FillFn real;
	Conv *c = ours(conv);
	if (!c) {
		if (!real) real = (FillFn)next("AudioConverterFillComplexBuffer");
		return real ? real(conv, proc, user, io_frames, out, out_desc) : ERR_FORMAT;
	}
	if (c->enc) return enc_fill(c, conv, proc, user, io_frames, out, out_desc);
	if (!io_frames || !out || out->n < 1 || !out->b[0].data || *io_frames < c->pkt_frames) return ERR_PARAM;
	uint32_t bpf = c->dst.bytes_per_frame;
	uint32_t cap = *io_frames;
	if (out->b[0].size && out->b[0].size / bpf < cap) cap = out->b[0].size / bpf;

	/* one packet per call - the receiver's input proc hands over exactly one */
	uint32_t np = 1;
	ABL in = {1, {{c->src.channels, 0, NULL}}};
	APD *pd = NULL;
	int32_t st = proc(conv, &np, &in, &pd, user);
	if (st != 0 || np == 0 || !in.b[0].data || !in.b[0].size) {
		*io_frames = 0;
		out->b[0].size = 0;
		return st;
	}
	c->packets++;
	size_t have_before;
	pthread_mutex_lock(&c->mu);
	have_before = c->pcm_len;
	pthread_mutex_unlock(&c->mu);
	if (pipe_up(c)) {
		void *b = G.buffer_new_allocate(NULL, in.b[0].size, NULL);
		if (b) {
			G.buffer_fill(b, 0, in.b[0].data, in.b[0].size);
			double t0 = mono_ms();
			int fr = G.pad_push(c->srcpad, b); /* decodes synchronously; on_sample appends PCM */
			if (c->src.fmt == FMT_AAC) decode_time(mono_ms() - t0);
			if (fr < 0 && c->errors++ < 5) L("decode: pad_push -> %d (packet %u bytes)", fr, in.b[0].size);
		}
	}
	pthread_mutex_lock(&c->mu);
	uint32_t frames;
	if (c->pcm_len == have_before && c->pcm_len < (size_t)c->pkt_frames * bpf) {
		/* nothing decoded for this packet: keep the timeline with one packet of silence */
		frames = c->pkt_frames;
		memset(out->b[0].data, 0, (size_t)frames * bpf);
		wav_write(c, out->b[0].data, frames);
		c->silent++;
	} else {
		frames = (uint32_t)(c->pcm_len / bpf);
		if (frames > cap) frames = cap;
		memcpy(out->b[0].data, c->pcm, (size_t)frames * bpf);
		if (diag_enabled()) check_audio(c, (const int16_t *)c->pcm, frames);
		wav_write(c, c->pcm, frames);
		memmove(c->pcm, c->pcm + (size_t)frames * bpf, c->pcm_len - (size_t)frames * bpf);
		c->pcm_len -= (size_t)frames * bpf;
	}
	pthread_mutex_unlock(&c->mu);
	c->frames_out += frames;
	*io_frames = frames;
	out->b[0].size = frames * bpf;
	if (out_desc) { out_desc->start = 0; out_desc->var_frames = 0; out_desc->size = out->b[0].size; }
	if (c->packets == 1 || c->packets % 2000 == 0)
		L("stream: %lu packets, %lu frames out, %lu silent", c->packets, c->frames_out, c->silent);
	return 0;
}

/* ---- 102 media through the main-audio output ----
 * The media framework picks the ALSA device by stream type: GetAudioALSA (0xaa0x) has a pooled
 * device per audio type only for MainAudio (100) and one for AltAudio (101); GetCurrentAudioOutputDevice
 * (0x8eb2) maps audio types to devices only for 100 and gives every other stream type the alt-audio
 * device. So the 102 AAC stream played into plug:noti_mixer_low, which is not routed while
 * CAR_PLAY_AUDIO is the source: decoded, never heard (run 30). Elsewhere the framework already treats
 * 102 as 100 (both report platform stream type 0x8502), so the stream is told it is 100 when libAirPlay
 * sets its "streamType" property, and media plays through plug:main_mixer as wired. */
typedef int32_t (*StreamSetFn)(void *stream, const void *prop, const void *value);
EXPORT int32_t _AudioStreamSetProperty(void *stream, const void *prop, const void *value)
{
	static StreamSetFn real;
	if (!real) real = (StreamSetFn)next("_AudioStreamSetProperty");
	if (!real) return ERR_FORMAT;
	if (disabled() || !value || !is_type(prop, "streamType")) return real(stream, prop, value);
	int64_t (*get)(const void *, int32_t *) = (int64_t (*)(const void *, int32_t *))dlsym(RTLD_DEFAULT, "CFGetInt64");
	void *(*mk)(int64_t) = (void *(*)(int64_t))dlsym(RTLD_DEFAULT, "CFNumberCreateInt64");
	void (*rel)(const void *) = (void (*)(const void *))dlsym(RTLD_DEFAULT, "CFRelease");
	int32_t err = 0;
	if (!get || !mk || !rel || get(value, &err) != 102 || err) return real(stream, prop, value);
	void *main_audio = mk(100);
	if (!main_audio) return real(stream, prop, value);
	int32_t st = real(stream, prop, main_audio);
	rel(main_audio);
	L("audio stream %p: streamType 102 -> 100, so the main-audio device plays it (status %d)", stream, st);
	return st;
}

/* ---- ALSA delay smoothing & avail diagnostics ----
 * The receiver computes play position as samplesWritten - DeviceALSA::getDelay(). On this unit
 * snd_pcm_delay() is quantised to whole ms (multiples of 48 frames) and swings 18 ms under bursty
 * phone writes. Per-handle EMA smoothing keeps the anchor continuous without cross-talk between
 * main audio, alt audio, and mic handles. */
#define MAX_DLY_SLOTS 8
typedef struct {
	void *pcm;
	double ema, last_t;
	long returned;
	int init;
} DlySlot;
static struct { pthread_mutex_t mu; uint32_t n, mod48; long min, max, last; } AL = {PTHREAD_MUTEX_INITIALIZER, 0, 0, 0, 0, 0};
static struct { pthread_mutex_t mu; DlySlot slots[MAX_DLY_SLOTS]; double last_ema; long returned; uint32_t n; } DLY = {PTHREAD_MUTEX_INITIALIZER, {{0}}, 0, 0, 0};
static struct { pthread_mutex_t mu; uint32_t n; long min, max, last; } AV = {PTHREAD_MUTEX_INITIALIZER, 0, 0, 0, 0};

static DlySlot *dly_slot_for(void *pcm, double now)
{
	int free_idx = -1, oldest_idx = 0;
	double oldest_t = DLY.slots[0].last_t;
	for (int i = 0; i < MAX_DLY_SLOTS; i++) {
		if (DLY.slots[i].pcm == pcm) return &DLY.slots[i];
		if (!DLY.slots[i].pcm && free_idx < 0) free_idx = i;
		if (DLY.slots[i].last_t < oldest_t) {
			oldest_t = DLY.slots[i].last_t;
			oldest_idx = i;
		}
	}
	int idx = free_idx >= 0 ? free_idx : oldest_idx;
	memset(&DLY.slots[idx], 0, sizeof DLY.slots[idx]);
	DLY.slots[idx].pcm = pcm;
	DLY.slots[idx].last_t = now;
	return &DLY.slots[idx];
}

EXPORT long snd_pcm_delay(void *pcm, long *delayp)
{
	static long (*real)(void *, long *);
	if (!real) real = (long (*)(void *, long *))next("snd_pcm_delay");
	if (!real) return -38;
	long rc = real(pcm, delayp);
	if (rc >= 0 && delayp) {
		long v = *delayp;
		int off = 0;
		long ema_ms = DELAY_DEFAULT_MS;
		hot_cfg_get(&off, NULL, NULL, &ema_ms);
		if (!off && ema_ms > 0) {
			double now = mono_ms(), alpha;
			pthread_mutex_lock(&DLY.mu);
			DlySlot *s = dly_slot_for(pcm, now);
			if (!s->init || (now - s->last_t) > 5000.0) {
				s->ema = (double)v;
				s->init = 1;
				alpha = 1.0;
			} else {
				double dt = now - s->last_t;
				if (dt < 0) dt = 10.0;
				alpha = 1.0 - exp(-dt / (double)ema_ms);
			}
			s->ema += alpha * ((double)v - s->ema);
			s->last_t = now;
			*delayp = (long)(s->ema + 0.5);
			s->returned = *delayp;
			DLY.returned = *delayp;
			DLY.last_ema = s->ema;
			DLY.n++;
			pthread_mutex_unlock(&DLY.mu);
			v = *delayp;
		}
		pthread_mutex_lock(&AL.mu);
		if (!AL.n || v < AL.min) AL.min = v;
		if (!AL.n || v > AL.max) AL.max = v;
		AL.n++, AL.last = v, AL.mod48 += (v % 48 == 0);
		pthread_mutex_unlock(&AL.mu);
	}
	return rc;
}
EXPORT long snd_pcm_avail_update(void *pcm)
{
	static long (*real)(void *);
	if (!real) real = (long (*)(void *))next("snd_pcm_avail_update");
	if (!real) return -38;
	long rc = real(pcm);
	if (rc >= 0) {
		pthread_mutex_lock(&AV.mu);
		if (!AV.n || rc < AV.min) AV.min = rc;
		if (!AV.n || rc > AV.max) AV.max = rc;
		AV.n++, AV.last = rc;
		pthread_mutex_unlock(&AV.mu);
	}
	return rc;
}

/* ---- playout check: how far ahead of the speaker the 102 media audio is ----
 * Media pops are libAirPlay underruns ("### N glitches in the last minute"): the 102 audio arrives
 * in ~400 ms bursts and whole bursts are dropped as a few ms late, although the phone asks for
 * audioLatencyMs 1000. AirPlayReceiverSessionReadAudio (the output callback's call, through the
 * PLT) is wrapped to measure, per 10 s window, the margin between the newest audio received and the
 * end of each read, the glitch count and the timing of the reads; the decode time per packet comes
 * from FillComplexBuffer. For stream type 102 ReadAudio works on the session itself (libAirPlay
 * 0x1846c): it plays packet ts at (ts + rtp offset 0x394 + latency 0x1a10) on a timeline that starts
 * at the first read (sample time 0xc90); 0x1a24 is the newest received ts, 0x1a2c the playing one,
 * 0x1a68 the session's glitch count, 0x61c the rate, 0x624 bytes per frame, 0x18f4 the sender's
 * latency in samples. Those offsets belong to this libAirPlay, so the fields are read only when
 * ReadAudio sits at its known place in the library (0x183df; the desk test builds with its fake's). */
#ifndef CPAAC_RA_OFFSET
#define CPAAC_RA_OFFSET 0x183df
#endif
#define AT(s, off) (*(const uint32_t *)((const char *)(s) + (off)))
#define PC_WINDOW_S 10 /* of audio read */
#ifndef SMOOTH_DEFAULT_MS
#define SMOOTH_DEFAULT_MS 0 /* legacy clamp: off by default (the exact-frame timeline replaced it); max_ms=N overrides */
#endif
typedef int32_t (*ReadFn)(void *session, uint32_t type, uint32_t sample_time, uint64_t host_time, void *buf, size_t len);
static struct {
	double t0, last, gap_min, gap_max, margin_sum, prev_gap, sm_sum;
	int32_t margin_min, margin_max, latency, rtp_ofs;
	uint32_t reads, short_reads, jumps, next_sample, glitches, win_frames, last_newest;
	uint32_t sm_n, sm_resync, smooth_next, asked_prev, rate, bpf, sm_mismatch;
	uint32_t exact, fm_n, fm_resets, fm_slew, exact_valid; double fm_sum;
	int smooth_valid;
	uint64_t last_host; int have_host;
	void *session;
} P;
static struct { pthread_mutex_t mu; double max, sum; uint32_t n; int tid; } D = {PTHREAD_MUTEX_INITIALIZER, 0, 0, 0, 0}; /* AAC decode, the receive thread */
static void decode_time(double ms)
{
	pthread_mutex_lock(&D.mu);
	D.n++, D.sum += ms, D.tid = (int)syscall(SYS_gettid);
	if (ms > D.max) D.max = ms;
	pthread_mutex_unlock(&D.mu);
}
static void playout_line(const void *s, uint32_t rate, double now)
{
	uint32_t gl = AT(s, 0x1a68);
	pthread_mutex_lock(&D.mu);
	double dmax = D.max, davg = D.n ? D.sum / D.n : 0;
	uint32_t dn = D.n;
	int dtid = D.tid;
	D.n = 0, D.sum = D.max = 0;
	pthread_mutex_unlock(&D.mu);
	double k = 1000.0 / rate;
	L("playout (102, %.1f s): %u reads every %.1f ms (%.1f-%.1f), margin %.0f / %.0f / %.0f ms (min/avg/max), "
	  "%u below zero, glitches +%u (%u session), %u sample-time jumps; decode %u packets, %.2f ms avg, %.1f max",
	  (double)P.win_frames / rate, P.reads, P.reads > 1 ? (now - P.t0) / P.reads : 0, P.gap_min, P.gap_max,
	  P.margin_min * k, P.reads ? P.margin_sum / P.reads * k : 0, P.margin_max * k, P.short_reads, gl - P.glitches,
	  gl, P.jumps, dn, davg, dmax);
	pthread_mutex_lock(&AL.mu);
	long dlmin = AL.min, dlmax = AL.max, dllast = AL.last; uint32_t dln = AL.n, dlmod = AL.mod48;
	AL.n = AL.mod48 = 0, AL.min = AL.max = 0;
	pthread_mutex_unlock(&AL.mu);
	pthread_mutex_lock(&AV.mu);
	long avmin = AV.min, avmax = AV.max, avlast = AV.last; uint32_t avn = AV.n;
	AV.n = 0, AV.min = AV.max = 0;
	pthread_mutex_unlock(&AV.mu);
	if (dln) L("alsa delay: n=%u frames min %ld / max %ld / last %ld, multiple of 48: %u/%u", dln, dlmin, dlmax, dllast, dlmod, dln);
	pthread_mutex_lock(&DLY.mu);
	long dlyret = DLY.returned; uint32_t dlyn = DLY.n; double dlyema = DLY.last_ema;
	DLY.n = 0;
	pthread_mutex_unlock(&DLY.mu);
	if (P.fm_n || P.fm_resets) {
		L("frames: %u reads exact (%+.1f ms net, %u slews), %u anchors", P.fm_n, P.fm_sum, P.fm_slew, P.fm_resets);
		P.fm_n = P.fm_slew = P.fm_resets = 0, P.fm_sum = 0;
	}
	if (dlyn) L("alsa delay: smoothed %u calls -> %ld frames last (ema %.0f)", dlyn, dlyret, dlyema);
	if (avn) L("alsa avail: n=%u frames min %ld / max %ld / last %ld", avn, avmin, avmax, avlast);
	if (P.sm_n || P.sm_resync)
		L("playout (102): smoothed %u reads (%+.1f ms net), %u resyncs", P.sm_n, P.sm_sum, P.sm_resync);
	P.glitches = gl;
	if (dtid) L("playout (102): decode ran on tid %d (last window)", dtid);
	P.t0 = now, P.reads = P.short_reads = P.jumps = P.win_frames = 0, P.sm_n = P.sm_resync = 0, P.sm_sum = 0, P.margin_sum = 0;
	P.gap_min = 1e9, P.gap_max = 0, P.margin_min = INT32_MAX, P.margin_max = INT32_MIN;
}
EXPORT int32_t AirPlayReceiverSessionReadAudio(void *session, uint32_t type, uint32_t sample_time, uint64_t host_time,
					       void *buf, size_t len)
{
	static ReadFn real;
	static int known = -1;
	if (!real) real = (ReadFn)next("AirPlayReceiverSessionReadAudio");
	if (!real) return ERR_PARAM;
	uint32_t used = sample_time;
	int off = 0;
	long fm = FRAMES_DEFAULT, sm_ms = SMOOTH_DEFAULT_MS;
	hot_cfg_get(&off, &fm, &sm_ms, NULL);
	int fm_active = 0;
	if (type == 102 && session && P.rate && P.bpf && !off && fm != 0) {
		uint32_t nframes = (uint32_t)(len / P.bpf);
		int32_t dev = (int32_t)(P.exact - sample_time);
		if (!P.exact_valid || dev > 4800 || dev < -4800) {
			P.fm_resets++;
			if (P.fm_resets <= 6) L("frames: anchor at %u (dev %+d)", sample_time, dev);
		} else {
			used = P.exact;
			if (dev > 1200) { used -= 2; P.fm_slew++; }
			else if (dev < -1200) { used += 2; P.fm_slew++; }
			P.fm_n++, P.fm_sum += (double)dev * 1000.0 / P.rate;
		}
		fm_active = 1;
		P.exact = used + nframes, P.exact_valid = 1;
	}
	if (type == 102 && session && P.rate && P.bpf && P.smooth_valid && !off && !fm_active) {
		int32_t step = (int32_t)(sample_time - P.asked_prev);
		uint32_t nframes = (uint32_t)(len / P.bpf);
		if (sm_ms > 0 && step > 0 && (uint32_t)step == nframes) {
			int32_t dev = (int32_t)(sample_time - P.smooth_next);
			int32_t lim = (int32_t)((double)sm_ms * P.rate / 1000.0);
			if (dev <= lim && dev >= -lim) {
				used = P.smooth_next;
				P.sm_n++, P.sm_sum += (double)dev * 1000.0 / P.rate;
				if (P.sm_n <= 20) L("smooth: asked %u, used %u (%+.1f ms)", sample_time, used, (double)dev * 1000.0 / P.rate);
			} else {
				P.sm_resync++;
				L("smooth: resync asked %u vs %u (%+.1f ms)", sample_time, P.smooth_next, (double)dev * 1000.0 / P.rate);
			}
		} else if (sm_ms > 0 && P.sm_mismatch < 3) {
			P.sm_mismatch++;
			L("smooth: regime mismatch (step %d frames, window %u) - not smoothing", step, nframes);
		}
		P.asked_prev = sample_time;
	}
	int32_t st = real(session, type, used, host_time, buf, len);
	if (type != 102 || !session) return st;
	if (known < 0) {
		Dl_info di = {0};
		unsigned long off_ra = dladdr((void *)real, &di) && di.dli_fbase ? (unsigned long)((char *)real - (char *)di.dli_fbase) : 0;
		known = (off_ra == CPAAC_RA_OFFSET);
		L("playout check %s (ReadAudio at %s+%#lx)", known ? "on" : "off: not the known libAirPlay",
		  di.dli_fname ? di.dli_fname : "?", off_ra);
	}
	if (!known || off) return st;
	const void *s = session;
	uint32_t rate = AT(s, 0x61c), bpf = AT(s, 0x624);
	if (!rate || !bpf) return st;
	P.rate = rate, P.bpf = bpf;
	uint32_t frames = (uint32_t)(len / bpf);
	double now = mono_ms();
	int32_t latency = (int32_t)AT(s, 0x1a10), rtp_ofs = (int32_t)AT(s, 0x394);
	if (session != P.session) {
		long extra_ms = 0;
		if (!off && conf_get(MARGIN_CONF, "extra_ms", &extra_ms) && extra_ms > 0) {
			uint32_t add = (uint32_t)((double)extra_ms * rate / 1000.0);
			uint32_t cur = *(volatile const uint32_t *)((const char *)s + 0x1a10);
			*(volatile uint32_t *)((char *)s + 0x1a10) = cur + add;
			L("playout (102): margin override +%ld ms (%u samples), latency %u -> %u", extra_ms, add, cur, cur + add);
			latency = (int32_t)(cur + add);
		}
		L("playout (102) first read: sample time %u (start %u), %u frames, rate %u, latency %d samples (sender %d), "
		  "rtp offset %d, newest ts %u, playing ts %u, glitches %u",
		  used, AT(s, 0xc90), frames, rate, latency, (int32_t)AT(s, 0x18f4), rtp_ofs, AT(s, 0x1a24),
		  AT(s, 0x1a2c), AT(s, 0x1a68));
		memset(&P, 0, sizeof P);
		P.session = session, P.rate = rate, P.bpf = bpf;
		P.latency = latency, P.rtp_ofs = rtp_ofs, P.glitches = AT(s, 0x1a68);
		P.t0 = P.last = now, P.next_sample = sample_time;
		P.gap_min = 1e9, P.margin_min = INT32_MAX, P.margin_max = INT32_MIN;
	} else if (latency != P.latency || rtp_ofs != P.rtp_ofs) {
		L("playout (102): latency %d -> %d samples, rtp offset %d -> %d", P.latency, latency, P.rtp_ofs, rtp_ofs);
		P.latency = latency, P.rtp_ofs = rtp_ofs;
		long extra_ms = 0;
		int32_t sender = (int32_t)AT(s, 0x18f4);
		if (!off && sender > 0 && latency == sender && conf_get(MARGIN_CONF, "extra_ms", &extra_ms) && extra_ms > 0) {
			uint32_t add = (uint32_t)((double)extra_ms * rate / 1000.0);
			*(volatile uint32_t *)((char *)s + 0x1a10) = (uint32_t)latency + add;
			L("playout (102): margin re-armed after the stream reset (+%ld ms), latency %d -> %u", extra_ms, latency, latency + add);
			P.latency = latency = (int32_t)((uint32_t)latency + add);
		}
	}
	double gap = P.reads ? now - P.last : 0;
	if (P.reads) {
		if (gap < P.gap_min) P.gap_min = gap;
		if (gap > P.gap_max) P.gap_max = gap;
	}
	if (used != P.next_sample) {
		if (P.jumps < 400)
			L("jump: sample %u -> %u (%+.1f ms), gap %.1f ms (prev %.1f), newest %+d frames, "
			  "host %+lld, glitch %u, tid %d",
			  P.next_sample, used, (double)((int64_t)used - (int64_t)P.next_sample) * 1000.0 / rate,
			  gap, P.prev_gap, (int32_t)(AT(s, 0x1a24) - P.last_newest),
			  P.have_host ? (long long)(host_time - P.last_host) : 0LL, AT(s, 0x1a68), (int)syscall(SYS_gettid));
		P.jumps++;
	}
	P.next_sample = used + frames, P.last = now;
	P.smooth_next = used + frames, P.smooth_valid = 1;
	P.prev_gap = gap, P.last_newest = AT(s, 0x1a24), P.last_host = host_time, P.have_host = 1;
	/* newest received packet's end on the play timeline, less the end of this read */
	int32_t margin = (int32_t)(AT(s, 0x1a24) + FRAMES_PER_PACKET + rtp_ofs + latency - (sample_time - AT(s, 0xc90) + frames));
	P.reads++, P.margin_sum += margin, P.win_frames += frames;
	if (margin < 0) P.short_reads++;
	if (margin < P.margin_min) P.margin_min = margin;
	if (margin > P.margin_max) P.margin_max = margin;
	if (P.win_frames >= PC_WINDOW_S * rate) playout_line(s, rate, now);
	return st;
}

/* libAirPlay's own verbose lines - timing set-up, stream decisions - into DLT: its log categories
 * are exported {int level (-1 = not yet initialised), int default level, ...}; lowering the default
 * before first use lets _LogCategory_Initialize set up the usual output at that level. Core and
 * Stats at 20 add the 102 latency set-up ("Audio Latency Offset %u, Sender %d, Relative %d") and
 * the concealed-gap / dropped-late lines (Stats is rate-limited to 5 lines in 3 s); Core's lines
 * below 20 ("RTP Buffer", "Glitch") come on every read, so they stay off. */
static void verbose_airplay_logs(void)
{
	static const struct { const char *name; int32_t level; } cats[] = {
		{"gLogCategory_AirPlayReceiverCore", 0x14},
		{"gLogCategory_AirPlayReceiverServer", 0x1e},
		{"gLogCategory_AirPlayReceiverStats", 0x14},
	};
	for (unsigned i = 0; i < sizeof cats / sizeof cats[0]; i++) {
		int32_t *c = dlsym(RTLD_DEFAULT, cats[i].name);
		if (!c) continue;
		int32_t was = c[1], now = c[0];
		if (c[1] > cats[i].level) c[1] = cats[i].level;
		if (c[0] != -1 && c[0] > cats[i].level) c[0] = cats[i].level;
		L("log level %s: default %d -> %d, current %d -> %d", cats[i].name + 13, was, c[1], now, c[0]);
	}
}

/* ---- /tmp/iAp2Socket proxy (wireless NowPlaying + Artwork) & diagnostics ----
 * In wired CarPlay AppProjection talks to iAP2Service-2.0 over /tmp/iAp2Socket. In wireless
 * CarPlay iAP2 runs inside iap2bt instead, so that socket is silent. When /run/iap2bt/cpnp.down
 * exists we interpose a socketpair proxy on /tmp/iAp2Socket:
 *   - forwards all client <-> iAP2Service-2.0 traffic transparently (wired CarPlay preserved),
 *   - captures AppProjection's app_handle from its 0x2AFD registration header (offset 0x3C),
 *   - injects [len u32 BE][txn] frames arriving from iap2bt on /run/iap2bt/cpnp.down (0x55FB
 *     NowPlayingUpdate, 0x5687 FileTransferUpdate artwork) with app_handle patched at 0x3C. */
static int g_iap2_fd = -1;
static unsigned long g_iap2_msgs;
static unsigned g_np_gen;

static uint32_t np_le32(const uint8_t *p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static void np_put_le32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v & 0xff);
	p[1] = (uint8_t)((v >> 8) & 0xff);
	p[2] = (uint8_t)((v >> 16) & 0xff);
	p[3] = (uint8_t)((v >> 24) & 0xff);
}
static int np_read_full(int fd, void *buf, size_t n)
{
	uint8_t *p = (uint8_t *)buf;
	double deadline = mono_ms() + 1500.0;
	while (n > 0) {
		ssize_t r = read(fd, p, n);
		if (r > 0) {
			p += (size_t)r;
			n -= (size_t)r;
			deadline = mono_ms() + 1500.0;
			continue;
		}
		if (r == 0) {
			L("iap2sock: cpnp.down EOF (%zu bytes remaining)", n);
			return -1;
		}
		if (errno == EINTR) continue;
		if (errno != EAGAIN && errno != EWOULDBLOCK) {
			L("iap2sock: cpnp.down read error errno=%d (%zu bytes remaining)", errno, n);
			return -1;
		}
		double rem = deadline - mono_ms();
		int wait_ms = rem > 0.0 ? (int)(rem + 0.999) : 0;
		if (wait_ms <= 0) {
			L("iap2sock: cpnp.down read timeout (%zu bytes remaining)", n);
			return -1;
		}
		struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
		int pr = poll(&pfd, 1, wait_ms);
		if (pr < 0) {
			if (errno == EINTR) continue;
			L("iap2sock: cpnp.down poll error errno=%d (%zu bytes remaining)", errno, n);
			return -1;
		}
		if (pr == 0) {
			L("iap2sock: cpnp.down read timeout (%zu bytes remaining)", n);
			return -1;
		}
		if (pfd.revents & (POLLERR | POLLNVAL)) {
			L("iap2sock: cpnp.down poll revents=0x%x (%zu bytes remaining)", pfd.revents, n);
			return -1;
		}
		if (!(pfd.revents & (POLLIN | POLLHUP))) {
			L("iap2sock: cpnp.down unexpected poll revents=0x%x (%zu bytes remaining)", pfd.revents, n);
			return -1;
		}
	}
	return 0;
}
static int np_send_full(int fd, const void *buf, size_t n)
{
	const uint8_t *p = (const uint8_t *)buf;
	while (n > 0) {
		ssize_t r = send(fd, p, n, MSG_NOSIGNAL);
		if (r < 0) {
			if (errno == EINTR) continue;
			return -1;
		}
		if (r == 0) return -1;
		p += (size_t)r;
		n -= (size_t)r;
	}
	return 0;
}

#define NP_CONNECT_GRACE_MS 5000.0
#define NP_UPSTREAM_PROBE_MS 1000.0
typedef int (*ConnectFn)(int, const struct sockaddr *, socklen_t);

static pthread_mutex_t g_np_grace_mu = PTHREAD_MUTEX_INITIALIZER;
static double g_np_grace_start_ms;

static int np_wireless_active(void)
{
	pthread_mutex_lock(&g_sess_mu);
	int active = g_session != NULL;
	pthread_mutex_unlock(&g_sess_mu);
	return active;
}

struct np_proxy {
	int cli_fd;
	int real_fd;
	int np_fd;
	unsigned gen;
	struct sockaddr_un srv_addr;
	socklen_t srv_len;
	ConnectFn real_connect;
};

static int np_handle_down(struct np_proxy *p, short revents, int have_handle, uint32_t app_handle,
			  int *dropped_early, unsigned long *injected)
{
	if (!(revents & POLLIN)) {
		L("iap2sock: cpnp.down poll revents=0x%x - closing FIFO", revents);
		close(p->np_fd);
		p->np_fd = -1;
		return 0;
	}
	uint8_t hdr[4];
	if (np_read_full(p->np_fd, hdr, 4) < 0) {
		close(p->np_fd);
		p->np_fd = -1;
		return 0;
	}
	uint32_t tlen = ((uint32_t)hdr[0] << 24) | ((uint32_t)hdr[1] << 16) |
			((uint32_t)hdr[2] << 8) | (uint32_t)hdr[3];
	if (tlen < 64 || tlen > NP_MAX) {
		L("iap2sock: implausible cpnp.down frame len=%u - closing FIFO", tlen);
		close(p->np_fd);
		p->np_fd = -1;
		return 0;
	}
	uint8_t *tbuf = malloc(tlen);
	if (!tbuf) {
		L("iap2sock: cpnp.down malloc(%u) failed - closing FIFO", tlen);
		close(p->np_fd);
		p->np_fd = -1;
		return 0;
	}
	if (np_read_full(p->np_fd, tbuf, tlen) < 0) {
		free(tbuf);
		close(p->np_fd);
		p->np_fd = -1;
		return 0;
	}
	if (have_handle) {
		np_put_le32(tbuf + 0x3C, app_handle);
		uint32_t ev = np_le32(tbuf);
		int werr = np_send_full(p->cli_fd, tbuf, tlen);
		free(tbuf);
		if (werr < 0) return -1;
		(*injected)++;
		if (*injected <= 10 || *injected % 50 == 0)
			L("iap2sock: injected 0x%04x (%u bytes, handle=0x%08x, total=%lu)",
			  ev, tlen, app_handle, *injected);
	} else {
		free(tbuf);
		if (!(*dropped_early)++)
			L("iap2sock: wireless NowPlaying arrived before 0x2AFD registration - skipped");
	}
	return 0;
}

static void *np_proxy_thread(void *arg)
{
	struct np_proxy *p = (struct np_proxy *)arg;
	uint8_t *rbuf = malloc(65536);
	uint32_t app_handle = 0;
	int have_handle = 0, dropped_early = 0;
	unsigned long injected = 0;
	double next_probe_ms = p->real_fd < 0 ? mono_ms() + NP_UPSTREAM_PROBE_MS : 0.0;

	while (rbuf && p->gen == __atomic_load_n(&g_np_gen, __ATOMIC_ACQUIRE)) {
		struct pollfd pf[3] = {0};
		pf[0].fd = p->cli_fd;
		pf[0].events = POLLIN;
		pf[1].fd = p->real_fd;
		pf[1].events = p->real_fd >= 0 ? POLLIN : 0;
		pf[2].fd = p->np_fd;
		pf[2].events = p->np_fd >= 0 ? POLLIN : 0;

		int pr = poll(pf, 3, 500);
		if (pr < 0) {
			if (errno == EINTR) continue;
			break;
		}
		if (p->gen != __atomic_load_n(&g_np_gen, __ATOMIC_ACQUIRE)) break;

		if (pr > 0 && (pf[0].revents & (POLLIN | POLLHUP | POLLERR))) {
			ssize_t n = recv(p->cli_fd, rbuf, 65536, 0);
			if (n > 0) {
				if (n >= 64 && np_le32(rbuf) == 0x2AFDu) {
					app_handle = np_le32(rbuf + 0x3C);
					have_handle = 1;
					L("iap2sock: captured app_handle=0x%08x (upstream=%s)", app_handle,
					  p->real_fd >= 0 ? "live" : "none");
				}
				if (p->real_fd >= 0 && np_send_full(p->real_fd, rbuf, (size_t)n) < 0) {
					L("iap2sock: upstream write failed (errno=%d) - closing proxy so client reconnects", errno);
					break;
				}
			} else if (n == 0 || (errno != EINTR && errno != EAGAIN)) {
				break;
			}
		}

		if (pr > 0 && p->real_fd >= 0 && (pf[1].revents & (POLLIN | POLLHUP | POLLERR))) {
			ssize_t n = recv(p->real_fd, rbuf, 65536, 0);
			if (n > 0) {
				if (np_send_full(p->cli_fd, rbuf, (size_t)n) < 0) break;
			} else if (n == 0 || (errno != EINTR && errno != EAGAIN)) {
				L("iap2sock: upstream %s (errno=%d) - closing proxy so client reconnects",
				  n == 0 ? "closed" : "read error", n == 0 ? 0 : errno);
				break;
			}
		}

		if (pr > 0 && p->np_fd >= 0 && (pf[2].revents & (POLLIN | POLLERR | POLLNVAL))) {
			if (np_handle_down(p, pf[2].revents, have_handle, app_handle, &dropped_early, &injected) < 0)
				break;
		}

		if (p->real_fd < 0 && p->real_connect && p->srv_len > 0 && !np_wireless_active()) {
			double now = mono_ms();
			if (now >= next_probe_ms) {
				next_probe_ms = now + NP_UPSTREAM_PROBE_MS;
				if (access(p->srv_addr.sun_path, F_OK) == 0) {
					int probe_fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
					if (probe_fd >= 0) {
						int ok = p->real_connect(probe_fd, (const struct sockaddr *)&p->srv_addr, p->srv_len) == 0;
						close(probe_fd);
						if (ok) {
							L("iap2sock: upstream /tmp/iAp2Socket ready - closing proxy so client reconnects");
							break;
						}
					}
				}
			}
		}
	}

	free(rbuf);
	if (p->cli_fd >= 0) close(p->cli_fd);
	if (p->real_fd >= 0) close(p->real_fd);
	if (p->np_fd >= 0) close(p->np_fd);
	free(p);
	return NULL;
}

static void hexlog(const char *tag, const void *p, size_t n)
{
	static const char x[] = "0123456789abcdef";
	char h[2 * 256 + 1];
	size_t k = n > 256 ? 256 : n;
	for (size_t i = 0; i < k; i++) {
		unsigned char b = ((const unsigned char *)p)[i];
		h[2 * i] = x[b >> 4], h[2 * i + 1] = x[b & 15];
	}
	h[2 * k] = 0;
	L("%s len=%zu%s %s", tag, n, n > k ? " (cut)" : "", h);
}
EXPORT int connect(int fd, const struct sockaddr *addr, socklen_t len)
{
	static ConnectFn real;
	if (!real) real = (ConnectFn)next("connect");
	if (!real) return -1;
	if (addr && addr->sa_family == AF_UNIX && len > offsetof(struct sockaddr_un, sun_path)) {
		const struct sockaddr_un *u = (const struct sockaddr_un *)addr;
		size_t max_path = len - offsetof(struct sockaddr_un, sun_path);
		if (max_path > sizeof u->sun_path) max_path = sizeof u->sun_path;
		if (u->sun_path[0] != '\0' && strnlen(u->sun_path, max_path) == 15 &&
		    memcmp(u->sun_path, "/tmp/iAp2Socket", 15) == 0) {
			if (!disabled() && access(NP_DOWN, F_OK) == 0) {
				/* carplay_iAP2.service uses Type=simple, so AppProjection can race
				 * iAP2Service-2.0 binding /tmp/iAp2Socket. Pass real connect errors
				 * back for up to NP_CONNECT_GRACE_MS so AppProjection's native 50 ms
				 * retry loop connects and registers cleanly, while still falling back
				 * before ApplicationManager's 10 s watchdog if iAP2Service-2.0 is absent. */
				int real_fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
				if (real_fd >= 0 && real(real_fd, addr, len) != 0) {
					int saved_errno = errno;
					close(real_fd);
					real_fd = -1;
					pthread_mutex_lock(&g_np_grace_mu);
					double now = mono_ms();
					if (g_np_grace_start_ms == 0.0) {
						g_np_grace_start_ms = now;
						L("iap2sock: /tmp/iAp2Socket not ready (errno=%d) - passing through retries for %.0f ms",
						  saved_errno, NP_CONNECT_GRACE_MS);
					}
					double elapsed = now - g_np_grace_start_ms;
					if (elapsed < NP_CONNECT_GRACE_MS) {
						pthread_mutex_unlock(&g_np_grace_mu);
						errno = saved_errno;
						return -1;
					}
					g_np_grace_start_ms = 0.0;
					pthread_mutex_unlock(&g_np_grace_mu);
					L("iap2sock: upstream unavailable after %.0f ms (errno=%d) - standalone proxy",
					  elapsed, saved_errno);
				} else if (real_fd >= 0) {
					pthread_mutex_lock(&g_np_grace_mu);
					if (g_np_grace_start_ms != 0.0) {
						L("iap2sock: upstream ready after %.0f ms", mono_ms() - g_np_grace_start_ms);
						g_np_grace_start_ms = 0.0;
					}
					pthread_mutex_unlock(&g_np_grace_mu);
				}

				int sv[2] = {-1, -1};
				int np_fd = open(NP_DOWN, O_RDWR | O_NONBLOCK | O_CLOEXEC);
				if (np_fd >= 0) {
					uint8_t drain[4096];
					size_t drained = 0;
					while (drained < 4u * 1024u * 1024u) {
						ssize_t dr = read(np_fd, drain, sizeof drain);
						if (dr > 0) {
							drained += (size_t)dr;
							continue;
						}
						if (dr < 0 && errno == EINTR) continue;
						break;
					}
					if (drained > 0)
						L("iap2sock: drained %zu stale byte(s) from %s%s",
						  drained, NP_DOWN, drained >= 4u * 1024u * 1024u ? " (cap reached)" : "");
				}
				if (np_fd >= 0 && socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) == 0) {
					int orig_fl = fcntl(fd, F_GETFL);
					int orig_fd = fcntl(fd, F_GETFD);
					struct np_proxy *p = calloc(1, sizeof *p);
					if (p && dup2(sv[0], fd) >= 0) {
						if (sv[0] != fd) close(sv[0]);
						if (orig_fl >= 0 && (orig_fl & O_NONBLOCK)) {
							int fl = fcntl(fd, F_GETFL);
							if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
						}
						if (orig_fd >= 0 && (orig_fd & FD_CLOEXEC)) {
							int fdf = fcntl(fd, F_GETFD);
							if (fdf >= 0) (void)fcntl(fd, F_SETFD, fdf | FD_CLOEXEC);
						}
						p->cli_fd = sv[1];
						p->real_fd = real_fd;
						p->np_fd = np_fd;
						p->gen = __atomic_add_fetch(&g_np_gen, 1u, __ATOMIC_ACQ_REL);
						socklen_t cp_len = len <= (socklen_t)sizeof p->srv_addr
							? len : (socklen_t)sizeof p->srv_addr;
						memcpy(&p->srv_addr, addr, (size_t)cp_len);
						p->srv_len = cp_len;
						p->real_connect = real;
						pthread_attr_t attr;
						pthread_attr_init(&attr);
						pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
						pthread_t th;
						int rc = pthread_create(&th, &attr, np_proxy_thread, p);
						pthread_attr_destroy(&attr);
						if (rc == 0) {
							__atomic_store_n(&g_iap2_fd, fd, __ATOMIC_RELEASE);
							L("iap2sock: proxy active on fd=%d (upstream=%s, fifo=%s)",
							  fd, real_fd >= 0 ? "connected" : "none", NP_DOWN);
							return 0;
						}
						close(sv[1]);
						if (real_fd >= 0) close(real_fd);
						close(np_fd);
						free(p);
						/* fd was already dup2'd to a closed socketpair; fail cleanly */
						errno = EIO;
						return -1;
					}
					free(p);
					close(sv[0]);
					close(sv[1]);
				}
				if (real_fd >= 0) close(real_fd);
				if (np_fd >= 0) close(np_fd);
			}
			__atomic_store_n(&g_iap2_fd, fd, __ATOMIC_RELEASE);
			L("iap2sock: connect fd=%d", fd);
		}
	}
	return real(fd, addr, len);
}
typedef ssize_t (*SendFn)(int, const void *, size_t, int);
EXPORT ssize_t send(int fd, const void *buf, size_t n, int flags)
{
	static SendFn real;
	if (!real) real = (SendFn)next("send");
	if (!real) return -1;
	ssize_t r = real(fd, buf, n, flags);
	if (fd >= 0 && fd == __atomic_load_n(&g_iap2_fd, __ATOMIC_ACQUIRE)) {
		int saved_errno = errno;
		if (r < 0 && (errno == EBADF || errno == ENOTSOCK || errno == EPIPE || errno == ECONNRESET)) {
			int expected = fd;
			__atomic_compare_exchange_n(&g_iap2_fd, &expected, -1, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
		} else if (r > 0 && buf) {
			if (__atomic_load_n(&g_iap2_msgs, __ATOMIC_RELAXED) < (unsigned long)CPAAC_IAP2_LOG_MAX &&
			    __atomic_add_fetch(&g_iap2_msgs, 1ul, __ATOMIC_RELAXED) <= (unsigned long)CPAAC_IAP2_LOG_MAX)
				hexlog("iap2sock tx", buf, (size_t)r);
		}
		errno = saved_errno;
	}
	return r;
}
typedef ssize_t (*RecvFn)(int, void *, size_t, int);
EXPORT ssize_t recv(int fd, void *buf, size_t n, int flags)
{
	static RecvFn real;
	if (!real) real = (RecvFn)next("recv");
	if (!real) return -1;
	ssize_t r = real(fd, buf, n, flags);
	if (fd >= 0 && fd == __atomic_load_n(&g_iap2_fd, __ATOMIC_ACQUIRE)) {
		int saved_errno = errno;
		if (r == 0 || (r < 0 && (errno == EBADF || errno == ENOTSOCK || errno == ECONNRESET))) {
			int expected = fd;
			__atomic_compare_exchange_n(&g_iap2_fd, &expected, -1, 0, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
		} else if (r > 0) {
			if (__atomic_load_n(&g_iap2_msgs, __ATOMIC_RELAXED) < (unsigned long)CPAAC_IAP2_LOG_MAX &&
			    __atomic_add_fetch(&g_iap2_msgs, 1ul, __ATOMIC_RELAXED) <= (unsigned long)CPAAC_IAP2_LOG_MAX)
				hexlog("iap2sock rx", buf, (size_t)r);
		}
		errno = saved_errno;
	}
	return r;
}
#if CPAAC_ALSA_WRITE_HOOKS
/* Optional ALSA write/hw_params diagnostic hooks (off by default: -DCPAAC_ALSA_WRITE_HOOKS=1). */
typedef long alsa_sframes_t;
typedef unsigned long alsa_uframes_t;
typedef struct _snd_pcm snd_pcm_t;
static unsigned long g_wr_calls, g_wr_err, g_wr_short;
typedef alsa_sframes_t (*WriteiFn)(snd_pcm_t *, const void *, alsa_uframes_t);
typedef alsa_sframes_t (*AvailFn)(snd_pcm_t *);
typedef int (*DelayFn)(snd_pcm_t *, alsa_sframes_t *);
static void alsa_note(alsa_sframes_t r, alsa_uframes_t size, snd_pcm_t *pcm)
{
	g_wr_calls++;
	if (r < 0) { if (++g_wr_err <= 50) L("alsa: writei %lu frames -> %ld (total errors %lu)", size, r, g_wr_err); return; }
	if ((alsa_uframes_t)r != size) { if (++g_wr_short <= 50) L("alsa: writei short %ld/%lu (total shorts %lu)", r, size, g_wr_short); }
	if ((g_wr_calls % 1000) == 0) {
		AvailFn av = (AvailFn)dlsym(RTLD_NEXT, "snd_pcm_avail_update");
		DelayFn dl = (DelayFn)dlsym(RTLD_NEXT, "snd_pcm_delay");
		alsa_sframes_t a = av ? av(pcm) : -1, d = -1;
		if (dl && dl(pcm, &d) != 0) d = -1;
		L("alsa: calls=%lu avail=%ld delay=%ld errors=%lu shorts=%lu", g_wr_calls, a, d, g_wr_err, g_wr_short);
	}
}
EXPORT alsa_sframes_t snd_pcm_writei(snd_pcm_t *pcm, const void *buf, alsa_uframes_t size)
{
	static WriteiFn real;
	if (!real) real = (WriteiFn)next("snd_pcm_writei");
	if (!real) return -38; /* -ENOSYS */
	alsa_sframes_t r = real(pcm, buf, size);
	alsa_note(r, size, pcm);
	return r;
}
EXPORT alsa_sframes_t snd_pcm_mmap_writei(snd_pcm_t *pcm, const void *buf, alsa_uframes_t size)
{
	static WriteiFn real;
	if (!real) real = (WriteiFn)next("snd_pcm_mmap_writei");
	if (!real) return snd_pcm_writei(pcm, buf, size);
	alsa_sframes_t r = real(pcm, buf, size);
	alsa_note(r, size, pcm);
	return r;
}

/* ALSA parameter hooks: log (and optionally override) the period/buffer/resampling DeviceALSA asks
 * for. The pops are output-side; a larger buffer or a different resampling mode is the A/B
 * candidate. Config: /run/iap2bt/cpaac.alsa with period_us=, buffer_us=, resample= (0/1). */
typedef int (*HwTimeFn)(snd_pcm_t *, void *, unsigned int *, int *);
static int alsa_cfg(const char *key, long *out) { return conf_get(CPAAC_RUNDIR "/cpaac.alsa", key, out); }
EXPORT int snd_pcm_hw_params_set_period_time_near(snd_pcm_t *pcm, void *params, unsigned int *val, int *dir)
{
	static HwTimeFn real;
	if (!real) real = (HwTimeFn)next("snd_pcm_hw_params_set_period_time_near");
	if (!real) return -38;
	unsigned int want = val ? *val : 0;
	long ov;
	if (alsa_cfg("period_us", &ov) && ov > 0 && val) *val = (unsigned int)ov;
	int r = real(pcm, params, val, dir);
	L("alsa: period_time_near %u -> %u us (dir %d, r %d)%s", want, val ? *val : 0, dir ? *dir : 0, r,
	  (val && *val != want) ? " [override]" : "");
	return r;
}
EXPORT int snd_pcm_hw_params_set_buffer_time_near(snd_pcm_t *pcm, void *params, unsigned int *val, int *dir)
{
	static HwTimeFn real;
	if (!real) real = (HwTimeFn)next("snd_pcm_hw_params_set_buffer_time_near");
	if (!real) return -38;
	unsigned int want = val ? *val : 0;
	long ov;
	if (alsa_cfg("buffer_us", &ov) && ov > 0 && val) *val = (unsigned int)ov;
	int r = real(pcm, params, val, dir);
	L("alsa: buffer_time_near %u -> %u us (dir %d, r %d)%s", want, val ? *val : 0, dir ? *dir : 0, r,
	  (val && *val != want) ? " [override]" : "");
	return r;
}
typedef int (*ResampleFn)(snd_pcm_t *, void *, unsigned int);
EXPORT int snd_pcm_hw_params_set_rate_resample(snd_pcm_t *pcm, void *params, unsigned int val)
{
	static ResampleFn real;
	if (!real) real = (ResampleFn)next("snd_pcm_hw_params_set_rate_resample");
	if (!real) return -38;
	long ov;
	unsigned int want = val;
	if (alsa_cfg("resample", &ov)) val = (unsigned int)ov;
	int r = real(pcm, params, val);
	L("alsa: set_rate_resample %u -> %u (r %d)%s", want, val, r, val != want ? " [override]" : "");
	return r;
}
#endif /* CPAAC_ALSA_WRITE_HOOKS */

__attribute__((constructor)) static void hello(void)
{
	char exe[256] = "";
	ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
	if (n > 0) exe[n] = 0;
	L("cpaac loaded into pid %d (%s)%s", (int)getpid(), exe, disabled() ? " - DISABLED by " OFF_FLAG : "");
	if (!disabled()) verbose_airplay_logs();
	load_srcvers();
	if (g_srcvers[0]) L("receiver version for the phone: %s (/info, RTSP Server header)", g_srcvers);
}
