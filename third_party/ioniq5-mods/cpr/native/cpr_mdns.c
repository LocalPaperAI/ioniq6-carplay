/* cpr_mdns - registers the receiver as _airplay._tcp with the head unit's own mdnsd (libdns_sd, as the
 * car's receiver does) and stays registered until it is killed.
 *   cpr_mdns <name> <port> [txt-entry ...]      e.g. deviceid=00:11:22:33:44:55 srcvers=950.7.1
 * dns_sd.h is not on the build host: the calls are declared from Apple's public dns_sd API. */
#include <arpa/inet.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

typedef struct _DNSServiceRef_t *DNSServiceRef;
typedef void (*RegisterReply)(DNSServiceRef, uint32_t flags, int32_t err, const char *name, const char *regtype,
			      const char *domain, void *ctx);
int32_t DNSServiceRegister(DNSServiceRef *ref, uint32_t flags, uint32_t ifindex, const char *name, const char *regtype,
			   const char *domain, const char *host, uint16_t port_be, uint16_t txt_len, const void *txt,
			   RegisterReply cb, void *ctx);
int32_t DNSServiceProcessResult(DNSServiceRef ref);

static void registered(DNSServiceRef r, uint32_t flags, int32_t err, const char *name, const char *regtype,
		       const char *domain, void *ctx)
{
	(void)r; (void)flags; (void)ctx;
	printf("cpr_mdns: %s %s.%s%s (err %d)\n", err ? "NOT registered" : "registered", name, regtype, domain, err);
	fflush(stdout);
}

int main(int argc, char **argv)
{
	if (argc < 3) { fprintf(stderr, "usage: cpr_mdns <name> <port> [txt ...]\n"); return 2; }
	int port = 0;
	for (const char *p = argv[2]; *p >= '0' && *p <= '9'; p++) port = port * 10 + (*p - '0');
	unsigned char txt[1024];
	size_t n = 0;
	for (int i = 3; i < argc; i++) {
		size_t l = strlen(argv[i]);
		if (l > 255 || n + 1 + l > sizeof txt) break;
		txt[n++] = (unsigned char)l;
		memcpy(txt + n, argv[i], l);
		n += l;
	}
	DNSServiceRef ref = NULL;
	int32_t err = DNSServiceRegister(&ref, 0, 0, argv[1], "_airplay._tcp", NULL, NULL, htons((uint16_t)port),
					 (uint16_t)n, n ? txt : NULL, registered, NULL);
	if (err) { printf("cpr_mdns: DNSServiceRegister failed %d (is mdnsd running?)\n", err); return 1; }
	while (DNSServiceProcessResult(ref) == 0) {}
	printf("cpr_mdns: the connection to mdnsd ended\n");
	pause();
	return 0;
}
