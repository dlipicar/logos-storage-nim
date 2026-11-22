# test_module_fetch runs under the kit's strict destroy (plan §3.8, §5.2, G438): a
# destroy that leaves anything registered with the module thread's dispatcher aborts,
# so the reads' timers and the module's own downloads must be gone by then.
switch("define", "lcnKitStrictDestroy")
