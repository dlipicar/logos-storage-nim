{.push raises: [].}

import std/[options, net]
import results
import libplum/plum
import libplum/libplum

export plum, libplum, results, options, net

type NatStrategy* = enum
  NatAuto ## Maps a port on the router (UPnP, NAT-PMP or PCP) when not reachable.
  NatNone ## Never asks the router for a port mapping.
