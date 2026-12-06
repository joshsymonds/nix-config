/*
 * LD_PRELOAD filter for getifaddrs(): hide network interfaces from programs that pick their
 * advertised address from every interface on the host.
 *
 * Spotify Soloist (Music Assistant's Spotify Connect engine) has no setting for which interface
 * it advertises on. On ultraviolet it advertised the podman bridge's 10.88.0.1, which no phone
 * can reach. With GETIFADDRS_ALLOW set to a comma-separated list of interface names ("lo,en*";
 * a trailing '*' matches a prefix), entries for other interfaces keep their place in the list but
 * lose their address, and their flags are cleared. Consumers skip address-less entries. The list
 * itself is untouched, so glibc's freeifaddrs(), a single free() of the head, still works.
 * Without GETIFADDRS_ALLOW the result is passed through unchanged.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

static int allowed(const char *name, const char *list) {
  const char *p = list;
  while (*p) {
    const char *end = strchr(p, ',');
    size_t len = end ? (size_t)(end - p) : strlen(p);
    if (len > 0 && p[len - 1] == '*') {
      if (strncmp(name, p, len - 1) == 0) return 1;
    } else if (strlen(name) == len && strncmp(name, p, len) == 0) {
      return 1;
    }
    if (!end) break;
    p = end + 1;
  }
  return 0;
}

int getifaddrs(struct ifaddrs **ifap) {
  static int (*real_getifaddrs)(struct ifaddrs **);
  if (!real_getifaddrs) real_getifaddrs = (int (*)(struct ifaddrs **))dlsym(RTLD_NEXT, "getifaddrs");
  if (!real_getifaddrs) return -1;

  int rc = real_getifaddrs(ifap);
  const char *allow = getenv("GETIFADDRS_ALLOW");
  if (rc != 0 || !allow || !*allow) return rc;

  for (struct ifaddrs *ifa = *ifap; ifa; ifa = ifa->ifa_next) {
    if (ifa->ifa_name && !allowed(ifa->ifa_name, allow)) {
      ifa->ifa_addr = NULL;
      ifa->ifa_netmask = NULL;
      ifa->ifa_ifu.ifu_dstaddr = NULL;
      ifa->ifa_flags &= ~(unsigned int)(IFF_UP | IFF_RUNNING);
    }
  }
  return rc;
}
