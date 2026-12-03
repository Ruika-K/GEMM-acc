# ------------------------------------------------------------------------------
# Static IR drop of a routed block (OpenROAD's PDNSim, syn/asic/ir_drop.py).
#
# Every instance draws its average current from the power grid; PDNSim builds
# the resistor network of the grid (stripes, rails, vias) from the layout and
# solves for the voltage at every node, VPWR and VGND alike (for VGND the
# "drop" is how far the ground rises). The currents come from the power of
# each instance at the typical corner, with the switching activity of a
# gate-level simulation (as power.tcl) where the libraries have power, and
# given per instance where they have none (the PE macros: their timing model
# carries no power).
#
# Driven by environment variables:
#   IR_LIBS         Liberty files
#   IR_DB           routed database
#   IR_SDC          constraints
#   IR_SPEF         extracted parasitics (optional)
#   IR_CLOCK_PORT   clock port, IR_PERIOD the clock period of the simulation, ns
#   IR_VCD          VCD file of the simulation, IR_SCOPE the block's instance in it
#   IR_INST_POWER   optional file of lines "<instance> <power in W>"
#   IR_CASES        "<name> <source> ..." pairs: source BUMPS, STRAPS, FULL or
#                   a voltage source file (x, y, size, voltage per line, um;
#                   %NET% in its name stands for VPWR or VGND)
#   IR_OUT          directory for the voltage files
#   IR_EM           1: also write the current of every resistor of the grid,
#                   and the grid's shapes to <IR_NAME>_shapes.txt
# ------------------------------------------------------------------------------

foreach lib $::env(IR_LIBS) { read_liberty $lib }
read_db $::env(IR_DB)
read_sdc $::env(IR_SDC)
create_clock -name clk -period $::env(IR_PERIOD) [get_ports $::env(IR_CLOCK_PORT)]
set_propagated_clock [all_clocks]
if {[info exists ::env(IR_SPEF)] && $::env(IR_SPEF) ne ""} { read_spef $::env(IR_SPEF) }
read_vcd -scope $::env(IR_SCOPE) $::env(IR_VCD)

# Every pin should get its activity from the VCD file. (The count of
# unannotated pins can come out negative, printed as a huge number, when pins
# are counted twice; the list below is what counts.)
puts "SECTION activity"
report_activity_annotation -report_unannotated
puts "SECTION unannotated end"
puts "SECTION power"
report_power -digits 5

# Power given per instance (added to what the libraries give, which for these
# instances is nothing).
set given 0.0
set n 0
if {[info exists ::env(IR_INST_POWER)] && $::env(IR_INST_POWER) ne ""} {
    set f [open $::env(IR_INST_POWER)]
    while {[gets $f line] >= 0} {
        set fields [split [string trim $line] " "]
        if {[llength $fields] != 2} continue
        # The database has the names as the DEF writes them, brackets escaped.
        set name [string map {[ \\[ ] \\]} [lindex $fields 0]]
        set p [lindex $fields 1]
        set_pdnsim_inst_power -inst $name -power $p
        set given [expr {$given + $p}]
        incr n
    }
    close $f
}
puts [format "given power: %d instances, %.6f W" $n $given]

foreach {name source} $::env(IR_CASES) {
    foreach net {VPWR VGND} {
        puts "SECTION ir $name $net"
        set args [list -net $net -voltage_file [file join $::env(IR_OUT) ${name}_$net.csv]]
        # Current in every resistor of the grid, for the electromigration
        # check (em.py).
        if {[info exists ::env(IR_EM)] && $::env(IR_EM)} {
            lappend args -enable_em -em_outfile [file join $::env(IR_OUT) ${name}_${net}_em.csv]
        }
        set file [string map [list %NET% $net] $source]
        if {[file exists $file]} {
            lappend args -vsrc $file
        } else {
            lappend args -source_type $source
        }
        analyze_power_grid {*}$args
    }
}

# The shapes of the power grid, for the electromigration check (em.py), in
# um: "W <net> <layer> x1 y1 x2 y2" for wires (stripes, rings, rails),
# "V <net> <cut layer> <cuts> x1 y1 x2 y2" for vias (the box of their cuts),
# "P <net> <layer> x1 y1 x2 y2" for the power pins of macros.
if {[info exists ::env(IR_EM)] && $::env(IR_EM)} {
    set block [ord::get_db_block]
    set dbu [expr {double([$block getDbUnitsPerMicron])}]
    set fh [open [file join $::env(IR_OUT) $::env(IR_NAME)_shapes.txt] w]
    proc um {r dbu} {
        return [format "%.4f %.4f %.4f %.4f" [expr {[$r xMin] / $dbu}] [expr {[$r yMin] / $dbu}] \
            [expr {[$r xMax] / $dbu}] [expr {[$r yMax] / $dbu}]]
    }
    foreach net {VPWR VGND} {
        set n [$block findNet $net]
        foreach sw [$n getSWires] {
            foreach b [$sw getWires] {
                if {[$b isVia]} {
                    set v [$b getBlockVia]
                    if {$v eq "NULL"} { set v [$b getTechVia] }
                    lassign [$b getViaXY] vx vy
                    set cuts {}
                    foreach vb [$v getBoxes] {
                        set l [$vb getTechLayer]
                        if {$l eq "NULL"} continue
                        if {[$l getType] eq "CUT"} {
                            lappend cuts $vb
                        } else {
                            # The via's own metal on the layers it joins
                            # (PDNSim has resistors in it too).
                            puts $fh [format "W %s %s %.4f %.4f %.4f %.4f" $net [$l getName] \
                                [expr {($vx + [$vb xMin]) / $dbu}] [expr {($vy + [$vb yMin]) / $dbu}] \
                                [expr {($vx + [$vb xMax]) / $dbu}] [expr {($vy + [$vb yMax]) / $dbu}]]
                        }
                    }
                    if {[llength $cuts] == 0} continue
                    set cl [[[lindex $cuts 0] getTechLayer] getName]
                    set x1 1e18; set y1 1e18; set x2 -1e18; set y2 -1e18
                    foreach c $cuts {
                        set x1 [expr {min($x1, $vx + [$c xMin])}]; set y1 [expr {min($y1, $vy + [$c yMin])}]
                        set x2 [expr {max($x2, $vx + [$c xMax])}]; set y2 [expr {max($y2, $vy + [$c yMax])}]
                    }
                    puts $fh [format "V %s %s %d %.4f %.4f %.4f %.4f" $net $cl [llength $cuts] \
                        [expr {$x1 / $dbu}] [expr {$y1 / $dbu}] [expr {$x2 / $dbu}] [expr {$y2 / $dbu}]]
                } else {
                    puts $fh "W $net [[$b getTechLayer] getName] [um $b $dbu]"
                }
            }
        }
        foreach it [$n getITerms] {
            set inst [$it getInst]
            if {![[$inst getMaster] isBlock]} continue
            # Pin shapes of the master to die coordinates (the placed box's
            # lower left corner, mirrored as the orientation says).
            lassign [$inst getLocation] ox oy
            set mw [[$inst getMaster] getWidth]
            set mh [[$inst getMaster] getHeight]
            set orient [$inst getOrient]
            foreach mp [[$it getMTerm] getMPins] {
                foreach g [$mp getGeometry] {
                    set l [$g getTechLayer]
                    if {$l eq "NULL" || [$l getType] ne "ROUTING"} continue
                    set x1 [$g xMin]; set y1 [$g yMin]; set x2 [$g xMax]; set y2 [$g yMax]
                    switch $orient {
                        R0    { }
                        MX    { lassign [list [expr {$mh - $y2}] [expr {$mh - $y1}]] y1 y2 }
                        MY    { lassign [list [expr {$mw - $x2}] [expr {$mw - $x1}]] x1 x2 }
                        R180  { lassign [list [expr {$mw - $x2}] [expr {$mw - $x1}] [expr {$mh - $y2}] [expr {$mh - $y1}]] x1 x2 y1 y2 }
                        default { error "pin shapes: orientation $orient of [$inst getName] not handled" }
                    }
                    puts $fh [format "P %s %s %.4f %.4f %.4f %.4f" $net [$l getName] [expr {($ox + $x1) / $dbu}] \
                        [expr {($oy + $y1) / $dbu}] [expr {($ox + $x2) / $dbu}] [expr {($oy + $y2) / $dbu}]]
                }
            }
        }
    }
    close $fh
}
puts "SECTION end"
