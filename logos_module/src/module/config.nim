## storage_module's configuration (plan §3.3; G426, D21, G147; N1): the typed
## `storage.configuration` that lcn-gen decodes, turned into storage's `StorageConf` by
## assigning every field, never through `StorageConf.load`, and into the module's own
## settings (`fetch`, `files`, the log sink).
##
## Every configuration field is optional, and an absent one takes the default named
## below: the schema subset has no default control (INTERFACE §1.7). The defaults are
## storage's own at the pinned commit, and `test_module_config` checks them against
## `StorageConf.load`'s, with one stated difference: `network.nat` is `extip` at a
## default address (`natdefault.nim`), so no port mapping (the owner's F1), where
## storage's default is `auto`. The address in `conf` is the one found when the
## configuration is read; the inner node finds it again at each start (`natDefault`).
##
## The `StorageConf` fields the module does not take (`ExcludedFields`, plan §3.3's
## table) are set here: no configuration file, the module's state directory as the data
## directory (D21), no log file, no metrics server, no REST API (`apiBindAddress` none,
## so `StorageServer.new` builds no REST server), the key at `<state>/key`, no mix pool
## file.

{.push raises: [], gcsafe.}

import std/[json, net, options, strutils]

import pkg/chronos
import pkg/libp2p/routing_record
import pkg/questionable/results

import pkg/storage/conf
import pkg/storage/utils/natutils
import pkg/storage/utils/spr
from pkg/storage/utils/mixidentity import loadRelayPubInfoTableFromJson

import ../../generated/storage_module_configuration_types
import ./logsink
import ./natdefault

export conf, logsink, natdefault

const
  DefaultLogLevel* = "info"
  DefaultLogFormat* = LogSinkFormat.Text
  DefaultListenIp* = "0.0.0.0"
  DefaultListenPort* = 0'u16
  DefaultMaxPeers* = 160'u32
  DefaultAgent* = "Logos Storage"
  DefaultAutonatServer* = false
  DefaultRelayServer* = false
  DefaultNatNumPeersToAsk* = 3'u32
  DefaultNatMaxQueueSize* = 3'u32
    ## Deprecated: storage v0.6.0 removed `natMaxQueueSize`; kept for frozen schema (G480).
  DefaultNatMinConfidencePermille* = 600'u16
    ## Deprecated: storage v0.6.0 removed `natMinConfidence`; kept for frozen schema (G480).
  DefaultNatObservedAddrMinReplies* = 1'u32
  DefaultNatMaxRelays* = 2'u32
  DefaultPortMappingDiscoverTimeoutMs* = 500'u32
  DefaultPortMappingTimeoutMs* = 500'u32
  DefaultPortMappingRecheckPeriodMs* = 300_000'u32
  DefaultTableIpLimit* = 10'u32
  DefaultBucketIpLimit* = 2'u32
  DefaultMixEnabled* = false
  DefaultThreads* = 0'u16 ## min(cores, 16)
  DefaultRepoKind* = repoFS
  DefaultAdvertiseContent* = true
    ## Storage's `DefaultQuotaBytes`, `DefaultBlockTtl`, `DefaultBlockInterval`,
    ## `DefaultNumBlocksPerInterval`, `DefaultBlockRetries` and
    ## `DefaultNatScheduleInterval` are used as they are.

  DefaultFetchPrivate* = false
  DefaultLookupTimeout* = 60.seconds
  DefaultPrivateLookupTimeout* = 120.seconds
  DefaultReadTimeout* = 60.seconds
  DefaultDownloadIdle* = 30.seconds
  DefaultOfflineAfter* = 30.seconds
  DefaultNetworkPhaseTimeout* = 120.seconds

  KeyFile* = "key" ## under the data directory, so `<state>/key`

  MappedFields* = [
    "logLevel", "logFormat", "listenIp", "listenPort", "nat", "bootstrapNodes",
    "dhtMixProxies", "mixEnabled", "mixPoolJson", "dhtProxyMaxInFlight", "maxPeers",
    "numThreads", "agentString", "repoKind", "storageQuota", "blockTtl",
    "blockMaintenanceInterval", "blockMaintenanceNumberOfBlocks", "blockRetries",
    "advertiseContent", "discoveryTableIpLimit", "discoveryBucketIpLimit",
    "natScheduleInterval", "natNumPeersToAsk", "natObservedAddrMinCount",
    "natMaxRelays", "natPortMappingDiscoverTimeout", "natPortMappingTimeout",
    "natPortMappingRecheckPeriod", "autonatServer", "isRelayServer",
  ] ## `StorageConf` fields taken from the configuration (plan §3.3's table)

  ExcludedFields* = [
    "configFile", "dataDir", "logFile", "metricsEnabled", "metricsAddress",
    "metricsPort", "apiBindAddress", "apiPort", "apiCorsAllowedOrigin",
    "netPrivKeyFile", "mixPool", "dhtProxyServer",
  ] ## `StorageConf` fields that do not cross the boundary (plan §3.3's table)

type
  FetchSettings* = object ## `fetch` (plan §3.4, §3.5)
    private*: bool
    lookupTimeout*, privateLookupTimeout*, readTimeout*, downloadIdle*: Duration
    offlineAfter*, networkPhaseTimeout*: Duration

  ModuleSettings* = object
    conf*: StorageConf
    natDefault*: bool
      ## `network.nat` was absent: `conf.nat` is `extip` at the default address, which
      ## the inner node finds again at each start (`natdefault.nim`)
    logLevel*: string
      ## storage's `--log-level` form: a level, then `;level:topic` directives
      ## (chronicles' `parseTopicDirectives` reads the level first)
    logFormat*: LogSinkFormat
    fetch*: FetchSettings
    importRoots*, exportRoots*: seq[string] ## `files` (plan §3.7)

func msOr(v: Opt[uint32], default: Duration): Duration =
  if v.isSome:
    int64(v.get()).milliseconds
  else:
    default

func msOr(v: Opt[uint64], default: Duration, field: string): ?!Duration =
  if v.isNone:
    return success default
  if v.get() > uint64(high(int64) div 1_000_000):
    # chronos keeps nanoseconds in an int64
    return failure(field & " is too large: " & $v.get())
  success int64(v.get()).milliseconds

func levelText(level: StorageConfigLogLevel): string =
  ($level.kind).toLowerAscii()

proc parseSprs(texts: seq[string], field: string): ?!seq[SignedPeerRecord] =
  var records: seq[SignedPeerRecord]
  for i, text in texts:
    let record = SignedPeerRecord.parse(text).valueOr:
      return failure(field & "[" & $i & "] is not a signed peer record: " & error.msg)
    records.add record
  success records

proc parseIp(text, field: string): ?!IpAddress =
  try:
    success parseIpAddress(text)
  except ValueError:
    failure(field & " is not an IP address: " & text)

proc mixPoolJson(relays: seq[StorageConfigMixRelay]): string =
  ## G147: the typed pool in the inline JSON form `loadRelayPubInfoTableFromJson` reads.
  if relays.len == 0:
    return ""
  # No `%*`: storage's conf exports serde's, which clashes with std/json's.
  var entries = newJArray()
  for relay in relays:
    let entry = newJObject()
    entry["peerId"] = newJString(relay.peer_id)
    entry["multiAddr"] = newJString(relay.multiaddr)
    entry["mixPubKey"] = newJString(relay.mix_public_key)
    entry["libp2pPubKey"] = newJString(relay.libp2p_public_key)
    entries.add entry
  let pool = newJObject()
  pool["version"] = newJInt(1)
  pool["relays"] = entries
  $pool

proc fromConfiguration*(
    T: type ModuleSettings, config: StorageConfiguration, stateDir: string
): ?!ModuleSettings =
  ## The module's settings for one instance, or why the configuration is refused, in
  ## the module's own words. `stateDir` is the instance's state directory (D21).
  let
    log = config.log.get(StorageConfigLog())
    network = config.network.get(StorageConfigNetwork())
    tuning = network.nat_tuning.get(StorageConfigNatTuning())
    discovery = config.discovery.get(StorageConfigDiscovery())
    mix = config.mix.get(StorageConfigMix())
    node = config.node.get(StorageConfigNode())
    store = config.store.get(StorageConfigStore())
    fetch = config.fetch.get(StorageConfigFetch())
    files = config.files.get(StorageConfigFiles())

  # log
  var logLevel = DefaultLogLevel
  if log.level.isSome:
    logLevel = levelText(log.level.get())
  for directive in log.topics.get(@[]):
    logLevel.add ";" & levelText(directive.level) & ":" & directive.topic
  let logFormat =
    if log.format.isNone:
      DefaultLogFormat
    else:
      case log.format.get().kind
      of StorageConfigLogFormatChoiceKind.Text: LogSinkFormat.Text
      of StorageConfigLogFormatChoiceKind.Json: LogSinkFormat.Json
      of StorageConfigLogFormatChoiceKind.None: LogSinkFormat.None

  # network
  let
    listenIp = ?parseIp(network.listen_ip.get(DefaultListenIp), "network.listen_ip")
    bootstrap = ?parseSprs(network.bootstrap.get(@[]), "network.bootstrap")
    autonatServer = network.autonat_server.get(DefaultAutonatServer)
    relayServer = network.relay_server.get(DefaultRelayServer)
  var
    nat: NatConfig
    explicitExtIp = false
  if network.nat.isNone:
    nat = NatConfig(hasExtIp: true, extIp: defaultExtIp(listenIp, bootstrap))
  else:
    let choice = network.nat.get()
    case choice.kind
    of StorageConfigNetworkNatChoiceKind.Auto:
      nat = NatConfig(hasExtIp: false, nat: NatStrategy.NatAuto)
    of StorageConfigNetworkNatChoiceKind.storage_Config_extip:
      nat = NatConfig(
        hasExtIp: true,
        extIp: ?parseIp(choice.arm_storage_Config_extip.extip, "network.nat.extip"),
      )
      explicitExtIp = true
  if not nat.hasExtIp and bootstrap.len == 0:
    # N1: before storage's own refusal, which names its CLI flags.
    return failure(
      "network.nat \"auto\" needs at least one network.bootstrap node; a node " &
        "without bootstrap nodes leaves network.nat unset or sets it to " &
        "{extip: <its external address>}"
    )
  # [IMPL] A server role needs the operator's own address, not the default one.
  if autonatServer and not explicitExtIp:
    return failure("network.autonat_server needs network.nat {extip: <address>}")
  if relayServer and not explicitExtIp:
    return failure("network.relay_server needs network.nat {extip: <address>}")
  let minConfidence =
    tuning.min_confidence_permille.get(DefaultNatMinConfidencePermille)
  if minConfidence > 1000:
    return failure(
      "network.nat_tuning.min_confidence_permille is at most 1000: " & $minConfidence
    )
  let natScheduleInterval = ?tuning.schedule_interval_ms.msOr(
    DefaultNatScheduleInterval, "network.nat_tuning.schedule_interval_ms"
  )

  # mix
  let
    mixEnabled = mix.enabled.get(DefaultMixEnabled)
    poolJson = mixPoolJson(mix.pool.get(@[]))
    dhtProxies = ?parseSprs(mix.dht_proxies.get(@[]), "mix.dht_proxies")
  if poolJson.len > 0:
    discard loadRelayPubInfoTableFromJson(poolJson).valueOr:
      return failure("mix.pool: " & error.msg)
  var dhtProxyMaxInFlight = int.none
  if mix.dht_proxy_max_in_flight.isSome:
    dhtProxyMaxInFlight = some(int(mix.dht_proxy_max_in_flight.get()))

  # fetch
  let fetchSettings = FetchSettings(
    private: fetch.private.get(DefaultFetchPrivate),
    lookupTimeout: fetch.lookup_timeout_ms.msOr(DefaultLookupTimeout),
    privateLookupTimeout:
      fetch.private_lookup_timeout_ms.msOr(DefaultPrivateLookupTimeout),
    readTimeout: fetch.read_timeout_ms.msOr(DefaultReadTimeout),
    downloadIdle: fetch.download_idle_ms.msOr(DefaultDownloadIdle),
    offlineAfter: fetch.offline_after_ms.msOr(DefaultOfflineAfter),
    networkPhaseTimeout: fetch.network_phase_timeout_ms.msOr(DefaultNetworkPhaseTimeout),
  )
  if fetchSettings.private and not mixEnabled:
    return failure("fetch.private needs mix.enabled")

  # store
  let quota = store.quota_bytes.get(uint64(DefaultQuotaBytes))
  if quota > uint64(high(int)):
    return failure("store.quota_bytes is too large: " & $quota)
  let
    blockTtl = ?store.block_ttl_ms.msOr(DefaultBlockTtl, "store.block_ttl_ms")
    maintenanceInterval = ?store.maintenance_interval_ms.msOr(
      DefaultBlockInterval, "store.maintenance_interval_ms"
    )
  var repoKind = DefaultRepoKind
  if store.kind.isSome:
    case store.kind.get().kind
    of StorageConfigStoreKindChoiceKind.Fs:
      repoKind = repoFS
    of StorageConfigStoreKindChoiceKind.Sqlite:
      repoKind = repoSQLite
    of StorageConfigStoreKindChoiceKind.Leveldb:
      repoKind = repoLevelDb

  let conf = StorageConf(
    # excluded (ExcludedFields)
    configFile: InputFile.none,
    dataDir: OutDir(stateDir),
    logFile: string.none,
    metricsEnabled: false,
    metricsAddress:
      IpAddress(family: IpAddressFamily.IPv4, address_v4: [127'u8, 0, 0, 1]),
    metricsPort: Port(8008),
    apiBindAddress: string.none,
    apiPort: Port(8080),
    apiCorsAllowedOrigin: string.none,
    netPrivKeyFile: KeyFile,
    mixPool: "",
    dhtProxyServer: false,
    # log: written by the module's own sink (logsink.nim), not by storage's setup
    logLevel: logLevel,
    logFormat:
      case logFormat
      of LogSinkFormat.Text: LogKind.Auto
      of LogSinkFormat.Json: LogKind.Json
      of LogSinkFormat.None: LogKind.None
    ,
    # network
    listenIp: listenIp,
    listenPort: Port(network.listen_port.get(DefaultListenPort)),
    nat: nat,
    bootstrapNodes: bootstrap,
    maxPeers: int(network.max_peers.get(DefaultMaxPeers)),
    agentString: network.agent.get(DefaultAgent),
    autonatServer: autonatServer,
    isRelayServer: relayServer,
    natScheduleInterval: natScheduleInterval,
    natNumPeersToAsk: int(tuning.num_peers_to_ask.get(DefaultNatNumPeersToAsk)),
    # `tuning.max_queue_size` and `tuning.min_confidence_permille` are accepted for
    # frozen schema compatibility (G480) and ignored since storage v0.6.0 removed them.
    natObservedAddrMinCount:
      int(tuning.observed_addr_min_replies.get(DefaultNatObservedAddrMinReplies)),
    natMaxRelays: int(tuning.max_relays.get(DefaultNatMaxRelays)),
    natPortMappingDiscoverTimeout: int(
      tuning.port_mapping_discover_timeout_ms.get(DefaultPortMappingDiscoverTimeoutMs)
    ),
    natPortMappingTimeout:
      int(tuning.port_mapping_timeout_ms.get(DefaultPortMappingTimeoutMs)),
    natPortMappingRecheckPeriod:
      int(tuning.port_mapping_recheck_period_ms.get(DefaultPortMappingRecheckPeriodMs)),
    # discovery
    discoveryTableIpLimit: uint(discovery.table_ip_limit.get(DefaultTableIpLimit)),
    discoveryBucketIpLimit: uint(discovery.bucket_ip_limit.get(DefaultBucketIpLimit)),
    # mix
    mixEnabled: mixEnabled,
    mixPoolJson: poolJson,
    dhtMixProxies: dhtProxies,
    dhtProxyMaxInFlight: dhtProxyMaxInFlight,
    # node
    numThreads: ThreadCount(int(node.threads.get(DefaultThreads))),
    # store
    repoKind: repoKind,
    storageQuota: NBytes(int(quota)),
    blockTtl: blockTtl,
    blockMaintenanceInterval: maintenanceInterval,
    blockMaintenanceNumberOfBlocks:
      int(store.maintenance_blocks.get(uint32(DefaultNumBlocksPerInterval))),
    blockRetries: int(store.block_retries.get(uint32(DefaultBlockRetries))),
    advertiseContent: store.advertise_content.get(DefaultAdvertiseContent),
  )
  # Storage's own checks, after the module's: none of them should be reached.
  ?validateAutonatConfig(conf)

  success ModuleSettings(
    conf: conf,
    natDefault: network.nat.isNone,
    logLevel: logLevel,
    logFormat: logFormat,
    fetch: fetchSettings,
    importRoots: files.import_roots.get(@[]),
    exportRoots: files.export_roots.get(@[]),
  )
