# ------------------------------------------------------------------------------
# A clock tree built by hand for the SRAM macros of the chip (pnr_top.tcl).
#
# The 16 SRAMs have 32 clock pins (clk0 and clk1 at opposite corners of each
# macro) in three groups around the array. Clock tree synthesis built one
# H-tree for them that stops as soon as a leaf has at most 15 sinks (a limit
# from the buffers' maximum load, whatever the distance): four leaf buffers,
# each driving eight pins up to 1.5 mm apart. The pins got the clock over a
# spread of 0.48 ns (0.62 ns after routing), and with read data after the
# falling edge, the macro that got it last or first set paths of -0.2 ns.
#
#   sram_ctree_build     before clock tree synthesis: a leaf buffer next to
#                        every SRAM clock pin, then a tree with four children
#                        per buffer over them: the leaves split in halves
#                        across the longer side of their bounding box, each
#                        half again, a buffer at the centre of the four; three
#                        levels for 32 leaves (a binary tree, five levels, was
#                        later and spread wider; repeaters on the long wires
#                        cost more than they saved). The root is left
#                        unconnected, so the synthesis builds the register
#                        trees only.
#   sram_ctree_connect   after it: the root driven from the net the SRAM clock
#                        pins were on, then every pin lined up with the latest
#                        one by delay cells in front of its leaf buffer
#                        (placement and legalisation move the buffers off the
#                        ideal points, and the routes are not straight).
#                        sram_clock_early (sram_clock.tcl) then sets the
#                        latency of the whole tree at its root.
#   sram_ctree_ndr       before global routing: wider wires for the nets above
#                        the leaves.
# ------------------------------------------------------------------------------

proc sram_ctree_buf {name master x y} {
    set m [$::db findMaster $master]
    set b [odb::dbInst_create $::block $m $name]
    $b setLocation [expr {round($x - [$m getWidth] / 2.0)}] [expr {round($y - [$m getHeight] / 2.0)}]
    $b setPlacementStatus PLACED
    return $b
}

# Nets named apart from the buffers (see pe_htree_net).
proc sram_ctree_net {name} {
    set n [odb::dbNet_create $::block $name]
    $n setSigType CLOCK
    return $n
}

proc sram_ctree_centre {inst} {
    set bb [$inst getBBox]
    return [list [expr {([$bb xMin] + [$bb xMax]) / 2.0}] [expr {([$bb yMin] + [$bb yMax]) / 2.0}]]
}

# The leaf buffer of a clock pin: just outside the macro, off the edge the pin
# is on.
proc sram_ctree_leaf {it name} {
    set inst [$it getInst]
    set mb [$inst getBBox]
    set pb [$it getBBox]
    set x [expr {([$pb xMin] + [$pb xMax]) / 2.0}]
    set y [expr {([$pb yMin] + [$pb yMax]) / 2.0}]
    set d [expr {6.0 * $::dbu}]
    set dl [expr {$x - [$mb xMin]}]; set dr [expr {[$mb xMax] - $x}]
    set db [expr {$y - [$mb yMin]}]; set dt [expr {[$mb yMax] - $y}]
    set m [tcl::mathfunc::min $dl $dr $db $dt]
    if {$m == $dl} { set x [expr {[$mb xMin] - $d}] } elseif {$m == $dr} { set x [expr {[$mb xMax] + $d}] } \
        elseif {$m == $db} { set y [expr {[$mb yMin] - $d}] } else { set y [expr {[$mb yMax] + $d}] }
    set b [sram_ctree_buf $name sky130_fd_sc_hd__clkbuf_8 $x $y]
    set out [sram_ctree_net ${name}_net]
    [$b findITerm X] connect $out
    $it disconnect
    $it connect $out
    return $b
}

# Halves of a list of nodes ({inst x y} each), split across the longer side
# of their bounding box.
proc sram_ctree_halves {nodes} {
    set xs {}; set ys {}
    foreach n $nodes { lappend xs [lindex $n 1]; lappend ys [lindex $n 2] }
    set w [expr {[tcl::mathfunc::max {*}$xs] - [tcl::mathfunc::min {*}$xs]}]
    set h [expr {[tcl::mathfunc::max {*}$ys] - [tcl::mathfunc::min {*}$ys]}]
    set sorted [lsort -real -index [expr {$w >= $h ? 1 : 2}] $nodes]
    set half [expr {[llength $sorted] / 2}]
    return [list [lrange $sorted 0 [expr {$half - 1}]] [lrange $sorted $half end]]
}

# Tree over a list of nodes, four children per buffer (the halves of the
# halves): few levels, since every level costs a buffer delay. The buffer
# sits at the centre of its children. Returns the root, input unconnected.
proc sram_ctree_split {nodes level} {
    if {[llength $nodes] == 1} { return [lindex $nodes 0 0] }
    set parts {}
    foreach h [sram_ctree_halves $nodes] {
        if {[llength $h] >= 2 && [llength $nodes] > 2} {
            foreach q [sram_ctree_halves $h] { lappend parts $q }
        } else {
            lappend parts $h
        }
    }
    set children {}
    foreach q $parts { lappend children [sram_ctree_split $q [expr {$level + 1}]] }
    set sx 0.0; set sy 0.0
    foreach c $children { lassign [sram_ctree_centre $c] x y; set sx [expr {$sx + $x}]; set sy [expr {$sy + $y}] }
    set nc [llength $children]
    set name sram_ctree_${level}_[incr ::sram_ctree_n]
    set p [sram_ctree_buf $name sky130_fd_sc_hd__clkbuf_16 [expr {$sx / $nc}] [expr {$sy / $nc}]]
    set out [sram_ctree_net ${name}_net]
    [$p findITerm X] connect $out
    foreach c $children { [$c findITerm A] connect $out }
    return $p
}

proc sram_ctree_build {} {
    set ::sram_ctree_n 0
    set ::sram_ctree_leaves {}
    set ::sram_ctree_src ""
    set nodes {}
    set i 0
    foreach inst [$::block getInsts] {
        if {![string match sky130_sram_* [[$inst getMaster] getName]]} continue
        foreach pn {clk0 clk1} {
            set it [$inst findITerm $pn]
            if {$::sram_ctree_src eq ""} { set ::sram_ctree_src [$it getNet] }
            set b [sram_ctree_leaf $it sram_ctree_leaf_$i]
            lappend ::sram_ctree_leaves [list $b $it]
            lassign [sram_ctree_centre $b] x y
            lappend nodes [list $b $x $y]
            incr i
        }
    }
    set ::sram_ctree_root [sram_ctree_split $nodes 0]
    detailed_placement
    puts "sram_ctree_build: $i leaves, $::sram_ctree_n tree buffers, root [$::sram_ctree_root getName], source net [$::sram_ctree_src getName]"
}

# Clock arrival (slow corner) at every SRAM clock pin: list of {leaf pin arrival}.
proc sram_ctree_arrivals {} {
    report_checks -corner ss -path_delay max -format end -group_path_count 1 > /dev/null
    set out {}
    foreach l $::sram_ctree_leaves {
        lassign $l b it
        set name "[[$it getInst] getName]/[[$it getMTerm] getName]"
        lappend out [list $b $it [get_property [get_pins $name] arrival_max_rise]]
    }
    return $out
}

# A delay cell in front of buffer b, at its place.
proc sram_ctree_delay {b master name} {
    set it [$b findITerm A]
    set net [$it getNet]
    $it disconnect
    set n [sram_ctree_net ${name}_net]
    set d [odb::dbInst_create $::block [$::db findMaster $master] $name]
    [$d findITerm A] connect $net
    [$d findITerm X] connect $n
    $it connect $n
    set loc [$b getLocation]
    $d setLocation [lindex $loc 0] [lindex $loc 1]
    $d setPlacementStatus PLACED
    return $d
}

# Take delay cell d out again: its load back on its input net.
proc sram_ctree_undelay {d} {
    set in [[$d findITerm A] getNet]
    set out [[$d findITerm X] getNet]
    foreach it [$out getITerms] {
        if {[$it getInst] ne $d} { $it disconnect; $it connect $in }
    }
    odb::dbInst_destroy $d
    odb::dbNet_destroy $out
}

proc sram_ctree_connect {} {
    # A driver next to the clock port, then the long wire to the root.
    set src $::sram_ctree_src
    set bt [$src getBTerms]
    if {[llength $bt] > 0} {
        set bb [[lindex $bt 0] getBBox]
        set x [expr {([$bb xMin] + [$bb xMax]) / 2.0}]
        set y [expr {[$bb yMax] + 10000}]
    } else {
        lassign [sram_ctree_centre $::sram_ctree_root] x y
    }
    set drv [sram_ctree_buf sram_ctree_drv sky130_fd_sc_hd__clkbuf_16 $x $y]
    [$drv findITerm A] connect $src
    set in [sram_ctree_net sram_ctree_in]
    [$drv findITerm X] connect $in
    [$::sram_ctree_root findITerm A] connect $in
    detailed_placement
    estimate_parasitics -placement
    # Line every pin up with the latest: in front of the leaf buffer of an
    # early pin, the delay cell closest to what it lacks (slow corner,
    # estimated delays; the loop measures again after every round).
    set cells {
        sky130_fd_sc_hd__clkdlybuf4s50_2 0.85
        sky130_fd_sc_hd__clkdlybuf4s25_2 0.47
        sky130_fd_sc_hd__clkdlybuf4s15_2 0.34
        sky130_fd_sc_hd__clkbuf_2        0.18
    }
    set k 0
    set prev 1e9
    set last {}
    for {set round 0} {$round < 8} {incr round} {
        set arr [sram_ctree_arrivals]
        set ts {}
        foreach a $arr { lappend ts [lindex $a 2] }
        set lo [tcl::mathfunc::min {*}$ts]; set hi [tcl::mathfunc::max {*}$ts]
        puts [format "sram_ctree_connect: round %d, %d delay cells, SRAM clock pins %.3f .. %.3f, spread %.3f" \
            $round $k $lo $hi [expr {$hi - $lo}]]
        # A round that did not shrink the spread is taken back (every round
        # also moves the latest pin, by the loads and placement it changes).
        if {$hi - $lo > $prev - 0.02} {
            foreach d $last { sram_ctree_undelay $d }
            incr k -[llength $last]
            detailed_placement
            estimate_parasitics -placement
            set arr [sram_ctree_arrivals]
            set ts {}
            foreach a $arr { lappend ts [lindex $a 2] }
            puts [format "sram_ctree_connect: round %d taken back, %d delay cells, spread %.3f" \
                [expr {$round - 1}] $k [expr {[tcl::mathfunc::max {*}$ts] - [tcl::mathfunc::min {*}$ts]}]]
            break
        }
        if {$hi - $lo < 0.08} break
        set prev [expr {$hi - $lo}]
        set last {}
        set added 0
        foreach a $arr {
            lassign $a b it t
            set lag [expr {$hi - $t}]
            # The cell that leaves the smallest error, if that beats doing nothing.
            set best ""; set err $lag
            foreach {m d} $cells {
                if {abs($lag - $d) < $err - 0.02} { set best $m; set err [expr {abs($lag - $d)}] }
            }
            if {$best eq ""} continue
            # In front of the leaf buffer (after earlier rounds' cells).
            lappend last [sram_ctree_delay $b $best sram_ctree_dly_$k]
            incr k
            incr added
        }
        if {$added == 0} break
        detailed_placement
        estimate_parasitics -placement
    }
    return $k
}

# Wider wires for the tree above the leaves: its nets run 1 - 2 mm and carry
# the charge of four branches (electromigration: with the clock nets allowed
# on met2, the root net's RMS current came out at 105 % of what a met2 wire
# of the default 0.14 um may carry). Twice the default width on met2 - met4.
# The leaf nets, a few um from leaf buffer to SRAM pin, keep the default.
proc sram_ctree_ndr {} {
    create_ndr -name SRAM_CTREE -width {met1 0.14 met2 0.28 met3 0.6 met4 0.6 met5 1.6}
    set n 0
    foreach net [$::block getNets] {
        set name [$net getName]
        if {![string match sram_ctree_*_net $name] && $name ne "sram_ctree_in"} continue
        if {[string match sram_ctree_leaf_* $name]} continue
        assign_ndr -ndr SRAM_CTREE -net $name
        incr n
    }
    puts "sram_ctree_ndr: $n nets with wider wires"
}

