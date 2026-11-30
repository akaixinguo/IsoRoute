#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <getopt.h>
#include <inttypes.h>
#include <linux/netlink.h>
#include <sched.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define DEFAULT_RCVBUF (4U * 1024U * 1024U)
#define RECV_BUFFER_SIZE 65536U

struct config {
    int netns_fd;
    uint32_t groups;
    unsigned int rcvbuf;
};

static volatile sig_atomic_t g_stop = 0;

static void usage(FILE *out, const char *prog)
{
    fprintf(out,
            "Usage: %s --groups BITMASK [options]\n"
            "  --netns-fd FD        Inherited file descriptor for target netns (optional)\n"
            "  --groups BITMASK     Multicast group bitmask, decimal or hex\n"
            "  --rcvbuf BYTES       Socket receive buffer, default %u\n"
            "  -h, --help           Show help\n"
            "\n"
            "Examples:\n"
            "  exec {nsfd}</proc/self/ns/net\n"
            "  %s --netns-fd \"$nsfd\" --groups 0x40\n",
            prog, DEFAULT_RCVBUF, prog);
}

static int parse_u32(const char *text, uint32_t *value)
{
    char *end = NULL;
    unsigned long long parsed = 0;

    errno = 0;
    parsed = strtoull(text, &end, 0);
    if (errno != 0 || end == text || *end != '\0' || parsed > UINT32_MAX) {
        return -1;
    }
    *value = (uint32_t) parsed;
    return 0;
}

static int parse_fd(const char *text, int *value)
{
    char *end = NULL;
    long parsed = 0;

    errno = 0;
    parsed = strtol(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0' || parsed < 0 || parsed > INT32_MAX) {
        return -1;
    }
    *value = (int) parsed;
    return 0;
}

static void handle_signal(int signo)
{
    (void) signo;
    g_stop = 1;
}

static int install_signal_handlers(void)
{
    struct sigaction sa;

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_signal;
    if (sigemptyset(&sa.sa_mask) != 0) {
        return -1;
    }
    if (sigaction(SIGINT, &sa, NULL) != 0) {
        return -1;
    }
    if (sigaction(SIGTERM, &sa, NULL) != 0) {
        return -1;
    }
    return 0;
}

static int validate_config(const struct config *cfg)
{
    if (cfg->groups == 0) {
        fprintf(stderr, "--groups must be non-zero\n");
        return -1;
    }
    if (cfg->rcvbuf == 0) {
        fprintf(stderr, "--rcvbuf must be greater than zero\n");
        return -1;
    }
    return 0;
}

static int open_subscriber_socket(const struct config *cfg)
{
    struct sockaddr_nl addr;
    int fd = -1;
    int rcvbuf = (int) cfg->rcvbuf;

    fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0) {
        return -1;
    }

    if (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf)) != 0) {
        close(fd);
        return -1;
    }

    memset(&addr, 0, sizeof(addr));
    addr.nl_family = AF_NETLINK;
    addr.nl_groups = cfg->groups;

    if (bind(fd, (struct sockaddr *) &addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }

    return fd;
}

int main(int argc, char **argv)
{
    struct config cfg;
    int fd = -1;
    static const struct option long_options[] = {
        {"netns-fd", required_argument, NULL, 'n'},
        {"groups", required_argument, NULL, 'g'},
        {"rcvbuf", required_argument, NULL, 'r'},
        {"help", no_argument, NULL, 'h'},
        {0, 0, 0, 0},
    };

    memset(&cfg, 0, sizeof(cfg));
    cfg.netns_fd = -1;
    cfg.rcvbuf = DEFAULT_RCVBUF;

    while (1) {
        int option_index = 0;
        int opt = getopt_long(argc, argv, "n:g:r:h", long_options, &option_index);

        if (opt == -1) {
            break;
        }

        switch (opt) {
        case 'n':
            if (parse_fd(optarg, &cfg.netns_fd) != 0) {
                fprintf(stderr, "invalid --netns-fd: %s\n", optarg);
                return 1;
            }
            break;
        case 'g':
            if (parse_u32(optarg, &cfg.groups) != 0) {
                fprintf(stderr, "invalid --groups: %s\n", optarg);
                return 1;
            }
            break;
        case 'r':
            if (parse_u32(optarg, &cfg.rcvbuf) != 0) {
                fprintf(stderr, "invalid --rcvbuf: %s\n", optarg);
                return 1;
            }
            break;
        case 'h':
            usage(stdout, argv[0]);
            return 0;
        default:
            usage(stderr, argv[0]);
            return 1;
        }
    }

    if (validate_config(&cfg) != 0) {
        return 1;
    }

    if (install_signal_handlers() != 0) {
        perror("sigaction");
        return 1;
    }

    if (cfg.netns_fd >= 0) {
        if (setns(cfg.netns_fd, CLONE_NEWNET) != 0) {
            perror("setns");
            return 1;
        }
    }

    fd = open_subscriber_socket(&cfg);
    if (fd < 0) {
        perror("socket/bind");
        return 1;
    }

    printf("netlink_subscriber configuration\n");
    printf("  netns fd:     %d\n", cfg.netns_fd);
    printf("  groups:       0x%08" PRIx32 "\n", cfg.groups);
    printf("  rcvbuf:       %u\n", cfg.rcvbuf);
    printf("  status:       blocking recvmsg loop\n");
    fflush(stdout);

    while (!g_stop) {
        char buffer[RECV_BUFFER_SIZE];
        struct iovec iov;
        struct msghdr msg;
        ssize_t received = 0;

        memset(&iov, 0, sizeof(iov));
        memset(&msg, 0, sizeof(msg));
        iov.iov_base = buffer;
        iov.iov_len = sizeof(buffer);
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;

        received = recvmsg(fd, &msg, 0);
        if (received < 0) {
            if (errno == EINTR && g_stop) {
                break;
            }
            if (errno == EINTR) {
                continue;
            }
            perror("recvmsg");
            close(fd);
            return 1;
        }
    }

    close(fd);
    return 0;
}
