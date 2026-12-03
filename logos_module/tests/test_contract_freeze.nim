## test_contract_freeze (DECISIONS G480; review 2026-12-02, G1): the contract's versions
## against their frozen records in `contracts/`.
##
## `<version>.cddl` is a version's text, `<version>_configuration.cddl` its configuration
## schema where that is new, and `<version>.freeze` names, one line for each,
## `<commit> <path> <schema root>`: where the text was frozen, and its root. The roots are
## recomputed here from the frozen copies, so the record in the file is data that this
## suite checks, never a constant it trusts:
## - each copy has the root its record names, and is the text at its commit (read from
##   git when the tree is a checkout);
## - the live contract has v2's declarations, kind by kind, name by name and body by body,
##   and so v2's root. Comments stay free (COMMITMENT l.196);
## - v2 does not extend v1 (COMMITMENT l.966-980), and what v1 lost is exactly
##   `storage.collect_metrics` with its types, which cannot come back beside
##   `lcn.metrics_source` (INTERFACE l.319-322);
## - the live configuration schema is v1's: v2 has no schema of its own.
##
## A failure here means a frozen contract was edited in place: write a new version instead.

import std/[os, osproc, sequtils, strutils]

import pkg/results
import pkg/unittest2

import logos_sdk_common/base/hex
import logos_sdk_common/commitment/[construct, extension, schema]
import logos_sdk_common/iface/[accept, provider]

const
  moduleDir = currentSourcePath().parentDir.parentDir
  contractsDir = moduleDir / "contracts"
  # The interfaces' documents, from the SDK the suite is compiled against (a search path).
  fetchDoc = staticRead("logos_sdk_common/contracts/lcn_storage_fetch.cddl")
  metricsDoc = staticRead("logos_sdk_common/contracts/lcn_metrics_source.cddl")
  ConfigurationRoot = "storage.configuration"

type Frozen = object ## One line of a `.freeze` file, and the copy beside it.
  copy, commit, path, root: string

proc frozen(version: string, copies: openArray[string]): seq[Frozen] =
  let lines = readFile(contractsDir / version & ".freeze").strip.splitLines
  doAssert lines.len == copies.len, version & ".freeze: a line for each copy"
  for i, line in lines:
    let parts = line.split(' ')
    doAssert parts.len == 3 and parts[0].len == 40 and parts[2].len == 64, line
    result.add Frozen(copy: copies[i], commit: parts[0], path: parts[1], root: parts[2])

proc differences(a, b: SchemaModel): seq[string] =
  ## How `b` differs from `a`: the declarations it omits, adds or changes, and the
  ## interfaces it implements or not. Empty exactly when the two have one root.
  for d in a.declarations:
    let e = b.find(d.name)
    if e.isNone:
      result.add "omits " & d.name
    elif e.get.kind != d.kind or declarationRoot(b, e.get) != declarationRoot(a, d):
      result.add "changes " & d.name
  for d in b.declarations:
    if a.find(d.name).isNone:
      result.add "adds " & d.name
  for r in a.implemented:
    if r notin b.implemented:
      result.add "does not implement " & toHex(r)
  for r in b.implemented:
    if r notin a.implemented:
      result.add "implements " & toHex(r)

let
  records =
    frozen("v1", ["v1.cddl", "v1_configuration.cddl"]) & frozen("v2", ["v2.cddl"])
  v1Text = readFile(contractsDir / "v1.cddl")
  v2Text = readFile(contractsDir / "v2.cddl")
  liveText = readFile(moduleDir / "storage_module.cddl")
  v1 = acceptContractSet(v1Text, [fetchDoc]).expect("v1").primary
  v2 = acceptContractSet(v2Text, [fetchDoc, metricsDoc]).expect("v2").primary
  live =
    acceptContractSet(liveText, [fetchDoc, metricsDoc]).expect("the contract").primary
  v1Config = acceptContractSet(readFile(contractsDir / "v1_configuration.cddl"))
    .expect("v1's schema").primary
  liveConfig = acceptContractSet(
      readFile(moduleDir / "storage_module_configuration.cddl")
    )
    .expect("the schema").primary

suite "storage_module's contract and its frozen versions":
  test "the frozen copies have the roots their records name":
    for (contract, record) in zip(@[v1, v1Config, v2], records):
      checkpoint record.copy
      check schemaRoot(contract.model) == contract.root
      check toHex(contract.root) == record.root
      echo record.copy, " root ", toHex(contract.root)

  test "the frozen copies are the texts at their commits":
    proc git(args: varargs[string]): (string, int) =
      execCmdEx(
        quoteShellCommand(@["git", "-C", moduleDir] & @args), options = {poUsePath}
      )

    let (shallow, code) = git("rev-parse", "--is-shallow-repository")
    if code != 0 or shallow.strip != "false":
      # A tree without its history (a Nix source, a copy, a shallow clone).
      echo "no git history here: the commits are not read"
      skip()
    else:
      for record in records:
        checkpoint record.copy & " at " & record.commit
        let (text, found) = git("show", record.commit & ":" & record.path)
        check found == 0
        check text == readFile(contractsDir / record.copy)

  test "the live contract's declarations are v2's":
    check differences(v2.model, live.model).len == 0
    for d in differences(v2.model, live.model):
      echo "storage_module.cddl ", d
    check live.root == v2.root

  test "the live configuration schema's declarations are v1's":
    check differences(v1Config.model, liveConfig.model).len == 0
    for d in differences(v1Config.model, liveConfig.model):
      echo "storage_module_configuration.cddl ", d
    check liveConfig.root == v1Config.root
    let frozenRoot = v1Config.model.find(ConfigurationRoot)
    let liveRoot = liveConfig.model.find(ConfigurationRoot)
    check frozenRoot.isSome and liveRoot.isSome
    check declarationRoot(liveConfig.model, liveRoot.get) ==
      declarationRoot(v1Config.model, frozenRoot.get)
    echo ConfigurationRoot,
      " subtree root ", toHex(declarationRoot(v1Config.model, frozenRoot.get))

  test "a changed or added declaration is seen; a comment is not":
    proc edited(old, new: string): seq[string] =
      let text = v2Text.replace(old, new)
      check text != v2Text
      let edit =
        acceptContractSet(text, [fetchDoc, metricsDoc]).expect("the edit").primary
      check (edit.root == v2.root) == (differences(v2.model, edit.model).len == 0)
      differences(v2.model, edit.model)

    check edited(
      "storage.name_label = tstr .size (1..256)",
      "storage.name_label = tstr .size (1..255)",
    ) == @["changes storage.name_label"]
    check edited(
      "storage.name_is_key_request = {",
      "storage.one_more_request = {}\nstorage.one_more_response = {}\n" &
        "storage.name_is_key_request = {",
    ) ==
      @[
        "adds storage.one_more", "adds storage.one_more_request",
        "adds storage.one_more_response",
      ]
    check edited("; -- common types --", "; -- the common types --").len == 0

  test "v2 does not extend v1 (COMMITMENT l.966-980)":
    check v1.root != v2.root
    let extended = extendsContract(v2.model, v1.model)
    check extended.isErr
    if extended.isErr:
      echo extended.error
    check acceptBinding(
      "storage_module",
      Opt.some(liveText),
      interfaces = [fetchDoc, metricsDoc],
      extends = [v1Text],
    ).isErr
    # Alone it binds, and a record that names v1 as extended does not match it.
    let alone = acceptBinding(
        "storage_module", Opt.some(liveText), interfaces = [fetchDoc, metricsDoc]
      )
      .expect("the binding")
    check matchesContracts(alone, Opt.some(v2.root), v2.model.implemented, [])
    check not matchesContracts(
      alone, Opt.some(v2.root), v2.model.implemented, [v1.root]
    )

  test "the break is storage.collect_metrics and its types, and nothing else of v1":
    check differences(v1.model, v2.model).filterIt(
      not it.startsWith("adds ") and not it.startsWith("implements ")
    ) ==
      @[
        "omits storage.collect_metrics", "omits storage.collect_metrics_request",
        "omits storage.collect_metrics_response", "omits storage.metric",
        "omits storage.metric_label",
      ]

  test "storage.collect_metrics cannot come back beside lcn.metrics_source":
    proc withMethod(name: string): bool =
      acceptContractSet(
        v2Text & "\nstorage." & name & "_request = {}\nstorage." & name &
          "_response = {}\n",
        [fetchDoc, metricsDoc],
      ).isOk

    check withMethod("collect_storage_metrics")
    check not withMethod("collect_metrics")
