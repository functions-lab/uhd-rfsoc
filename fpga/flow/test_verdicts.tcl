#!/usr/bin/env tclsh
# test_verdicts.tcl -- flow/verdicts.tcl under plain tclsh (`make -C fpga
# test-flow`): the TTL pad verdict on a good report, on every
# way one can be short, and the timing verdict. Pad reports given as
# arguments (e.g. a real build's <name>.ttl_out_pads.rpt) must pass.
#   tclsh fpga/flow/test_verdicts.tcl [good_pads.rpt ...]
source [file join [file dirname [file normalize [info script]]] verdicts.tcl]

set fails 0
proc check {what got want} {
  if {$got eq $want} { puts "ok   $what" } else { puts "FAIL $what: got '$got', want '$want'"; incr ::fails }
}

proc pads {rows {summary 1} {io 0}} {
  set L [list "# ttl_out (Protocol 3g): header" \
    [format "%-20s %-12s %8s %8s %-12s %8s %8s" port level_from max min tri_from max min]]
  set n 0
  # pins= counts the rows whose level path was found, as v49_ttl_out_pads does
  foreach r $rows { lappend L $r; if {[lindex $r 2] ne "-"} { incr n } }
  if {$summary} { lappend L "V49_TTL_PADS pins=$n level max-corner clock-to-pad 3.573..3.734 ns, spread 0.161 ns" }
  if {$io ne ""} { lappend L "V49_TTL_PADS flops in I/O logic: $io (must be 0)" }
  return [join $L "\n"]
}
proc row {i {lvl 1} {tri 1}} {
  set a [expr {$lvl ? [list o_q_reg\[$i\] 3.667 1.699] : [list - - -]}]
  set b [expr {$tri ? [list t_q_reg\[$i\] 7.737 1.959] : [list - - -]}]
  return [format "%-20s %-12s %8s %8s %-12s %8s %8s" ttl_out_tri_io\[$i\] {*}$a {*}$b]
}
set good {}
for {set i 0} {$i < 8} {incr i} { lappend good [row $i] }

check "good report: OK" [lindex [v49_pads_verdict 1 [pads $good]] 0] 1
check "no outputs, no report: OK" [lindex [v49_pads_verdict 0 ""] 0] 1
check "outputs, no report: FAIL" [lindex [v49_pads_verdict 1 ""] 0] 0
check "7 pins: FAIL" [lindex [v49_pads_verdict 1 [pads [lrange $good 0 6]]] 0] 0
set dash [lreplace $good 3 3 [row 3 0 1]]
check "a '-' level path: FAIL" [lindex [v49_pads_verdict 1 [pads $dash]] 0] 0
check "  names the pin" [string match {*ttl_out_tri_io\[3\]*} [lindex [v49_pads_verdict 1 [pads $dash]] 1]] 1
set dash [lreplace $good 5 5 [row 5 1 0]]
check "a '-' tri-state path (pins=8 still): FAIL" [lindex [v49_pads_verdict 1 [pads $dash]] 0] 0
check "  pins=8 in that report" [regexp {pins=8 } [pads $dash]] 1
check "no V49_TTL_PADS pins= line: FAIL" [lindex [v49_pads_verdict 1 [pads $good 0]] 0] 0
check "no I/O-logic count: FAIL" [lindex [v49_pads_verdict 1 [pads $good 1 {}]] 0] 0
check "flops in I/O logic: FAIL" [lindex [v49_pads_verdict 1 [pads $good 1 2]] 0] 0
check "every row '-' (the outputs optimised away): FAIL" \
  [lindex [v49_pads_verdict 1 [pads [lmap i {0 1 2 3 4 5 6 7} {row $i 0 0}]]] 0] 0

# the timing verdict (unchanged; moved here from build.tcl)
proc summary {wns whs wpws met} {
  set f [file tempfile path]
  puts $f "    WNS(ns)      TNS(ns)  TNS Failing Endpoints  TNS Total Endpoints      WHS(ns)      THS(ns)  THS Failing Endpoints  THS Total Endpoints     WPWS(ns)     TPWS(ns)  TPWS Failing Endpoints  TPWS Total Endpoints"
  puts $f "    -------      -------  ---------------------  -------------------      -------      -------  ---------------------  -------------------     --------     --------  ----------------------  --------------------"
  puts $f "      $wns        0.000                      0               100000        $whs        0.000                      0               100000        $wpws        0.000                       0                 50000"
  if {$met} { puts $f "All user specified timing constraints are met." }
  close $f
  set r [v49_timing_verdict $path]; file delete $path; return $r
}
check "timing met: OK" [lindex [summary 0.108 0.010 0.455 1] 0] 1
check "WPWS < 0: FAIL" [lindex [summary 0.108 0.010 -4.800 0] 0] 0
check "WNS < 0: FAIL" [lindex [summary -0.081 0.010 0.455 0] 0] 0

foreach rpt $argv {
  set f [open $rpt]; set t [read $f]; close $f
  lassign [v49_pads_verdict 1 $t] ok why
  check "[file tail $rpt]: OK ($why)" $ok 1
}
if {$fails} { puts "TEST_VERDICTS FAIL ($fails)"; exit 1 }
puts "TEST_VERDICTS PASS"
