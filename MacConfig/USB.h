#include <fcntl.h>
#include <usbmuxd.h>
#include <sys/socket.h>
#include <unistd.h>
static inline int usb_open(const char *id) {
    usbmuxd_device_info_t device;
    if (usbmuxd_get_device(id,&device,DEVICE_LOOKUP_USBMUX)!=1) return -1;
    int fd=usbmuxd_connect(device.handle,8201);
    if(fd<0) return -2;
    fcntl(fd,F_SETFL,fcntl(fd,F_GETFL,0) & ~O_NONBLOCK);
    struct timeval tv={5,0};
    int one=1;
    setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&tv,sizeof(tv));
    setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&tv,sizeof(tv));
    setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,sizeof(one));
    return fd;
}
