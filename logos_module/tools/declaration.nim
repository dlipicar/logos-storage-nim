## storage_module's configuration declaration, as a host configuration carries it
## (`configuration.declaration`), for the Nix package (`nix/storage-module.nix`): recomputed
## from the schema's text, as `corebuild.nim` recomputes it (pins as data), and checked
## against the kit's own roots, as `fetch_bundle.nim` checks it.
##
## Usage, from the storage tree, as the module's tools are built (storage's config.nims,
## refc, path mode):
##
##     nim c -r -d:release logos_module/tools/declaration.nim \
##       logos_module/storage_module_configuration.cddl <output.cbor>

import std/os

import ../generated/storage_module_kit
import ./corebuild

proc main() =
  if paramCount() != 2:
    quit("usage: declaration <configuration schema> <output>", 2)
  let (bytes, schema, subtree) =
    try:
      configurationDeclaration(readFile(paramStr(1)))
    except CoreBuildError as e:
      quit(e.msg, 1)
  if schema != @(configurationRoots.schemaRoot) or
      subtree != @(configurationRoots.subtreeRoot):
    quit("the configuration schema's roots are not the kit's: regenerate the kit", 1)
  writeFile(paramStr(2), cast[string](bytes))

main()
