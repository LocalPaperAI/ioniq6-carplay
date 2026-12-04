/* fake_airplay.c - stands in for libAirPlay / the media framework's stub behind libcpaac.so in the
 * desk test: records the audioFormats/audioLatencies entries it is given and plays the "original"
 * AudioConverter for every converter the shim passes on. Loaded after libcpaac.so, so the shim's
 * RTLD_NEXT lookups land here. "CFStrings" in the test are plain C strings. */
#include <stdint.h>
#include <stdio.h>

#define EXPORT __attribute__((visibility("default")))

EXPORT char fake_log[4096];
EXPORT int fake_log_len;
static void rec(const char *s)
{
	if (fake_log_len >= (int)sizeof fake_log - 1) return;
	int n = snprintf(fake_log + fake_log_len, sizeof fake_log - fake_log_len, "%s;", s);
	if (n > 0) fake_log_len += n;
	if (fake_log_len > (int)sizeof fake_log - 1) fake_log_len = sizeof fake_log - 1;
}

EXPORT const char *CFStringGetCStringPtr(const void *s, uint32_t enc) { return s; }

EXPORT int32_t AirPlayInfoArrayAddAudioFormat(void **arr, uint32_t type, const void *audio_type, uint64_t in, uint64_t out)
{
	char b[128];
	snprintf(b, sizeof b, "fmt %u %s in=%llx out=%llx", type, (const char *)audio_type, (unsigned long long)in,
		 (unsigned long long)out);
	rec(b);
	return 0;
}

EXPORT int32_t AirPlayInfoArrayAddAudioLatency(void **arr, uint32_t type, const void *audio_type, uint32_t rate,
					       uint32_t size, uint32_t channels, uint32_t in_us, uint32_t out_us)
{
	char b[128];
	snprintf(b, sizeof b, "lat %u %s out=%u", type, (const char *)audio_type, out_us);
	rec(b);
	return 0;
}

static int sentinel;
EXPORT int32_t AudioConverterNew(const void *src, const void *dst, void **out) { rec("orig New"); *out = &sentinel; return 0; }
EXPORT int32_t AudioConverterDispose(void *c) { rec(c == &sentinel ? "orig Dispose" : "orig Dispose ?"); return 0; }
EXPORT int32_t AudioConverterReset(void *c) { rec("orig Reset"); return 0; }
EXPORT int32_t AudioConverterSetProperty(void *c, uint32_t p, uint32_t s, const void *d) { rec("orig SetProperty"); return 0; }
EXPORT int32_t AudioConverterFillComplexBuffer(void *c, void *proc, void *user, uint32_t *io, void *out, void *desc)
{
	rec("orig Fill");
	return 0;
}

/* /info diagnostics: the "plist" serialises to 9 fixed bytes */
static int info_obj;
EXPORT void *AirPlayCopyServerInfo(void *server, void *props, void *err) { rec("orig CopyServerInfo"); return &info_obj; }
EXPORT uint64_t AirPlayGetFeatures(void *server) { return 0x6104040280ULL; }
static const char xml[] = "bplist00\x01";
EXPORT void *CFPropertyListCreateData(void *alloc, const void *plist, long format, unsigned long opts, void **err)
{
	return plist == &info_obj && format == 200 ? (void *)xml : NULL;
}
EXPORT long CFDataGetLength(const void *d) { return d == (const void *)xml ? (long)sizeof xml - 1 : ((const long *)d)[1]; }
EXPORT const char *CFDataGetBytePtr(const void *d) { return d == (const void *)xml ? d : ((const char *const *)d)[2]; }
EXPORT void CFRelease(const void *o) { rec("CFRelease"); }

/* iAP2-in-session tunnel: a "dictionary" holds just the data blob, CFData is {type, len, bytes} */
#include <stdlib.h>
#include <string.h>
typedef struct { unsigned long type; long n; unsigned char *p; } FakeData;
typedef struct { FakeData *data; } FakeDict;
EXPORT void *CFStringCreateWithCString(void *a, const char *s, uint32_t enc) { return strdup(s); }
/* SETUP plists: a tagged dictionary (type 9) of string keys, a tagged array (type 8) of strings;
 * an untagged FakeDict (first word a pointer) is the tunnel's {data} */
typedef struct { unsigned long type; int n; const char *k[8]; const void *v[8]; } KDict;
typedef struct { unsigned long type; long n; const char *s[8]; } KArray;
EXPORT const void *CFDictionaryGetValue(const void *d, const void *k)
{
	if (d && *(const unsigned long *)d == 9) {
		const KDict *kd = d;
		for (int i = 0; i < kd->n; i++)
			if (strcmp(kd->k[i], k) == 0) return kd->v[i];
		return NULL;
	}
	return strcmp(k, "data") ? NULL : ((const FakeDict *)d)->data;
}
EXPORT void CFDictionarySetValue(void *d, const void *k, const void *v)
{
	if (!d || *(unsigned long *)d != 9) return;
	KDict *kd = d;
	for (int i = 0; i < kd->n; i++)
		if (strcmp(kd->k[i], k) == 0) { kd->v[i] = v; return; }
	if (kd->n < 8) kd->k[kd->n] = strdup(k), kd->v[kd->n++] = v;
}
EXPORT void *CFDictionaryCreateMutableCopy(void *a, long cap, const void *d)
{
	if (!d || *(const unsigned long *)d != 9) return NULL;
	KDict *c = malloc(sizeof *c);
	memcpy(c, d, sizeof *c);
	rec("MutableCopy");
	return c;
}
EXPORT unsigned long CFArrayGetTypeID(void) { return 8; }
EXPORT long CFArrayGetCount(const void *a) { return ((const KArray *)a)->n; }
EXPORT const void *CFArrayGetValueAtIndex(const void *a, long i) { return ((const KArray *)a)->s[i]; }
EXPORT int32_t CFArrayEnsureCreatedAndAppendCString(void **a, const char *s, size_t n)
{
	if (!*a) *a = calloc(1, sizeof(KArray)), ((KArray *)*a)->type = 8;
	KArray *ka = *a;
	if (ka->n >= 8) return -1;
	ka->s[ka->n++] = strdup(s);
	return 0;
}
EXPORT unsigned long CFGetTypeID(const void *o) { return *(const unsigned long *)o; }
EXPORT unsigned long CFDataGetTypeID(void) { return 7; }
EXPORT void *CFDataCreate(void *a, const void *p, long n)
{
	FakeData *d = malloc(sizeof *d);
	d->type = 7, d->n = n, d->p = malloc(n + 1);
	memcpy(d->p, p, n);
	return d;
}
EXPORT int32_t AirPlayReceiverSessionSendiAPMessage(void *session, const void *data, void *completion, void *ctx)
{
	const FakeData *d = data;
	char b[96];
	snprintf(b, sizeof b, "send %.*s", (int)d->n, (const char *)d->p);
	rec(b);
	return 0;
}
EXPORT int32_t AirPlayReceiverSessionControl(void *s, uint32_t f, const void *cmd, const void *q, const void *p, void **o)
{
	char b[64];
	snprintf(b, sizeof b, "orig SessionControl %s", (const char *)cmd);
	rec(b);
	return 0;
}
EXPORT int32_t AirPlayReceiverSessionPlatformControl(void *s, uint32_t f, const void *cmd, const void *q, const void *p, void **o)
{
	char b[64];
	snprintf(b, sizeof b, "orig PlatformControl %s", (const char *)cmd);
	rec(b);
	return 0;
}
EXPORT void AirPlayReceiverSessionPlatformFinalize(void *s) { rec("orig Finalize"); }
/* a session SETUP (request has "features") gets this SDK's reply: ports only, no enabledFeatures */
EXPORT KDict fake_setup_reply = {9, 2, {"eventPort", "timingPort"}, {"5001", "6020"}};
EXPORT int32_t AirPlayReceiverSessionSetup(void *session, const void *request, void **response)
{
	*response = request && CFDictionaryGetValue(request, "features") ? (void *)&fake_setup_reply : (void *)&info_obj;
	return 0;
}
/* libAirPlay log categories {level (-1 = uninitialised), default level, ...} */
EXPORT int32_t gLogCategory_AirPlayReceiverCore[4] = {-1, 0x32, 0, 0};
EXPORT int32_t gLogCategory_AirPlayReceiverServer[4] = {0x32, 0x32, 0, 0};
EXPORT int32_t gLogCategory_AirPlayReceiverStats[4] = {0x32, 0x32, 0, 0};
/* the output callback's read; the test sets the session fields the shim's playout check reads */
EXPORT int32_t AirPlayReceiverSessionReadAudio(void *session, uint32_t type, uint32_t sample_time, uint64_t host_time,
					       void *buf, size_t len)
{
	memset(buf, 0, len);
	return 0;
}
#include <stdarg.h>
EXPORT int32_t HTTPHeader_AddFieldF(void *hdr, const char *name, const char *fmt, ...)
{
	char v[160], b[200];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(v, sizeof v, fmt, ap);
	va_end(ap);
	snprintf(b, sizeof b, "hdr %s: %s", name, v);
	rec(b);
	return hdr == (void *)0x1234 ? 7 : 0;
}

/* iAP data stream (type 130): CF numbers are {10, value}; the reply is built from these fakes; the
 * pairing key derivation records its salt/info and yields 0x11 x 32; the cipher is the unit's own,
 * from the firmware's libCoreUtils loaded on the side (DEEPBIND: its CF stays its own) */
#include <dlfcn.h>
typedef struct { unsigned long type; long long v; } KNum;
EXPORT const char kCFLDictionaryKeyCallBacksCFLTypes[8], kCFLDictionaryValueCallBacksCFLTypes[8], kCFLArrayCallBacksCFLTypes[8];
EXPORT void *CFDictionaryCreateMutable(void *a, long cap, const void *k, const void *v)
{
	KDict *d = calloc(1, sizeof *d);
	d->type = 9;
	return d;
}
EXPORT void *CFArrayCreateMutable(void *a, long cap, const void *cb)
{
	KArray *r = calloc(1, sizeof *r);
	r->type = 8;
	return r;
}
EXPORT void CFArrayAppendValue(void *a, const void *v)
{
	KArray *r = a;
	if (r->n < 8) r->s[r->n++] = v;
}
EXPORT void *CFNumberCreate(void *a, long t, const void *p)
{
	KNum *n = malloc(sizeof *n);
	n->type = 10, n->v = t == 4 ? *(const long long *)p : *(const int *)p;
	return n;
}
EXPORT int CFNumberGetValue(const void *n, long t, void *out)
{
	if (!n || *(const unsigned long *)n != 10 || t != 4) return 0;
	*(long long *)out = ((const KNum *)n)->v;
	return 1;
}
EXPORT void *CFNumberCreateInt64(int64_t v) { long long x = v; return CFNumberCreate(NULL, 4, &x); }
EXPORT int64_t CFGetInt64(const void *n, int32_t *err)
{
	long long v = 0;
	int ok = CFNumberGetValue(n, 4, &v);
	if (err) *err = ok ? 0 : -6735;
	return v;
}
/* the media framework's stream property setter: records "orig StreamSet <key>=<number>" */
EXPORT int32_t _AudioStreamSetProperty(void *stream, const void *prop, const void *value)
{
	char b[96];
	long long v = -1;
	CFNumberGetValue(value, 4, &v);
	snprintf(b, sizeof b, "orig StreamSet %s=%lld", (const char *)prop, v);
	rec(b);
	return 0;
}
EXPORT char fake_derive[256];
EXPORT int32_t PairingSessionDeriveKey(void *ps, const void *salt, size_t sl, const void *info, size_t il, size_t kl, void *out)
{
	snprintf(fake_derive, sizeof fake_derive, "%p %.*s %.*s %zu", ps, (int)sl, (const char *)salt, (int)il, (const char *)info, kl);
	memset(out, 0x11, kl);
	return 0;
}
EXPORT int32_t chacha20_poly1305_decrypt_all_64x64(const uint8_t *key, const uint8_t *nonce, const void *aad, size_t al,
						   const void *ct, size_t cl, void *pt, const uint8_t *tag)
{
	static int32_t (*real)(const uint8_t *, const uint8_t *, const void *, size_t, const void *, size_t, void *, const uint8_t *);
	if (!real) {
		const char *rf = getenv("CPAAC_TEST_COREUTILS");
		void *h = rf ? dlopen(rf, RTLD_NOW | RTLD_LOCAL | RTLD_DEEPBIND) : NULL;
		if (h) *(void **)&real = dlsym(h, "chacha20_poly1305_decrypt_all_64x64");
		if (!real) { rec("no CoreUtils chacha"); return -1; }
	}
	return real(key, nonce, aad, al, ct, cl, pt, tag);
}

/* receiver identity + Bonjour TXT: a fixed identity, TXT values recorded as "txt key=value;" */
EXPORT int32_t AirPlayCopyHomeKitPairingIdentity(char **out_id, uint8_t *out_pk)
{
	if (out_id) *out_id = strdup("1b240e48-test-pi");
	if (out_pk) for (int i = 0; i < 32; i++) out_pk[i] = (uint8_t)i;
	return 0;
}
EXPORT int32_t TXTRecordSetValue(void *txt, const char *key, uint8_t len, const void *value)
{
	char b[160];
	snprintf(b, sizeof b, "txt %s=%.*s", key, (int)len, value ? (const char *)value : "");
	rec(b);
	return 0;
}
