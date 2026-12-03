## storage_module's configuration (plan §3.3, §7.1): every `StorageConf` field is either
## taken from the configuration or excluded; an empty configuration gives storage's own
## defaults except `network.nat`, which is `extip` at a default address (the owner's
## F1), found in its order; no REST server is built; N1's refusal and the others are in
## the module's words; the schema takes no NAT mode but `auto` and `{extip}`.
##
## By reading only: nothing is started, so no run can send to the LAN's router. The
## default address connects UDP sockets, which sends no packet.

import std/[json, net, options, os, sequtils, strutils]

import pkg/unittest2
import pkg/chronos
import pkg/confutils
import pkg/libp2p/crypto/crypto
import pkg/libp2p/multiaddress
import pkg/libp2p/peerid
import pkg/libp2p/routing_record
import pkg/libp2p/signed_envelope
import pkg/questionable/results
import pkg/stew/base64

import logos_sdk_common/cbor

import pkg/storage/rng
import pkg/storage/utils/natutils
import pkg/storage/utils/spr

import ../src/module/config
import ../generated/storage_module_configuration_types

const
  ConfigurationCddl = staticRead("../storage_module_configuration.cddl")
  NoDocuments: array[0, string] = []
  Root = "storage.configuration" ## the kit's `configurationRoot`
  # A relay of storage's own mix identity test (tests/storage/utils/testmixidentity.nim).
  Relay = StorageConfigMixRelay(
    peer_id: "16Uiu2HAmNNzXL3wnW64pPFJDwrSJnNaX4CNLeWPbzdPcVJhRTGwP",
    multiaddr: "/ip4/127.0.0.1/tcp/4242",
    mix_public_key: "8a6571e8665fb1c894215f97d6a244591b655b1f5fd5ff7f928ef8b74aa66c5f",
    libp2p_public_key:
      "03907bc5a41bec7c5ba11f8dfe6c7f779328d2d5bb48c9a978a11e09f3fbf61b3e",
  )

proc newSprAt(addresses: seq[string]): string =
  ## A signed peer record at these addresses, as text.
  let
    key = PrivateKey.random(Rng.instance().libp2pRng).tryGet()
    peerId = PeerId.init(key).tryGet()
    record = SignedPeerRecord
      .init(
        key, PeerRecord.init(peerId, addresses.mapIt(MultiAddress.init(it).tryGet()))
      )
      .tryGet()
  SprPrefix & Base64Url.encode(record.encode())

proc newSpr(port: int): string =
  ## A signed peer record at a loopback address, as text.
  newSprAt(@["/ip4/127.0.0.1/tcp/" & $port])

proc records(texts: seq[string]): seq[SignedPeerRecord] =
  texts.mapIt(SignedPeerRecord.parse(it).tryGet())

proc routeOrLoopback(): IpAddress =
  ## What the default address falls back to with no usable bootstrap address: the
  ## interface toward the documentation address, or 127.0.0.1 on a machine with no
  ## default route.
  let local = routeFrom(routeKey(IpAddressFamily.IPv4))
  if local.isSome and not local.get.isWildcard and local.get.address_v4[0] != 127:
    local.get
  else:
    parseIpAddress("127.0.0.1")

proc stateDir(name: string): string =
  getTempDir() / "n4-config" / name

proc withBootstrap(seed: string): StorageConfiguration =
  StorageConfiguration(
    network: Opt.some(StorageConfigNetwork(bootstrap: Opt.some(@[seed])))
  )

proc same[T](a, b: T): bool =
  when T is NatConfig:
    a.hasExtIp == b.hasExtIp and (
      if a.hasExtIp: a.extIp == b.extIp else: a.nat == b.nat
    )
  elif T is seq[SignedPeerRecord]:
    if a.len != b.len:
      return false
    for i in 0 ..< a.len:
      if a[i].data != b[i].data:
        return false
    true
  elif T is Option[InputFile]:
    a.isNone == b.isNone and (a.isNone or string(a.get) == string(b.get))
  elif T is OutDir:
    string(a) == string(b)
  elif T is NBytes:
    int(a) == int(b)
  elif T is ThreadCount:
    int(a) == int(b)
  else:
    a == b

proc differences(a, b: StorageConf): seq[string] =
  for name, x, y in fieldPairs(a, b):
    if not same(x, y):
      result.add name

proc settings(config: StorageConfiguration, name = "case"): ?!ModuleSettings =
  ModuleSettings.fromConfiguration(config, stateDir(name))

proc refusal(config: StorageConfiguration): string =
  let r = settings(config)
  check r.isErr
  if r.isErr: r.error.msg else: ""

suite "storage_module configuration":
  test "every StorageConf field is taken or excluded, once":
    var names: seq[string]
    for name, _ in fieldPairs(default(StorageConf)):
      names.add name
    check names.len == 43
    check MappedFields.len + ExcludedFields.len == names.len
    for name in names:
      checkpoint name
      check (name in MappedFields) != (name in ExcludedFields)
    for name in MappedFields:
      check name in names
    for name in ExcludedFields:
      check name in names

  test "an empty configuration gives storage's defaults, but nat extip":
    let
      seed = newSpr(4100)
      dir = stateDir("defaults")
      ours = settings(withBootstrap(seed), "defaults").tryGet()
      # The seed is on loopback, so the default address is the loopback interface's.
      storageExtip = StorageConf.load(
        cmdLine =
          @["--data-dir=" & dir, "--bootstrap-node=" & seed, "--nat=extip:127.0.0.1"],
        quitOnFailure = false,
      )
      storageDefault = StorageConf.load(
        cmdLine = @["--data-dir=" & dir, "--bootstrap-node=" & seed],
        quitOnFailure = false,
      )
    check ours.conf.nat.hasExtIp
    check differences(ours.conf, storageExtip).len == 0
    check differences(ours.conf, storageDefault) == @["nat"]
    check storageDefault.nat.nat == NatStrategy.NatAuto

    check ours.logLevel == "info"
    check ours.logFormat == LogSinkFormat.Text
    check ours.fetch ==
      FetchSettings(
        private: false,
        lookupTimeout: 60.seconds,
        privateLookupTimeout: 120.seconds,
        readTimeout: 60.seconds,
        downloadIdle: 30.seconds,
        offlineAfter: 30.seconds,
        networkPhaseTimeout: 120.seconds,
      )
    check ours.importRoots.len == 0
    check ours.exportRoots.len == 0

  test "the default address, in its order":
    let
      wildcard = parseIpAddress("0.0.0.0")
      loopbackSeed = newSpr(4108)
    # 1. A listen address that is not a wildcard, before any bootstrap node.
    check defaultExtIp(parseIpAddress("10.1.2.3"), records(@[loopbackSeed])) ==
      parseIpAddress("10.1.2.3")
    # 2. The interface toward the first IP address of the listen address's family:
    # the IPv6 one and the DNS one are skipped, and the name is never looked up.
    let mixed = newSprAt(
      @["/dns4/seed.invalid/tcp/4109", "/ip6/::1/tcp/4109", "/ip4/127.0.0.1/tcp/4109"]
    )
    check defaultExtIp(wildcard, records(@[mixed])) == parseIpAddress("127.0.0.1")
    check defaultExtIp(parseIpAddress("::"), records(@[mixed])) == parseIpAddress("::1")
    # 3. Bootstrap nodes without an IP address: the default route's interface, found
    # toward a documentation address.
    let dnsOnly = newSprAt(@["/dns4/seed.invalid/tcp/4110"])
    check defaultExtIp(wildcard, records(@[dnsOnly])) == routeOrLoopback()
    check $routeKey(IpAddressFamily.IPv4) == RouteKeyV4
    check $routeKey(IpAddressFamily.IPv6) == RouteKeyV6
    # Fable's check: the documentation address takes the same route as
    # `getPrimaryIPAddr`'s own default, 8.8.8.8. Neither sends a packet. A machine
    # with no default route (an offline sandbox) has neither.
    let
      viaKey = routeFrom(routeKey(IpAddressFamily.IPv4))
      viaDefault = routeFrom(parseIpAddress("8.8.8.8"))
    echo "  default route's interface: toward ",
      RouteKeyV4, " ", $viaKey, ", toward 8.8.8.8 ", $viaDefault
    check viaKey.isSome == viaDefault.isSome
    if viaKey.isSome and viaDefault.isSome:
      check viaKey.get == viaDefault.get
    # 4. No bootstrap node: loopback.
    check defaultExtIp(wildcard, @[]) == parseIpAddress("127.0.0.1")

    # Through the configuration: absent `nat` is extip at that address.
    let viaListen = settings(
        StorageConfiguration(
          network: Opt.some(
            StorageConfigNetwork(
              listen_ip: Opt.some("127.0.0.1"), bootstrap: Opt.some(@[dnsOnly])
            )
          )
        )
      )
      .tryGet()
    check viaListen.conf.nat.hasExtIp
    check $viaListen.conf.nat.extIp == "127.0.0.1"

  test "no REST server, the module's state directory":
    let ours = settings(withBootstrap(newSpr(4101)), "plain").tryGet()
    check ours.conf.apiBindAddress.isNone
    check not ours.conf.metricsEnabled
    check ours.conf.configFile.isNone
    check ours.conf.logFile.isNone
    check string(ours.conf.dataDir) == stateDir("plain")
    check ours.conf.netPrivKeyFile == "key"
    check ours.conf.mixPool == ""
    check not ours.conf.dhtProxyServer

  test "N1: auto without a bootstrap node is refused in the module's words":
    # The default needs none: with no bootstrap node it is extip at loopback.
    let empty = settings(StorageConfiguration()).tryGet()
    check empty.conf.nat.hasExtIp
    check $empty.conf.nat.extIp == "127.0.0.1"
    let auto = StorageConfiguration(
      network: Opt.some(
        StorageConfigNetwork(
          nat: Opt.some(
            StorageConfigNetworkNatChoice(kind: StorageConfigNetworkNatChoiceKind.Auto)
          )
        )
      )
    )
    check refusal(auto) ==
      "network.nat \"auto\" needs at least one network.bootstrap node; a node " &
      "without bootstrap nodes leaves network.nat unset or sets it to " &
      "{extip: <its external address>}"
    let extip = StorageConfiguration(
      network: Opt.some(
        StorageConfigNetwork(
          nat: Opt.some(
            StorageConfigNetworkNatChoice(
              kind: StorageConfigNetworkNatChoiceKind.storage_Config_extip,
              arm_storage_Config_extip: StorageConfigExtip(extip: "127.0.0.1"),
            )
          )
        )
      )
    )
    let alone = settings(extip).tryGet()
    check alone.conf.nat.hasExtIp
    check $alone.conf.nat.extIp == "127.0.0.1"

  test "the schema takes auto and extip, and refuses none and upnp":
    let schema = loadSchema(ConfigurationCddl, NoDocuments, NoDocuments)
    proc withNat(nat: CborValue): CborValue =
      cborMap((cbor"network", cborMap((cbor"nat", nat))))

    check schema.check(Root, withNat(cbor"none")).isErr
    check schema.check(Root, withNat(cbor"upnp")).isErr
    check schema.check(Root, withNat(cbor"pcp")).isErr
    check schema.check(Root, withNat(cbor"extip:127.0.0.1")).isErr
    for (value, kind) in [
      (cbor"auto", StorageConfigNetworkNatChoiceKind.Auto),
      (
        cborMap((cbor"extip", cbor"127.0.0.1")),
        StorageConfigNetworkNatChoiceKind.storage_Config_extip,
      ),
    ]:
      let v = withNat(value)
      check schema.check(Root, v).isOk
      let typed = fromChecked(StorageConfiguration, v)
      check typed.network.get().nat.get().kind == kind
    # An unknown field is refused too: the map is closed.
    check schema.check(Root, cborMap((cbor"api_port", cbor(8080'u64)))).isErr

  test "every field reaches StorageConf":
    let
      seeds = @[newSpr(4102), newSpr(4103)]
      proxy = newSpr(4104)
      full = StorageConfiguration(
        log: Opt.some(
          StorageConfigLog(
            level:
              Opt.some(StorageConfigLogLevel(kind: StorageConfigLogLevelKind.Debug)),
            topics: Opt.some(
              @[
                StorageConfigLogTopic(
                  topic: "libp2p",
                  level: StorageConfigLogLevel(kind: StorageConfigLogLevelKind.Warn),
                )
              ]
            ),
            format: Opt.some(
              StorageConfigLogFormatChoice(kind: StorageConfigLogFormatChoiceKind.Json)
            ),
          )
        ),
        network: Opt.some(
          StorageConfigNetwork(
            listen_ip: Opt.some("127.0.0.1"),
            listen_port: Opt.some(4321'u16),
            nat: Opt.some(
              StorageConfigNetworkNatChoice(
                kind: StorageConfigNetworkNatChoiceKind.storage_Config_extip,
                # Not the default address, which is 127.0.0.1 here.
                arm_storage_Config_extip: StorageConfigExtip(extip: "10.0.0.7"),
              )
            ),
            bootstrap: Opt.some(seeds),
            max_peers: Opt.some(50'u32),
            agent: Opt.some("test agent"),
            autonat_server: Opt.some(true),
            relay_server: Opt.some(true),
            nat_tuning: Opt.some(
              StorageConfigNatTuning(
                schedule_interval_ms: Opt.some(60_000'u64),
                num_peers_to_ask: Opt.some(5'u32),
                max_queue_size: Opt.some(4'u32),
                min_confidence_permille: Opt.some(750'u16),
                observed_addr_min_replies: Opt.some(2'u32),
                max_relays: Opt.some(3'u32),
                port_mapping_discover_timeout_ms: Opt.some(600'u32),
                port_mapping_timeout_ms: Opt.some(700'u32),
                port_mapping_recheck_period_ms: Opt.some(100_000'u32),
              )
            ),
          )
        ),
        discovery: Opt.some(
          StorageConfigDiscovery(
            table_ip_limit: Opt.some(4'u32), bucket_ip_limit: Opt.some(1'u32)
          )
        ),
        mix: Opt.some(
          StorageConfigMix(
            enabled: Opt.some(true),
            pool: Opt.some(@[Relay]),
            dht_proxies: Opt.some(@[proxy]),
            dht_proxy_max_in_flight: Opt.some(8'u32),
          )
        ),
        node: Opt.some(StorageConfigNode(threads: Opt.some(2'u16))),
        store: Opt.some(
          StorageConfigStore(
            kind: Opt.some(
              StorageConfigStoreKindChoice(
                kind: StorageConfigStoreKindChoiceKind.Sqlite
              )
            ),
            quota_bytes: Opt.some(1'u64 shl 30),
            block_ttl_ms: Opt.some(3_600_000'u64),
            maintenance_interval_ms: Opt.some(60_000'u64),
            maintenance_blocks: Opt.some(10'u32),
            block_retries: Opt.some(5'u32),
            advertise_content: Opt.some(false),
          )
        ),
        fetch: Opt.some(
          StorageConfigFetch(
            private: Opt.some(true),
            lookup_timeout_ms: Opt.some(1_000'u32),
            private_lookup_timeout_ms: Opt.some(2_000'u32),
            read_timeout_ms: Opt.some(3_000'u32),
            download_idle_ms: Opt.some(4_000'u32),
            offline_after_ms: Opt.some(5_000'u32),
            network_phase_timeout_ms: Opt.some(6_000'u32),
          )
        ),
        files: Opt.some(
          StorageConfigFiles(
            import_roots: Opt.some(@["/in"]), export_roots: Opt.some(@["/out"])
          )
        ),
      )
      empty = settings(withBootstrap(newSpr(4105)), "full").tryGet()
      ours = settings(full, "full").tryGet()

    # Every taken field moved from its default, and no excluded one did.
    let moved = differences(ours.conf, empty.conf)
    for name in MappedFields:
      checkpoint name
      check name in moved
    for name in ExcludedFields:
      checkpoint name
      check name notin moved

    let c = ours.conf
    check ours.logLevel == "debug;warn:libp2p"
    check c.logLevel == "debug;warn:libp2p"
    check ours.logFormat == LogSinkFormat.Json
    check c.logFormat == LogKind.Json
    check $c.listenIp == "127.0.0.1"
    check c.listenPort == Port(4321)
    check c.nat.hasExtIp and $c.nat.extIp == "10.0.0.7"
    check not ours.natDefault and empty.natDefault
    check c.bootstrapNodes.len == 2
    check c.maxPeers == 50
    check c.agentString == "test agent"
    check c.autonatServer and c.isRelayServer
    check c.natScheduleInterval == 1.minutes
    check c.natNumPeersToAsk == 5
    check c.natObservedAddrMinCount == 2
    check c.natMaxRelays == 3
    check c.natPortMappingDiscoverTimeout == 600
    check c.natPortMappingTimeout == 700
    check c.natPortMappingRecheckPeriod == 100_000
    check c.discoveryTableIpLimit == 4'u
    check c.discoveryBucketIpLimit == 1'u
    check c.mixEnabled
    check c.dhtMixProxies.len == 1
    check c.dhtProxyMaxInFlight == some(8)
    check int(c.numThreads) == 2
    check c.repoKind == repoSQLite
    check int(c.storageQuota) == 1 shl 30
    check c.blockTtl == 1.hours
    check c.blockMaintenanceInterval == 1.minutes
    check c.blockMaintenanceNumberOfBlocks == 10
    check c.blockRetries == 5
    check not c.advertiseContent

    let pool = parseJson(c.mixPoolJson)
    check pool["version"].getInt() == 1
    check pool["relays"].len == 1
    check pool["relays"][0]["peerId"].getStr() == Relay.peer_id
    check pool["relays"][0]["mixPubKey"].getStr() == Relay.mix_public_key

    check ours.fetch ==
      FetchSettings(
        private: true,
        lookupTimeout: 1.seconds,
        privateLookupTimeout: 2.seconds,
        readTimeout: 3.seconds,
        downloadIdle: 4.seconds,
        offlineAfter: 5.seconds,
        networkPhaseTimeout: 6.seconds,
      )
    check ours.importRoots == @["/in"]
    check ours.exportRoots == @["/out"]

  test "refusals name the configuration's field":
    let seed = newSpr(4106)
    proc network(n: StorageConfigNetwork): StorageConfiguration =
      var n = n
      if n.bootstrap.isNone:
        n.bootstrap = Opt.some(@[seed])
      StorageConfiguration(network: Opt.some(n))

    check refusal(network(StorageConfigNetwork(autonat_server: Opt.some(true)))) ==
      "network.autonat_server needs network.nat {extip: <address>}"
    check refusal(network(StorageConfigNetwork(relay_server: Opt.some(true)))) ==
      "network.relay_server needs network.nat {extip: <address>}"
    check refusal(
      network(
        StorageConfigNetwork(
          nat_tuning: Opt.some(
            StorageConfigNatTuning(min_confidence_permille: Opt.some(1001'u16))
          )
        )
      )
    ) == "network.nat_tuning.min_confidence_permille is at most 1000: 1001"
    # v0.6.0 removed the setting, and with it the refusal of 0 (README, "What storage
    # v0.6.0 changed under the frozen schema").
    check settings(
      network(
        StorageConfigNetwork(
          nat_tuning: Opt.some(StorageConfigNatTuning(max_queue_size: Opt.some(0'u32)))
        )
      )
    ).isOk
    check refusal(
      network(StorageConfigNetwork(bootstrap: Opt.some(@[seed, "spr:not-one"])))
    )
      .startsWith("network.bootstrap[1] is not a signed peer record: ")
    check refusal(network(StorageConfigNetwork(listen_ip: Opt.some("localhost")))) ==
      "network.listen_ip is not an IP address: localhost"
    check refusal(
      network(
        StorageConfigNetwork(
          nat: Opt.some(
            StorageConfigNetworkNatChoice(
              kind: StorageConfigNetworkNatChoiceKind.storage_Config_extip,
              arm_storage_Config_extip: StorageConfigExtip(extip: "example.com"),
            )
          )
        )
      )
    ) == "network.nat.extip is not an IP address: example.com"

    var config = withBootstrap(seed)
    config.fetch = Opt.some(StorageConfigFetch(private: Opt.some(true)))
    check refusal(config) == "fetch.private needs mix.enabled"

    config = withBootstrap(seed)
    config.store = Opt.some(StorageConfigStore(block_ttl_ms: Opt.some(high(uint64))))
    check refusal(config).startsWith("store.block_ttl_ms is too large: ")

    config = withBootstrap(seed)
    var badRelay = Relay
    badRelay.mix_public_key = "zz"
    config.mix = Opt.some(StorageConfigMix(pool: Opt.some(@[badRelay])))
    check refusal(config).startsWith("mix.pool: ")

    config = withBootstrap(seed)
    config.mix = Opt.some(StorageConfigMix(dht_proxies: Opt.some(@["spr:x"])))
    check refusal(config).startsWith("mix.dht_proxies[0] is not a signed peer record: ")

  test "the log level text is storage's --log-level form":
    let seed = newSpr(4107)
    var config = withBootstrap(seed)
    config.log = Opt.some(
      StorageConfigLog(
        level: Opt.some(StorageConfigLogLevel(kind: StorageConfigLogLevelKind.Notice)),
        topics: Opt.some(
          @[
            StorageConfigLogTopic(
              topic: "discv5",
              level: StorageConfigLogLevel(kind: StorageConfigLogLevelKind.Trace),
            ),
            StorageConfigLogTopic(
              topic: "libp2p",
              level: StorageConfigLogLevel(kind: StorageConfigLogLevelKind.Fatal),
            ),
          ]
        ),
      )
    )
    let level = settings(config).tryGet().logLevel
    check level == "notice;trace:discv5;fatal:libp2p"
    check setLogLevel(level).isOk
    check setLogLevel("info").isOk
