# test_module_data runs under the kit's strict destroy (plan §3.8, §5.2, G438): a
# destroy that leaves anything registered with the module thread's dispatcher aborts,
# so the transfers' streams, reads and timers must be gone by then. Sessions end after
# 4 s idle here, not 10 minutes, so the idle rule can be watched.
switch("define", "lcnKitStrictDestroy")
switch("define", "storageModuleSessionIdleMs=4000")
