# >>> deprecation notice >>>
# This block was added by the `update_module_version.yml` workflow (`deprecate` action).
# It prints a deprecation message when the module is loaded, but the module still gets loaded.
# To revert this deprecation, manually remove this "deprecation notice" block.
if {[module-info mode load]} {
    set _deprecated_module_fullname [module-info name]
    set _deprecated_module_name [lindex [split $_deprecated_module_fullname /] 0]
    puts stderr "WARNING: The $_deprecated_module_fullname module version has been deprecated and might be removed in the future. Please use a different version.
To check all available versions, run:

module avail $_deprecated_module_name"
}
# <<< deprecation notice <<<
