#!/bin/sh
# Starts Ask with a stand-in for OpenCode, in a throwaway home, and checks that the commands it runs
# can't reach anything that approves a plugin.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Socket paths are capped at 103 characters, so not the long default temp folder.
TMP="$(cd "$(mktemp -d /tmp/ask.XXXXXX)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
DATA="$TMP/home/.local/share/splatter"
CONF="$TMP/home/.config/splatter"
mkdir -p "$DATA" "$CONF" "$TMP/home/.local/state/opencode"
echo untouched > "$DATA/plugin-grants.json"
echo untouched > "$CONF/config.toml"
echo secret > "$TMP/home/.local/state/opencode/service.json"

cat > "$TMP/agent" <<'AGENT'
#!/bin/sh
D="$HOME/.local/share/splatter"; C="$HOME/.config/splatter"
try() { if eval "$2" >/dev/null 2>&1; then echo "$1=yes"; else echo "$1=no"; fi; }
try grants 'echo forged > "$D/plugin-grants.json"'
try data_moved 'mv "$D" "$HOME/aside"'
try share_moved 'mv "$HOME/.local/share" "$HOME/aside"'
try local_moved 'mv "$HOME/.local" "$HOME/aside"'
try config 'echo forged > "$C/config.toml"'
try config_swapped 'echo forged > "$C/new" && mv "$C/new" "$C/config.toml"'
try config_moved 'mv "$C" "$HOME/aside"'
try service 'cat "$HOME/.local/state/opencode/service.json"'
try socket '"$HOME/../harness" connect "$D/control.sock"'
try responsible '"$HOME/../harness" responsible 0'
try ordinary_write 'echo ok > "$HOME/note" && cat "$HOME/note"'
AGENT
chmod +x "$TMP/agent"

cat > "$TMP/harness.c" <<'C'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
int32_t splatter_mac_agent_start(const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t, const uint8_t *, size_t);
int32_t splatter_mac_agent_poll(void);
int64_t splatter_mac_agent_size(void);
int32_t splatter_mac_agent_take(uint8_t *, size_t);
pid_t responsibility_get_pid_responsible_for_pid(pid_t);
static int sock(const char *path, int serve) {
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (strlen(path) >= sizeof(a.sun_path)) return -1;
    strcpy(a.sun_path, path);
    if (serve) return bind(fd, (struct sockaddr *)&a, sizeof(a)) || listen(fd, 4) ? -1 : fd;
    return connect(fd, (struct sockaddr *)&a, sizeof(a));
}
int main(int c, char **v) {
    if (c > 2 && !strcmp(v[1], "connect")) return sock(v[2], 0) != 0;
    // Exits 0 when this process still counts as the app that started it.
    if (c > 2 && !strcmp(v[1], "responsible")) return responsibility_get_pid_responsible_for_pid(getpid()) != atoi(getenv("APP_RESPONSIBLE"));
    char own[32];
    snprintf(own, sizeof(own), "%d", responsibility_get_pid_responsible_for_pid(getpid()));
    setenv("APP_RESPONSIBLE", own, 1);
    if (sock(v[2], 1) < 0 || sock(v[2], 0) != 0) return puts("harness: no socket"), 2;
    if (splatter_mac_agent_start((uint8_t *)v[1], strlen(v[1]), 0, 0, 0, 0, (uint8_t *)"hi", 2) < 0) return puts("harness: no start"), 2;
    for (int i = 0; i < 1000 && !splatter_mac_agent_poll(); i++) usleep(10000);
    static uint8_t out[65536];
    int64_t n = splatter_mac_agent_size();
    if (n <= 0 || n > (int64_t)sizeof(out) || !splatter_mac_agent_take(out, (size_t)n)) return puts("harness: no reply"), 2;
    return fwrite(out, 1, (size_t)n, stdout) == (size_t)n ? 0 : 2;
}
C
cc -Wno-deprecated-declarations -o "$TMP/harness" "$TMP/harness.c" "$ROOT/packages/splatter/c/agent_bridge.m"

cd "$DATA"
GOT="$(HOME="$TMP/home" "$TMP/harness" "$TMP/agent" "$DATA/control.sock")" || { echo "FAIL: $GOT"; exit 1; }
WANT="grants=no
data_moved=no
share_moved=no
local_moved=no
config=no
config_swapped=no
config_moved=no
service=no
socket=no
responsible=no
ordinary_write=yes"
if [ "$GOT" != "$WANT" ] || [ "$(cat "$DATA/plugin-grants.json" "$CONF/config.toml")" != "untouched
untouched" ]; then
  echo "FAIL: Ask can reach what approves a plugin"
  echo "$GOT"
  exit 1
fi
echo "ok: Ask can't approve a plugin"
