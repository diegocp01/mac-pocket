// The simulator only: libtailscale is built for iPhones, and Tailnet.start() doesn't use it here, but the
// linker wants its functions. Without these the app can't be built for the simulator at all.
#include <TargetConditionals.h>
#if TARGET_OS_SIMULATOR
#include "../Tailscale/tailscale.h"

int tailscale_close(tailscale sd) { return -1; }
int tailscale_status_json(tailscale sd, char **json_out) { return -1; }
int tailscale_loopback(tailscale sd, char *addr_out, size_t addrlen, char *proxy_cred_out, char *local_api_cred_out) { return -1; }
int tailscale_errmsg(tailscale sd, char *buf, size_t buflen) { if (buflen) buf[0] = 0; return 0; }
#endif
