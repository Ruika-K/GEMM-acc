# ------------------------------------------------------------------------------
# Signal nets for the electromigration check (em.py, OpenSTA): for every
# output pin of a standard cell, the capacitance of its net, the transition
# time at the pin and its switching activity, at the typical corner.
#
# Read as power.tcl reads the chip (routed netlists and parasitics of the top
# level and of every PE, the SRAM models) with the activity of a gate-level
# simulation. The capacitance is that of the net the pin drives: its wires
# and every pin on it, across the boundary of a PE; for a net that crosses
# it, the wire on the other side is a net of its own and is left out.
#
# Driven by environment variables:
#   STA_TOP, STA_SDC, STA_TOP_V, STA_TOP_SPEF, STA_MACRO_V, STA_MACRO_SPEF,
#   STA_MACRO_CELL, STA_EXTRA_LIBS, PDK_ROOT   as for sta_flat.tcl
#   POWER_VCD, POWER_SCOPE, POWER_PERIOD       as for power.tcl
#   EM_NETS_OUT     output file: "<pin> <cell> <net> <cap F> <slew ns> <transitions/s>"
# ------------------------------------------------------------------------------

set ref [file join $::env(PDK_ROOT) sky130A libs.ref sky130_fd_sc_hd]
read_liberty [file join $ref lib sky130_fd_sc_hd__tt_025C_1v80.lib]
foreach lib $::env(STA_EXTRA_LIBS) { read_liberty $lib }
read_verilog $::env(STA_MACRO_V)
read_verilog $::env(STA_TOP_V)
link_design $::env(STA_TOP)
read_sdc $::env(STA_SDC)
create_clock -name clk -period $::env(POWER_PERIOD) [get_ports aclk]
set_propagated_clock [all_clocks]
read_spef $::env(STA_TOP_SPEF)
foreach inst [get_cells -filter "ref_name == $::env(STA_MACRO_CELL)" -hierarchical] {
    read_spef -path [get_full_name $inst] $::env(STA_MACRO_SPEF)
}
read_vcd -scope $::env(POWER_SCOPE) $::env(POWER_VCD)
report_checks -path_delay max > /dev/null

set scene [sta::cmd_scene]
set fh [open $::env(EM_NETS_OUT) w]
set n 0
foreach cell [get_cells -hierarchical -filter "is_hierarchical == false"] {
    set ref_name [get_property $cell ref_name]
    if {![string match sky130_fd_sc_hd__* $ref_name]} continue
    foreach pin [get_pins -of_objects $cell -filter "direction == output"] {
        set net [get_nets -quiet -of_objects $pin]
        if {$net eq "" || $net eq "NULL"} continue
        set cap [$net capacitance $scene max]
        set slew [get_property $pin slew_max]
        set act [lindex [get_property $pin activity] 0]
        puts $fh [format "%s %s %s %.6e %.5f %.6e" [get_full_name $pin] $ref_name [get_full_name $net] $cap $slew $act]
        incr n
    }
}
close $fh
puts "em_nets: $n driver pins"
puts "SECTION end"
