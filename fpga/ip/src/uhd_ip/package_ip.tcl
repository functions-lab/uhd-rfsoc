# package_ip.tcl -- package the UHD / 100GbE data-plane cores as Vivado IP
# into fpga/ip/repo/uhd_ip (the repo every board's block designs import).
#
#   cd fpga/ip/src/uhd_ip
#   vivado -mode batch -nojournal -notrace -source package_ip.tcl [-tclargs <repo_dir>]
#   (or: make package)
#
# Every core is packaged straight from src/<core>.v (Verilog-2001, XPM macros;
# tx_beamformer also carries the beamformer_1.0 datapath it instantiates,
# src/beamformer_v1_0.sv and src/beamformer_channel.sv) as user.org:uhd:<core>:1.0; its HDL is copied into the IP
# (<repo>/<core>_1.0/src), so the repo is self-contained. udp_player also
# carries src/ttl_status_tx.v (its TTL status packets). The bus interfaces
# are inferred from the X_INTERFACE_INFO attributes and port names, and this
# script refuses to save a core whose interfaces, parameters or AXI-Lite
# address block differ from what zcu216_uhd_v49.tcl connects to (the names the cores
# had as module references). Re-run it after every change under src/ and
# commit src/ and the repo together.
set here [file normalize [file dirname [info script]]]
set repo [file normalize [expr {$argc > 0 ? [lindex $argv 0] : "$here/../../repo/uhd_ip"}]]
set part xczu49dr-ffvf1760-2-e

# core -> {description, bus interfaces, user parameters}
set cores [dict create \
  udp_streamer [list \
    "RFDC ADC samples -> Ethernet/IPv4/UDP/VRT frames for a 100G CMAC: timekeeper, stream commands, over-the-wire format conversion (sc16/sc8/sc12/fc32), TTL event inputs (TTL_N) whose records go to udp_player (m_axis_ttl), timed TTL outputs (TTL_OUT_N, the ttl_out gpio interface). Register map in the HDL header; wire format: the Protocol (top AGENTS.md)." \
    {s_axis m_axis_adc m_axis m_axis_ttl s_axi ttl_out adc_clk tx_clk s_axi_aclk adc_aresetn tx_aresetn s_axi_aresetn} \
    {DATA_FIFO_DEPTH TICK_STEP S_WIDTH TTL_N TTL_OUT_N TTL_OUT_DEPTH}] \
  udp_player [list \
    "Host UDP/VRT sample packets from a 100G CMAC -> RFDC DAC: URAM buffer (+ optional block-RAM play-out chain), timed playout, flow control, ARP and async status, TTL status packets (s_axis_ttl from udp_streamer), over-the-wire format conversion (sc16/sc8/sc12/fc32). Register map in the HDL header; wire format: the Protocol (top AGENTS.md)." \
    {s_axis_rx m_axis_ctl s_axis_ttl s_axis_dma m_axis_dac s_axi tx_clk adc_clk s_axi_aclk tx_aresetn adc_aresetn s_axi_aresetn} \
    {TX_BUF_WORDS TX_BUF_RESERVE META_DEPTH XFER_DEPTH CHAIN_STAGES CHAIN_DEPTH URAM_RD_LATENCY TICK_STEP M_WIDTH TTL_EN}] \
  axis_pkt_arb [list \
    "Two-input 512-bit AXI-Stream packet arbiter for the CMAC TX (no bubbles inside a frame, s1 wins at packet boundaries)." \
    {s0_axis s1_axis m_axis clk aresetn} \
    {REG_OUT}] \
  ch_interleave [list \
    "Re-orders the 32-bit slots of an AXI-Stream beat between channel-major (axis_combiner/broadcaster) and sample-major (UDP wire) order." \
    {s_axis m_axis aclk} \
    {N_CH BEAT_W DIR REG}] \
  tx_beamformer [list \
    "TX beamformer on the channel-major DAC beat: TX channel 0 fanned out to N DACs, DAC c = ch0 x w_c (Q1.15), or bit-exact bypass; atomic weight LOAD. Register map in the HDL header; Protocol §11." \
    {s_axis m_axis s_axi aclk s_axi_aclk aresetn s_axi_aresetn} \
    {N_CH BEAT_W PIPE}] \
  rx_beamformer [list \
    "RX beamformer on the channel-major ADC beat: channel 0 = sat16(round(sum over c of x_c w_c >> (15+SHIFT))), channels 1..N-1 unchanged, or bit-exact bypass; atomic weight/shift LOAD. Register map in the HDL header; Protocol §11." \
    {s_axis m_axis s_axi aclk s_axi_aclk aresetn s_axi_aresetn} \
    {N_CH BEAT_W}] \
]
# extra HDL a core instantiates (copied into the IP with its own source)
set extra [dict create \
  udp_player [list $here/src/ttl_status_tx.v] \
  udp_streamer [list $here/src/ttl_out.v] \
  tx_beamformer [list $here/src/beamformer_v1_0.sv \
                      $here/src/beamformer_channel.sv]]

file mkdir $repo
set tmp [file normalize $here/.pkg_tmp]
foreach name [dict keys $cores] {
  lassign [dict get $cores $name] desc want_if want_par
  set root $repo/${name}_1.0
  file delete -force $root $tmp
  create_project -force pkg_$name $tmp -part $part
  add_files -norecurse $here/src/$name.v
  if {[dict exists $extra $name]} { add_files -norecurse [dict get $extra $name] }
  set_property top $name [current_fileset]
  update_compile_order -fileset sources_1
  ipx::package_project -root_dir $root -vendor user.org -library uhd -taxonomy /UHD \
      -import_files -set_current true -force
  set core [ipx::current_core]
  set_property -dict [list \
      version 1.0 core_revision 1 \
      display_name $name description $desc \
      vendor_display_name {uhd-rfsoc} company_url {} \
      supported_families {zynquplus Production}] $core

  # udp_streamer's timed TTL outputs as one gpio interface (TRI_O / TRI_T /
  # TRI_I): made external in a block design, the generated wrapper puts an
  # IOBUF on every pin (ttl_out_tri_io[7:0])
  if {$name eq "udp_streamer" && [llength [ipx::get_bus_interfaces ttl_out -of_objects $core]] == 0} {
    set bi [ipx::add_bus_interface ttl_out $core]
    set_property abstraction_type_vlnv xilinx.com:interface:gpio_rtl:1.0 $bi
    set_property bus_type_vlnv xilinx.com:interface:gpio:1.0 $bi
    set_property interface_mode master $bi
    foreach {lp pp} {TRI_O ttl_out_o TRI_T ttl_out_t TRI_I ttl_out_i} {
      set pm [ipx::add_port_map $lp $bi]
      set_property physical_name $pp $pm
    }
  }
  # the boundary zcu216_uhd_v49.tcl relies on
  set got_if [lsort [get_property NAME [ipx::get_bus_interfaces -of_objects $core]]]
  if {$got_if ne [lsort $want_if]} {
    error "$name: bus interfaces {$got_if}, want {[lsort $want_if]}"
  }
  set got_par [lsort [get_property NAME [ipx::get_user_parameters -of_objects $core]]]
  foreach p $want_par {
    if {[lsearch -exact $got_par $p] < 0} { error "$name: user parameter $p missing ({$got_par})" }
  }
  # an unconnected m_axis_ttl (a block design without udp_player's TTL
  # input) must hold the event FIFO, not drain it: tready defaults to 0
  # (the packager's AXI-Stream default is 1)
  if {$name eq "udp_streamer"} {
    set_property driver_value 0 [ipx::get_ports m_axis_ttl_tready -of_objects $core]
  }
  if {[lsearch -exact $want_if s_axi] >= 0} {
    set blk [get_property NAME [ipx::get_address_blocks -of_objects \
                 [ipx::get_memory_maps s_axi -of_objects $core]]]
    if {$blk ne "reg0"} { error "$name: s_axi address block '$blk', zcu216_uhd_v49.tcl uses reg0" }
  }

  ipx::create_xgui_files $core
  ipx::update_checksums $core
  ipx::check_integrity $core
  ipx::save_core $core
  puts "UHD_IP_PACKAGED [get_property VLNV $core] -> $root  interfaces {$got_if}"
  ipx::unload_core [get_property VLNV $core]
  close_project
  file delete -force $tmp
}
puts "UHD_IP_PACKAGE_PASS repo=$repo"
