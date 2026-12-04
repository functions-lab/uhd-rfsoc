# verdicts.tcl -- the build's pass / fail verdicts from its reports, plain Tcl
# (no Vivado command): build.tcl sources it, flow/test_verdicts.tcl runs it
# under tclsh (`make -C fpga test-flow`).

# The timing verdict from the design timing summary: setup (WNS), hold (WHS)
# AND pulse width (WPWS, which includes every cell's minimum period) all
# >= 0, and Vivado's own "All user specified timing constraints are met."
# (a build once passed WNS / WHS with WPWS -4.800 on the HD I/O flops, and the
# 16ch image was filed as good). Unparsable -> not met.
proc v49_timing_verdict {rpt} {
  set f [open $rpt]; set txt [read $f]; close $f
  set wns NA; set whs NA; set wpws NA
  set lines [split $txt "\n"]
  for {set i 0} {$i < [llength $lines]} {incr i} {
    if {[regexp {^\s*WNS\(ns\)\s+TNS\(ns\).*WPWS\(ns\)} [lindex $lines $i]]} {
      set v [regexp -all -inline {\S+} [lindex $lines [expr {$i + 2}]]]
      if {[llength $v] >= 12} { set wns [lindex $v 0]; set whs [lindex $v 4]; set wpws [lindex $v 8] }
      break
    }
  }
  set met [expr {[string first "All user specified timing constraints are met." $txt] >= 0}]
  set ok [expr {$met && [string is double -strict $wns] && [string is double -strict $whs] \
                && [string is double -strict $wpws] && $wns >= 0 && $whs >= 0 && $wpws >= 0}]
  return [list $ok $wns $whs $wpws $met]
}

# The timed TTL outputs' pad verdict from the text of
# ttl_out_pads.rpt (v49_ttl_out_pads). has = the design has TTL outputs
# (decided from the design -- its ttl_out_tri_io ports or the u_tout
# cells -- never from the report, so a missing or broken report fails
# instead of passing as "no outputs"). With outputs: exactly `want` port
# rows, each with a numeric max / min for both the level (o_q) and the
# tri-state (t_q) path (a "-" is a path the timer did not find: the
# set_max_delay bound and the clock-to-pad are unproven), the summary line
# "V49_TTL_PADS pins=<want>" and "flops in I/O logic: 0". -> {ok reason}
proc v49_pads_verdict {has txt {want 8}} {
  if {!$has} { return [list 1 "no TTL outputs in this design"] }
  if {[string trim $txt] eq ""} {
    return [list 0 "the design has TTL outputs but no pad report (ttl_out_pads.rpt empty or missing)"]
  }
  set rows 0; set bad {}
  foreach l [split $txt "\n"] {
    if {![regexp {^ttl_out_tri_io\[\d+\]} $l]} { continue }
    incr rows
    set v [regexp -all -inline {\S+} $l]
    set num [expr {[llength $v] == 7}]
    foreach i {2 3 5 6} {
      if {!$num || ![string is double -strict [lindex $v $i]]} { set num 0 }
    }
    if {!$num} { lappend bad [lindex $v 0] }
  }
  set pins 0; set io -1
  regexp {V49_TTL_PADS pins=(\d+)} $txt -> pins
  regexp {V49_TTL_PADS flops in I/O logic: (\d+)} $txt -> io
  set why {}
  if {$rows != $want} { lappend why "$rows port rows, want $want" }
  if {[llength $bad]} { lappend why "no clock-to-pad path (\"-\") for [join $bad {, }]" }
  if {$pins != $want} { lappend why "V49_TTL_PADS pins=$pins, want $want" }
  if {$io != 0} { lappend why [expr {$io < 0 ? "no I/O-logic flop count" : "$io flops in I/O logic"}] }
  if {[llength $why]} { return [list 0 [join $why "; "]] }
  return [list 1 "pins=$want, every pin's clock-to-pad found, no I/O-logic flops"]
}
