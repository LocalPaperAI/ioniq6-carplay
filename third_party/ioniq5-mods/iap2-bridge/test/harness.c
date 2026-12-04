/* Drives the real vbtd tap (patch/cave.s) with its vbtd entry points swapped for stubs: the FIFO
 * path, the jump back into vbtd (-> ret) and vbtd's UIPC_Open/Read/Ioctl_Client (-> the stubs
 * below, which print what they were asked) are the only differences.
 *   harness event <event> <hex payload> <offset> <layer_specific>   BrcmSpp_uipc_cback(hdr)
 *   harness ready <channel> <hex>     event 4; the read stub hands out <hex> once, then 0
 *   harness open  <channel>           the UIPC_Open_Client wrapper (open_kick)
 *   harness serve <channel> <secs>    open_kick (starts the real TX thread), then stay alive
 * Bytes between header and payload are 0xAA so a wrong offset shows up as AA. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

void cave_entry(void *bt_hdr);
int open_kick(int ch, void *cback);

static uint8_t queued[4096];
static size_t queued_len;
static int handed_out;

static size_t unhex(const char *hex, uint8_t *out)
{
    size_t n = strlen(hex) / 2;
    for (size_t i = 0; i < n; i++)
        sscanf(hex + 2 * i, "%2hhx", &out[i]);
    return n;
}

uint32_t uipc_read_stub(uint8_t ch, uint16_t *evt, uint8_t *buf, uint16_t len)
{
    (void)evt;
    size_t n = handed_out ? 0 : (queued_len < len ? queued_len : len);
    if (n)
        memcpy(buf, queued, n);
    handed_out = 1;
    printf("read(ch=%u, len=%u) -> %zu\n", ch, len, n);
    return (uint32_t)n;
}

int uipc_ioctl_stub(uint8_t ch, int req, void *p)
{
    printf("ioctl(ch=%u, req=%d, param=%p)\n", ch, req, p);
    return 1;
}

int uipc_open_stub(uint8_t ch, void *cb)
{
    printf("open(ch=%u, cback=%p)\n", ch, cb);
    return 1;
}

uint32_t con_of_uipc_stub(uint8_t ch)
{
    return ch - 11; /* DG channels 11.. map to connections 0.. */
}

int spp_send_stub(uint32_t con, const uint8_t *data, int len)
{
    printf("spp_send(con=%u, len=%d) ", con, len);
    for (int i = 0; i < len; i++)
        printf("%02x", data[i]);
    printf("\n");
    return 0;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc >= 6 && !strcmp(argv[1], "event")) {
        uint16_t off = (uint16_t)atoi(argv[4]);
        uint8_t payload[4096];
        size_t n = unhex(argv[3], payload);
        uint8_t *buf = calloc(1, 8 + off + n);
        uint16_t hdr[4] = { (uint16_t)atoi(argv[2]), (uint16_t)n, off, (uint16_t)strtol(argv[5], NULL, 0) };
        memcpy(buf, hdr, sizeof hdr);
        memset(buf + 8, 0xAA, off);
        memcpy(buf + 8 + off, payload, n);
        cave_entry(buf);
    } else if (argc >= 4 && !strcmp(argv[1], "ready")) {
        queued_len = unhex(argv[3], queued);
        uint16_t hdr[4] = { 4, 0, 0, (uint16_t)atoi(argv[2]) };
        cave_entry(hdr);
    } else if (argc >= 3 && !strcmp(argv[1], "open")) {
        printf("open_kick -> %d\n", open_kick(atoi(argv[2]), (void *)0x1234) & 0xff);
    } else if (argc >= 4 && !strcmp(argv[1], "serve")) {
        /* open the channel (starts the real TX thread), then live while it serves the FIFO */
        printf("open_kick -> %d\n", open_kick(atoi(argv[2]), (void *)0x1234) & 0xff);
        sleep((unsigned)atoi(argv[3]));
    } else {
        fprintf(stderr, "usage: see header\n");
        return 2;
    }
    return 0;
}
