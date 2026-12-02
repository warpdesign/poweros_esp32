# curl's patches

The three patches Ladybird builds its curl 8.23.0 with, as its vcpkg
overlay port has them (`Meta/CMake/vcpkg/overlay-ports/curl/`, Ladybird
bdddc121920; BSD 2-Clause, the Ladybird developers), so that the curl
here is the one Ladybird's RequestServer is written for.
`scripts/build-c-ports.sh` lays them on a copy of curl's sources.

- `wake-all-pending-transfers.patch` - a transfer held back by
  CURLOPT_PIPEWAIT is woken when the connection it waits for is ready or
  gone; it defines `LIBCURL_WAKES_ALL_PENDING_TRANSFERS`, without which
  RequestServer does not use CURLOPT_PIPEWAIT.
- `wait-for-http2-stream-limit.patch` - no more HTTP/2 streams opened
  before the server has said how many it takes, which strict servers
  (www.heise.de) refuse.
- `poll-idle-connection-input.patch` - curl/curl@ef6b17cf12d4 backported:
  an HTTP/1.1 connection with stray input pending is not reused. Dropped
  once curl is past 8.23.0.
