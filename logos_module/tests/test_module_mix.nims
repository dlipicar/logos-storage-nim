# test_module_mix runs under the kit's strict destroy (plan §3.8, §5.2, G438), on its own:
# five StorageServers in one process (about 56 threads), so it stays out of every cycle
# and leak loop (plan §7.1, S7).
switch("define", "lcnKitStrictDestroy")
