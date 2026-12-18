#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

static bool is_valid_bsd_name(const char *s) {
    if (!s || strncmp(s, "disk", 4) != 0) return false;
    const char *p = s + 4;
    if (!isdigit((unsigned char)*p)) return false;
    while (isdigit((unsigned char)*p)) p++;
    if (*p != 's') return false;
    p++;
    if (!isdigit((unsigned char)*p)) return false;
    while (isdigit((unsigned char)*p)) p++;
    return *p == '\0';
}

static void run_diskutil(const char *subcmd, const char *devpath) {
    pid_t pid = fork();
    if (pid == 0) {
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            close(devnull);
        }
        execl("/usr/sbin/diskutil", "diskutil", subcmd, devpath, (char *)NULL);
        _exit(127);
    } else if (pid > 0) {
        int status = 0;
        waitpid(pid, &status, 0);
    }
}

static int send_fd(int sock, int fd_to_send) {
    char dummy = 'F';
    struct iovec iov = { .iov_base = &dummy, .iov_len = 1 };
    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } cmsg_buf;
    memset(&cmsg_buf, 0, sizeof(cmsg_buf));

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cmsg_buf.buf;
    msg.msg_controllen = sizeof(cmsg_buf.buf);

    struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
    cmsg->cmsg_level = SOL_SOCKET;
    cmsg->cmsg_type = SCM_RIGHTS;
    cmsg->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cmsg), &fd_to_send, sizeof(int));

    return (sendmsg(sock, &msg, 0) == 1) ? 0 : -1;
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "ERR:%d:invalid arguments\n", EINVAL);
        return 2;
    }

    const char *bsd = argv[1];
    const char *mode = argv[2];
    const char *sock_path = argv[3];

    if (!is_valid_bsd_name(bsd)) {
        fprintf(stderr, "ERR:%d:invalid disk name\n", EINVAL);
        return 2;
    }

    bool read_only = (strcmp(mode, "ro") == 0);
    char block_path[64];
    char raw_path[64];
    snprintf(block_path, sizeof(block_path), "/dev/%s", bsd);
    snprintf(raw_path, sizeof(raw_path), "/dev/r%s", bsd);

    /* Unmount macOS read-only mount so we can open the raw device */
    run_diskutil("unmount", block_path);

    int open_flags = read_only ? O_RDONLY : O_RDWR;
    int fd = open(raw_path, open_flags);
    if (fd < 0 && !read_only && (errno == EROFS || errno == EACCES)) {
        fd = open(raw_path, O_RDONLY);
    }
    if (fd < 0) {
        int err = errno;
        /* Remount so we don't leave the user's disk stranded unmounted */
        run_diskutil("mount", block_path);
        fprintf(stderr, "ERR:%d:%s\n", err, strerror(err));
        return 1;
    }

    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock < 0) {
        int err = errno;
        close(fd);
        run_diskutil("mount", block_path);
        fprintf(stderr, "ERR:%d:%s\n", err, strerror(err));
        return 1;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);

    if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        int err = errno;
        close(sock);
        close(fd);
        run_diskutil("mount", block_path);
        fprintf(stderr, "ERR:%d:connect failed: %s\n", err, strerror(err));
        return 1;
    }

    if (send_fd(sock, fd) != 0) {
        int err = errno;
        close(sock);
        close(fd);
        run_diskutil("mount", block_path);
        fprintf(stderr, "ERR:%d:send_fd failed: %s\n", err, strerror(err));
        return 1;
    }

    close(sock);
    close(fd);
    return 0;
}
