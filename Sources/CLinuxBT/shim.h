#include <dbus/dbus.h>
#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

// From <bluetooth/l2cap.h>, which needs bluez-libs-devel: same layout, no extra package.
struct gc_sockaddr_l2 {
    sa_family_t l2_family;
    unsigned short l2_psm;
    uint8_t l2_bdaddr[6];
    unsigned short l2_cid;
    uint8_t l2_bdaddr_type;
};

/// Opens an L2CAP channel: LE credit-based (`type` 1 public, 2 random) or Bluetooth classic
/// (`type` 0, basic mode). `addr` is in display order (AA:BB:...).
/// Returns the socket, or -1 with errno set. `mtu` receives the largest SDU we may write.
static inline int gc_l2cap_connect(const uint8_t *addr, int type, uint16_t psm, uint16_t *mtu) {
    int fd = socket(31 /* AF_BLUETOOTH */, SOCK_SEQPACKET | SOCK_CLOEXEC, 0 /* BTPROTO_L2CAP */);
    if (fd < 0) return -1;
    struct gc_sockaddr_l2 local = {0};
    local.l2_family = 31;
    local.l2_bdaddr_type = type ? 1 : 0; // BDADDR_LE_PUBLIC : BDADDR_BREDR
    struct gc_sockaddr_l2 remote = {0};
    remote.l2_family = 31;
    remote.l2_psm = psm; // little-endian host
    for (int i = 0; i < 6; i++) remote.l2_bdaddr[i] = addr[5 - i];
    remote.l2_bdaddr_type = type; // BDADDR_BREDR, BDADDR_LE_PUBLIC, BDADDR_LE_RANDOM
    if (bind(fd, (struct sockaddr *)&local, sizeof local) < 0 ||
        connect(fd, (struct sockaddr *)&remote, sizeof remote) < 0) {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
    uint16_t value = 0;
    socklen_t length = sizeof value;
    *mtu = getsockopt(fd, 274 /* SOL_BLUETOOTH */, 12 /* BT_SNDMTU */, &value, &length) == 0 ? value : 0;
    return fd;
}
