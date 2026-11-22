# test_module_cycles runs under the kit's strict destroy (plan §5.2, G438): a destroy
# that leaves anything registered with the module thread's dispatcher aborts.
switch("define", "lcnKitStrictDestroy")
