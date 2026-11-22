## storage_module's configuration (plan §3.3, §7.1): every `StorageConf` field is either
## taken from the configuration or excluded; an empty configuration gives storage's own
## defaults except `network.nat`, which is `none` (the owner's F1); no REST server is
## built; N1's refusal and the others are in the module's words; the schema takes no
## NAT mode but `none`, `auto` and `{extip}`.
##
## By reading only: nothing is started, so no run can send to the LAN's router.

import std/[json, options, os, strutils]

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

import logos_sdk/cbor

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

proc newSpr(port: int): string =
  ## A signed peer record at a loopback address, as text.
  let
    key = PrivateKey.random(Rng.instance().libp2pRng).tryGet()
    peerId = PeerId.init(key).tryGet()
    address = MultiAddress.init("/ip4/127.0.0.1/tcp/" & $port).tryGet()
    record = SignedPeerRecord.init(key, PeerRecord.init(peerId, @[address])).tryGet()
  SprPrefix & Base64Url.encode(record.encode())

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
    check names.len == 44
    check MappedFields.len + ExcludedFields.len == names.len
    for name in names:
      checkpoint name
      check (name in MappedFields) != (name in ExcludedFields)
    for name in MappedFields:
      check name in names
    for name in ExcludedFields:
      check name in names

  test "an empty configuration gives storage's defaults, but nat none":
    let
      seed = newSpr(4100)
      dir = stateDir("defaults")
      ours = settings(withBootstrap(seed), "defaults").tryGet()
      storageNone = StorageConf.load(
        cmdLine = @["--data-dir=" & dir, "--bootstrap-node=" & seed, "--nat=none"],
        quitOnFailure = false,
      )
      storageDefault = StorageConf.load(
        cmdLine = @["--data-dir=" & dir, "--bootstrap-node=" & seed],
        quitOnFailure = false,
      )
    check differences(ours.conf, storageNone).len == 0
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

  test "nat none by default, no REST server, the module's state directory":
    let ours = settings(withBootstrap(newSpr(4101)), "none").tryGet()
    check not ours.conf.nat.hasExtIp
    check ours.conf.nat.nat == NatStrategy.NatNone
    check ours.conf.apiBindAddress.isNone
    check not ours.conf.metricsEnabled
    check ours.conf.configFile.isNone
    check ours.conf.logFile.isNone
    check string(ours.conf.dataDir) == stateDir("none")
    check ours.conf.netPrivKeyFile == "key"
    check ours.conf.mixPool == ""

  test "N1: none and auto without a bootstrap node are refused in the module's words":
    check refusal(StorageConfiguration()) ==
      "network.nat \"none\" (the default) needs at least one network.bootstrap node; " &
      "a node without bootstrap nodes sets network.nat to {extip: <its external address>}"
    let auto = StorageConfiguration(
      network: Opt.some(
        StorageConfigNetwork(
          nat: Opt.some(
            StorageConfigNetworkNatChoice(kind: StorageConfigNetworkNatChoiceKind.Auto)
          )
        )
      )
    )
    check refusal(auto).startsWith("network.nat \"auto\" needs at least one")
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

  test "the schema takes none, auto and extip, and refuses upnp":
    let schema = loadSchema(ConfigurationCddl, NoDocuments, NoDocuments)
    proc withNat(nat: CborValue): CborValue =
      cborMap((cbor"network", cborMap((cbor"nat", nat))))

    check schema.check(Root, withNat(cbor"upnp")).isErr
    check schema.check(Root, withNat(cbor"pcp")).isErr
    check schema.check(Root, withNat(cbor"extip:127.0.0.1")).isErr
    for (value, kind) in [
      (cbor"none", StorageConfigNetworkNatChoiceKind.None),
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
                arm_storage_Config_extip: StorageConfigExtip(extip: "127.0.0.1"),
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
    check c.bootstrapNodes.len == 2
    check c.maxPeers == 50
    check c.agentString == "test agent"
    check c.autonatServer and c.isRelayServer
    check c.natScheduleInterval == 1.minutes
    check c.natNumPeersToAsk == 5
    check c.natMaxQueueSize == 4
    check c.natMinConfidence == 0.75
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

    # Storage's 0.6 is the same float.
    check empty.conf.natMinConfidence == 0.6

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
