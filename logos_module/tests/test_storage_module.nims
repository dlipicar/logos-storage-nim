# test_storage_module runs under the kit's strict destroy (plan §3.8, §5.2, G438): a
# destroy that leaves anything registered with the module thread's dispatcher aborts.
switch("define", "lcnKitStrictDestroy")
