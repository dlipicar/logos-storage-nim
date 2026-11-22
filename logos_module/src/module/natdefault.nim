## storage_module's default external address (plan §3.3; G426): what a node announces
## when `network.nat` is absent, at `extip`, so that it never sends a port-mapping
## request (the owner's F1).
##
## The order (Fable's ruling, 2026-11-22, which planning took), each failure leading
## to the next step. The operator's own `{extip: <address>}` comes before all of them.
## 1. the listen address, when it is not a wildcard;
## 2. the local address toward the first bootstrap address that is an IP literal of
##    the listen address's family;
## 3. with bootstrap nodes, the local address toward `RouteKeyV4` or `RouteKeyV6`, the
##    documentation address of the listen family: the default route's interface;
## 4. the loopback address: 127.0.0.1 at the default listen address.
##
## The local addresses come from `getPrimaryIPAddr`, which connects a UDP socket and
## reads its local address: no packet is sent. No name is ever looked up, so a
## bootstrap address named by DNS is skipped. A failure is an `OSError` (no route), or,
## at step 3, a loopback or unspecified result. An IPv6 link-local result fails at
## steps 2 and 3, since no one can dial it without its scope.
##
## The inner node finds the address again at each start (`InnerNode.start`), so a
## node that started offline announces its interface address after its next start.

{.push raises: [], gcsafe.}

import std/[net, options, strutils]

import pkg/libp2p/multiaddress
import pkg/libp2p/routing_record

const
  RouteKeyV4* = "192.0.2.1"
    ## RFC 5737's TEST-NET-1. A documentation address that names no host: only a key for
    ## the kernel's route choice. Nothing is sent to it. Well-known addresses such as
    ## `getPrimaryIPAddr`'s own default, 8.8.8.8, may be routed apart by a VPN.
  RouteKeyV6* = "2001:db8::1" ## RFC 3849's documentation prefix, for the same use

func isWildcard*(ip: IpAddress): bool =
  ## The unspecified address, 0.0.0.0 or ::.
  case ip.family
  of IpAddressFamily.IPv4:
    ip.address_v4 == default(array[4, uint8])
  of IpAddressFamily.IPv6:
    ip.address_v6 == default(array[16, uint8])

func loopback*(family: IpAddressFamily): IpAddress =
  case family
  of IpAddressFamily.IPv4:
    IpAddress(family: IpAddressFamily.IPv4, address_v4: [127'u8, 0, 0, 1])
  of IpAddressFamily.IPv6:
    var v6: array[16, uint8]
    v6[15] = 1
    IpAddress(family: IpAddressFamily.IPv6, address_v6: v6)

func isLoopback(ip: IpAddress): bool =
  case ip.family
  of IpAddressFamily.IPv4:
    ip.address_v4[0] == 127
  of IpAddressFamily.IPv6:
    ip == loopback(IpAddressFamily.IPv6)

func isLinkLocalV6(ip: IpAddress): bool =
  ## fe80::/10
  ip.family == IpAddressFamily.IPv6 and ip.address_v6[0] == 0xfe and
    (ip.address_v6[1] and 0xc0) == 0x80

proc firstIp(
    bootstrap: seq[SignedPeerRecord], family: IpAddressFamily
): Option[IpAddress] =
  ## The first bootstrap address, in the records' order, that starts with an IP literal
  ## of `family`. Any other address is skipped, never resolved.
  for spr in bootstrap:
    for info in spr.data.addresses:
      let first = info.address[0]
      if first.isErr:
        continue
      let parts = ($first.get()).split('/') # "/ip4/<address>", "/dns4/<name>", ...
      if parts.len != 3 or parts[1] notin ["ip4", "ip6"]:
        continue
      try:
        let ip = parseIpAddress(parts[2])
        if ip.family == family:
          return some(ip)
      except ValueError:
        discard
  none(IpAddress)

proc routeFrom*(dest: IpAddress): Option[IpAddress] =
  ## `getPrimaryIPAddr`: the local address of a UDP socket connected to `dest`, that is
  ## the interface the route to `dest` takes. Connecting a UDP socket sends no packet.
  ## None when there is no route (`OSError`).
  try:
    some(getPrimaryIPAddr(dest))
  except CatchableError:
    none(IpAddress)

proc routeKey*(family: IpAddressFamily): IpAddress =
  ## `RouteKeyV4` or `RouteKeyV6`, parsed.
  try:
    parseIpAddress(
      case family
      of IpAddressFamily.IPv4: RouteKeyV4
      of IpAddressFamily.IPv6: RouteKeyV6
    )
  except ValueError:
    raiseAssert "a documentation address parses"

proc defaultExtIp*(listenIp: IpAddress, bootstrap: seq[SignedPeerRecord]): IpAddress =
  ## The order above, for one start.
  if not listenIp.isWildcard:
    return listenIp
  let family = listenIp.family
  if bootstrap.len == 0:
    return loopback(family)

  let toward = bootstrap.firstIp(family)
  if toward.isSome:
    let local = routeFrom(toward.get)
    if local.isSome and not local.get.isWildcard and not local.get.isLinkLocalV6:
      return local.get

  let local = routeFrom(routeKey(family))
  if local.isSome and not local.get.isWildcard and not local.get.isLoopback and
      not local.get.isLinkLocalV6:
    return local.get

  loopback(family)
