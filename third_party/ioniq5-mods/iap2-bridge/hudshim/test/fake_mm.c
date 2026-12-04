/* desk test: stands in for micommanager_userspace (the binary is given that name), linked so that
 * the host build of the shim comes before libc - as libdlt comes before libpthread on the car.
 * Writes nav and non-nav micom frames to the pty at SHIM_TTY, first without, then with the flag. */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static void frame(uint8_t *f, size_t *n, uint8_t op, uint16_t id, const uint8_t *d, uint8_t dl) {
    size_t k = 0;
    f[k++] = 0xAA; f[k++] = 0x04; f[k++] = op;
    f[k++] = op == 0x00 ? 0x0B : (uint8_t)(2 + 1 + dl + 1);
    f[k++] = id >> 8; f[k++] = id & 0xFF; f[k++] = op == 0x00 ? 8 : dl;
    memcpy(f + k, d, dl); k += dl;
    if (op == 0x03) f[k++] = 0;
    uint8_t x = 0;
    for (size_t i = 0; i < k; i++) x ^= f[i];
    f[k++] = x;
    *n = k;
}

static void burst(int fd) {
    uint8_t a[64], b[64], c[128], t[64];
    size_t na, nb, nc, nt;
    const uint8_t idle[8] = {0x08, 0, 0, 0x1e, 0, 0, 0, 0}, other[8] = {0xff, 0x13, 0xff, 0xff, 0x7f, 0xff, 0xff, 0xff};
    const uint8_t eta[8] = {0xff, 0xff, 0xff, 0x1e, 0xff, 0xff, 0x60, 0}, txt[3] = {0xF0, 0, 0};
    frame(a, &na, 0x00, 0x4CC, idle, 8);
    frame(b, &nb, 0x00, 0x4D8, other, 8);
    (void)!write(fd, a, na);                        /* nav alone */
    (void)!write(fd, b, nb);                        /* not nav */
    frame(c, &nc, 0x00, 0x4E8, eta, 8);      /* nav + not nav in one write */
    memcpy(c + nc, b, nb); nc += nb;
    (void)!write(fd, c, nc);
    frame(t, &nt, 0x03, 0x6E7, txt, 3);      /* nav text (micom ISO-TP) */
    (void)!write(fd, t, nt);
    (void)!write(fd, "hello", 5);                   /* not micom frames */
}

int main(int argc, char **argv) {
    const char *tty = argv[1], *flag = argv[2];
    int fd = open(tty, O_WRONLY | O_NOCTTY);
    if (fd < 0) { perror("open tty"); return 1; }
    struct termios tio;
    tcgetattr(fd, &tio); cfmakeraw(&tio); tcsetattr(fd, TCSANOW, &tio);
    unlink(flag);
    burst(fd);
    FILE *f = fopen(flag, "w"); fputs("1", f); fclose(f);
    burst(fd);
    (void)argc;
    return 0;
}
