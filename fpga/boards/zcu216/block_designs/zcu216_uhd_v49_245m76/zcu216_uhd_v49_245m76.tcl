################################################################
# zcu216_uhd_v49_245m76.tcl -- the ZCU216 as a UHD device over 100 GbE
# (uhd-rfsoc), 245.76 MHz clock family: the v49 block design for every
# channel count N = 1, 2, 4, 8, 16, factor F and sample rate fs.
#
# The clock tree differs from zcu216_uhd_v49 (the 250 MHz family): the
# LMK04828 feeds the LMX2594 245.76 MHz and the PL 122.88 MHz (PL_CLK, the
# MTS_clk_wiz input) with a 7.68 MHz SYSREF
# (rfsoc/rfsoc_lib/xrfclk/ZCU216/LMK04828_10.0_245.76_122.88_7.68.txt), and
# the LMX2594 gives the tiles their 491.52 MHz reference (v49_refclk;
# LMX2594_245.76_491.52.txt) for fs = 2457.6 MS/s. The daemon picks both register files from the
# build (its Refclk_Freq and its MTS_clk_wiz input frequency).
#
# Self-contained: this file and zcu216_uhd_v49_245m76.xdc in the same
# directory are the whole design. Sourced into a Vivado 2021.1 project for the ZCU216
# (xczu49dr-ffvf1760-2-e) whose IP repository path holds the packaged UHD
# cores user.org:uhd:*:1.0 (fpga/ip/repo/uhd_ip, `make -C fpga package` from
# fpga/ip/src/uhd_ip); everything else is Xilinx IP. The CMAC and its
# GT cannot sit in a block design: the RTL top that fpga/flow/build.tcl
# generates instantiates fpga/ip/src/cmac_100g next to it.
#
# Vivado release: the design is written for 2021.1 and names 2021.1's IP
# versions. fpga/flow/build.tcl also builds it with the other releases of
# fpga/flow/versions.txt (one per PYNQ version): its v49_vlnv maps every
# xilinx.com:ip VLNV below to that release's version. Sourced without the
# flow, the VLNVs are used as written and only 2021.1 is accepted.
#
# Parameters (Tcl globals, set before sourcing; fpga/flow/build.tcl sets them):
#   V49_NCH          channel count N: 1, 2, 4, 8 or 16 (required)
#   V49_FACTOR       RFDC converter factor F, a v49_geometry row of N
#                    (default: N's first row)
#   V49_FS           converter sample rate fs, MS/s (default 2457.6)
#   V49_DEFINE_ONLY  1: define the v49_* procs and return without building
# The block design is named zcu216_v49_<N>ch_qsfp.
#
# The design: the RFDC (rfdc, every ADC and DAC enabled, MTS), its clocking
# (MTS_block), the PS and its PL control smartconnect, and eth100g, the 100GbE
# data plane straight on the converter streams. For N > 1 the rfdc hierarchy
# combines its N ADC streams (axis_combiner, channel-major: channel c =
# S<c>_AXIS = tile c/4 block c%4) into rfdc/M_ADC_AXIS and splits
# rfdc/S_DAC_AXIS to the N DACs (axis_broadcaster, same order). eth100g sits
# on those two combined streams, exactly as for N = 1, with the ch_interleave
# IP re-ordering the 32-bit slots to/from the sample-major wire order:
#
#   rfdc/M_ADC_AXIS -> rx_beamformer -> adc_c2s (DIR 0) -> udp_streamer
#   udp_player      -> dac_s2c (DIR 1) -> tx_beamformer -> rfdc/S_DAC_AXIS
#
# Both beamformers (Protocol §11; IP user.org:uhd:
# {tx,rx}_beamformer:1.0, sources ip_design/uhd_ip/src) work on the
# channel-major beat, bypass by default:
#   tx_beamformer  channel 0 x w[c] to every DAC c. AXI-Lite 0x8006_0000.
#                  PIPE = 1 (pipelined math, 5-cycle latency) above a 150 MHz
#                  converter clock, 0 (beamformer_v1_0 unchanged, 3 cycles)
#                  otherwise: v49_geometry bf_pipe.
#   rx_beamformer  channel 0 = sat16(round(sum_c x_c w[c] >> (15+SHIFT))),
#                  channels 1..N-1 unchanged. AXI-Lite 0x8007_0000. Latency
#                  7 + log2(N) cycles.
# (N = 1: no interleave, no beamformers.) The interleave permutes whenever a beat holds more
# than one sample per channel (Data_Width 4 or 8 with N > 1); with one sample
# per channel per beat the two layouts coincide and it is wires. The cores'
# pass-through ports are tied off: udp_streamer m_axis_adc (a copy of the ADC
# stream) is unused with tready = 1, udp_player s_axis_dma (an alternative
# DAC source) is idle with tvalid = 0, so dac_src = 0 plays silence.
#
#   udp_streamer (ADC frames) + udp_player (ARP/status) -> axis_pkt_arb -> cmac_100g TX
#   cmac_100g RX -> udp_player (ARP requests, TX sample packets)
#
# Wire format and control: the Protocol (top AGENTS.md). Addresses (AXI-Lite, pl_clk0):
#   0x8002_0000  eth100g/udp_streamer   ADC -> UDP (map in udp_streamer.v)
#   0x8003_0000  eth100g/udp_player     UDP -> DAC, ARP, flow control (udp_player.v)
# udp_streamer, udp_player, axis_pkt_arb and ch_interleave are packaged IP
# (user.org:uhd:<core>:1.0) in fpga/ip/repo/uhd_ip; their sources, testbenches
# and packaging script are in fpga/ip/src/uhd_ip.
#   0x8004_0000  eth100g/cmac_gpio      ch1 = cmac ctl (out, default 0xF003: GT held
#                                        in reset), ch2 = cmac status (in); bits in
#                                        ip_design/cmac_100g/cmac_100g.v
#   0x8005_0000  eth100g/cmac_freq      ch1 = GT refclk kHz, ch2 = CMAC user clock kHz
#                                        (expect 156250 and 322266 once the 8A34001 runs)
#   0x8006_0000  eth100g/tx_beamformer  N >= 2 only: TX beamformer (Protocol §11)
#   0x8007_0000  eth100g/rx_beamformer  N >= 2 only: RX beamformer (Protocol §11)
# The CMAC and its split-quad GT wizard cannot live in the block design:
# neither cmac_usplus nor gtwizard_ultrascale may sit inside a module
# reference (filemgmt 56-181), and the GT sites the board needs are outside
# what the IP's "GT in core" can reach. So ip_design/cmac_100g/cmac_100g.v is instantiated in
# the RTL top (generated by v49_build.tcl's v49_gen_top from the BD wrapper) and the BD exports:
#   cmac_usr_clk / cmac_usr_rstn   CMAC user clock and reset (in)
#   cmac_tx / cmac_rx              512-bit AXIS to / from the CMAC
#   cmac_ctl / cmac_status         the GPIO words (bits in cmac_100g.v)
#   cmac_init_clk                  pl_clk0, the CMAC init/DRP clock (out)
#
# Clocks: adc_clk = dac_adc_clk (converter AXIS, fs/F/(DW/2): v49_geometry), tx_clk = CMAC
# gt_txusrclk2 (322.265625 MHz, runs only once the 8A34001 refclk is valid),
# s_axi/init = pl_clk0 (100 MHz).
################################################################

namespace eval _tcl {
proc get_script_folder {} {
   set script_path [file normalize [info script]]
   set script_folder [file dirname $script_path]
   return $script_folder
}
}
variable script_folder
set script_folder [_tcl::get_script_folder]

# FPGA TX sample buffer of udp_player (URAM, 512-bit words): 32768 words =
# 2 MiB = 64 of the xczu49dr's 80 URAM288. META_DEPTH scales with it so the
# packet-count limit stays where the default sizing put it (any packet of
# >= 144 sc16 samples can fill the whole credit).
# XFER_DEPTH: the tx_clk -> converter-clock crossing FIFO (512 words).
# CHAIN_STAGES x CHAIN_DEPTH: udp_player's deep play-out chain of block-RAM
# FIFOs between the URAM and the crossing FIFO, in tx_clk. The host's credit
# still counts the URAM only, so the chain adds play-out buffer behind it. The
# Every build gets 8 x 4096 words = 2 MiB more (~576 of the 1080 BRAM36):
# 4 MiB in all, ~350 us at 96 Gb/s against host stalls instead of ~175 us.
# One 32768-deep crossing FIFO instead missed timing (its enables span ~576
# block RAMs: -1.1 ns at 300/322 MHz); small stages keep each one local. The
# chain runs on tx_clk (322 MHz), so the converter clock does not matter.
proc v49_tx_buffer {} {
  set chain 8
  return [dict create TX_BUF_WORDS 32768 META_DEPTH 4096 XFER_DEPTH 512 \
              CHAIN_STAGES $chain CHAIN_DEPTH 4096]
}

# ---- the low-rate chains (rates below the RFDC's F = 40; design
# fpga/ip/src/uhd_ip/AGENTS.md "Low-rate chains"). Every stage is a
# polyphase half-band: eth100g/rx_rate and tx_rate (fpga/ip/src/uhd_ip/src)
# around FIR Compiler cells rx_fir_<i>_<g> / tx_fir_<i>_<g> (stage i = 1
# next to the RFDC, instance g of G), the 32-tap odd branch of
# fpga/ip/src/uhd_ip/rate/rate_hb.coe. DEPTH (rx_rate, 0x8009_0000) picks the
# stage; 0 is the bit-exact bypass, the daemon sets k > 0 only at F = 40.
# rate_sr_cfg: verbatim in every design and in fpga/ip/src/uhd_ip/sim/rate_fir_ip.tcl.
proc rate_sr_cfg {p paths coe} {
  if {$paths < 1 || $paths > 16} { error "rate_sr_cfg: $paths paths (1..16)" }
  return [list \
    CONFIG.CoefficientSource Vector CONFIG.CoefficientVector $coe \
    CONFIG.Coefficient_Width 18 CONFIG.Coefficient_Sign Signed \
    CONFIG.Quantization Integer_Coefficients CONFIG.Coefficient_Fractional_Bits 0 \
    CONFIG.Coefficient_Structure Symmetric \
    CONFIG.Data_Width 16 CONFIG.Data_Fractional_Bits 0 CONFIG.Data_Sign Signed \
    CONFIG.Output_Rounding_Mode Full_Precision \
    CONFIG.Number_Channels 1 CONFIG.Number_Paths $paths \
    CONFIG.RateSpecification Frequency_Specification \
    CONFIG.Clock_Frequency 100 CONFIG.Sample_Frequency [expr {100.0 * $p}] \
    CONFIG.Filter_Type Single_Rate \
    CONFIG.Has_ARESETn true CONFIG.M_DATA_Has_TREADY true CONFIG.S_DATA_Has_FIFO true]
}
proc rate_odd_coe {file} {
  set f [open $file]; set l [split [string trim [read $f]] "\n"]; close $f
  if {[llength $l] != 63} { error "v49: $file has [llength $l] taps, the chains are built for 63" }
  set out {}
  for {set i 0} {$i < [llength $l]} {incr i 2} { lappend out [string trim [lindex $l $i]] }
  return [join $out ","]
}
proc v49_rate_coe_file {} {
  return [file normalize [file join $::script_folder .. .. .. .. ip src uhd_ip rate rate_hb.coe]]
}
# FIR instances per stage: FIR Compiler takes at most 16 paths (I and Q of a channel are 2)
proc v49_rate_groups {nch} { return [expr {2 * $nch > 16 ? 2 : 1}] }
# In the current (eth100g) instance: rx_rate, tx_rate and their FIR cells;
# the caller wires rx_rate/s_axis, rx_rate/m_axis, tx_rate/s_axis, tx_rate/m_axis.
proc create_hier_cell_rate {nch spc k} {
  set g [v49_rate_groups $nch]
  set paths [expr {2 * $nch / $g}]
  set coe [rate_odd_coe [v49_rate_coe_file]]
  foreach d {rx tx} {
    set c [create_bd_cell -type ip -vlnv user.org:uhd:${d}_rate:1.0 ${d}_rate]
    set_property -dict [list CONFIG.N_CH $nch CONFIG.SPC $spc CONFIG.K $k CONFIG.G $g] $c
    connect_bd_net [get_bd_pins adc_clk] [get_bd_pins ${d}_rate/aclk]
    connect_bd_net [get_bd_pins adc_aresetn] [get_bd_pins ${d}_rate/aresetn]
  }
  connect_bd_net [get_bd_pins rx_rate/depth_o] [get_bd_pins tx_rate/depth_i]
  set rst [list [get_bd_pins rx_rate/fir_aresetn_o] [get_bd_pins tx_rate/fir_aresetn_i]]
  set clk [list [get_bd_pins adc_clk]]
  for {set i 1} {$i <= $k} {incr i} {
    set p [expr {double($spc) / (1 << $i)}]
    for {set j 0} {$j < $g} {incr j} {
      foreach d {rx tx} {
        set f [create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:fir_compiler:7.2] ${d}_fir_${i}_$j]
        set_property -dict [rate_sr_cfg $p $paths $coe] $f
        connect_bd_intf_net [get_bd_intf_pins ${d}_rate/m_st${i}g$j] [get_bd_intf_pins ${d}_fir_${i}_$j/S_AXIS_DATA]
        connect_bd_intf_net [get_bd_intf_pins ${d}_fir_${i}_$j/M_AXIS_DATA] [get_bd_intf_pins ${d}_rate/s_st${i}g$j]
        lappend clk [get_bd_pins ${d}_fir_${i}_$j/aclk]
        lappend rst [get_bd_pins ${d}_fir_${i}_$j/aresetn]
      }
    }
  }
  connect_bd_net {*}$clk
  connect_bd_net {*}$rst
  create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_RATE
  connect_bd_intf_net [get_bd_intf_pins S_AXI_RATE] [get_bd_intf_pins rx_rate/s_axi]
  connect_bd_net [get_bd_pins s_axi_aclk]    [get_bd_pins rx_rate/s_axi_aclk]
  connect_bd_net [get_bd_pins s_axi_aresetn] [get_bd_pins rx_rate/s_axi_aresetn]
}

proc create_hier_cell_eth100g { parentCell nameHier {nch 1} {beat_w 128} {bf_pipe 0} {spc 4} {rate_k 5} } {
  set oldCurInst [current_bd_instance .]
  current_bd_instance [get_bd_cells $parentCell]
  set hier_obj [create_bd_cell -type hier $nameHier]
  current_bd_instance $hier_obj

  # ---- hierarchy pins
  create_bd_intf_pin -mode Slave  -vlnv xilinx.com:interface:axis_rtl:1.0 S_AXIS_ADC
  create_bd_intf_pin -mode Master -vlnv xilinx.com:interface:axis_rtl:1.0 M_AXIS_DAC
  create_bd_intf_pin -mode Slave  -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_STREAMER
  create_bd_intf_pin -mode Slave  -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_PLAYER
  create_bd_intf_pin -mode Slave  -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_GPIO
  create_bd_pin -dir I -type clk adc_clk
  create_bd_pin -dir I -type rst adc_aresetn
  create_bd_pin -dir I -type clk s_axi_aclk
  create_bd_pin -dir I -type rst s_axi_aresetn
  create_bd_intf_pin -mode Master -vlnv xilinx.com:interface:axis_rtl:1.0 M_AXIS_CMAC_TX
  create_bd_intf_pin -mode Slave  -vlnv xilinx.com:interface:axis_rtl:1.0 S_AXIS_CMAC_RX
  create_bd_pin -dir I -type clk usr_clk
  create_bd_pin -dir I -type rst usr_rstn
  create_bd_pin -dir O -from 31 -to 0 cmac_ctl
  create_bd_pin -dir I -from 31 -to 0 cmac_status
  create_bd_intf_pin -mode Slave  -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_FREQ
  create_bd_pin -dir I -from 31 -to 0 refclk_khz
  create_bd_pin -dir I -from 31 -to 0 usrclk_khz
  create_bd_pin -dir O -from 3 -to 0 sfp_tx_disable_b

  # ---- cells
  set us   [create_bd_cell -type ip -vlnv user.org:uhd:udp_streamer:1.0 udp_streamer]
  set up   [create_bd_cell -type ip -vlnv user.org:uhd:udp_player:1.0   udp_player]
  set arb  [create_bd_cell -type ip -vlnv user.org:uhd:axis_pkt_arb:1.0 axis_pkt_arb]
  set tb [v49_tx_buffer]
  set_property -dict [list CONFIG.TX_BUF_WORDS [dict get $tb TX_BUF_WORDS] \
                           CONFIG.META_DEPTH   [dict get $tb META_DEPTH] \
                           CONFIG.XFER_DEPTH   [dict get $tb XFER_DEPTH] \
                           CONFIG.CHAIN_STAGES [dict get $tb CHAIN_STAGES] \
                           CONFIG.CHAIN_DEPTH  [dict get $tb CHAIN_DEPTH]] $up

  set gpio [create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:axi_gpio:2.0] cmac_gpio]
  set_property -dict [list \
    CONFIG.C_IS_DUAL {1} \
    CONFIG.C_GPIO_WIDTH {32} CONFIG.C_ALL_OUTPUTS {1} CONFIG.C_DOUT_DEFAULT {0x0000F003} \
    CONFIG.C_GPIO2_WIDTH {32} CONFIG.C_ALL_INPUTS_2 {1} \
  ] $gpio

  # Measured GT refclk / CMAC user clock (kHz): ch1 refclk, ch2 usr_clk
  set fgpio [create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:axi_gpio:2.0] cmac_freq]
  set_property -dict [list CONFIG.C_IS_DUAL {1} CONFIG.C_GPIO_WIDTH {32} CONFIG.C_ALL_INPUTS {1} \
    CONFIG.C_GPIO2_WIDTH {32} CONFIG.C_ALL_INPUTS_2 {1}] $fgpio
  connect_bd_intf_net [get_bd_intf_pins S_AXI_FREQ] [get_bd_intf_pins cmac_freq/S_AXI]
  connect_bd_net [get_bd_pins refclk_khz] [get_bd_pins cmac_freq/gpio_io_i]
  connect_bd_net [get_bd_pins usrclk_khz] [get_bd_pins cmac_freq/gpio2_io_i]

  # zSFP28 TX_DISABLE_B: high = transmitter enabled (a passive DAC ignores it)
  set sfp_en [create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:xlconstant:1.1] sfp_tx_en]
  set_property -dict [list CONFIG.CONST_WIDTH {4} CONFIG.CONST_VAL {15}] $sfp_en

  # ---- streams: the low-rate chains at the converter edges
  #   S_AXIS_ADC -> rx_rate -> (rx_beamformer -> adc_c2s ->) udp_streamer
  #   udp_player -> (dac_s2c -> tx_beamformer ->) tx_slice -> tx_rate -> M_AXIS_DAC
  create_hier_cell_rate $nch $spc $rate_k
  connect_bd_intf_net [get_bd_intf_pins S_AXIS_ADC] [get_bd_intf_pins rx_rate/s_axis]
  connect_bd_intf_net [get_bd_intf_pins tx_rate/m_axis] [get_bd_intf_pins M_AXIS_DAC]
  # tx_slice: a fully registered slice in front of tx_rate, so the TX source's
  # tready is a register again (tx_rate's s_axis_tready is combinational: at
  # depth 0 the DAC's, else its unpacker's). Without it the 4ch fs 2500
  # template missed by 0.022 ns on tx_beamformer's clock-enable fan-out. One
  # constant cycle of TX latency at every rate.
  set tsl [create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:axis_register_slice:1.1] tx_slice]
  connect_bd_net [get_bd_pins adc_clk] [get_bd_pins tx_slice/aclk]
  connect_bd_net [get_bd_pins adc_aresetn] [get_bd_pins tx_slice/aresetn]
  connect_bd_intf_net [get_bd_intf_pins tx_slice/M_AXIS] [get_bd_intf_pins tx_rate/s_axis]
  # beat width of the combined converter stream (Protocol §9)
  set_property CONFIG.S_WIDTH $beat_w [get_bd_cells udp_streamer]
  set_property CONFIG.M_WIDTH $beat_w [get_bd_cells udp_player]
  if {$nch == 1} {
    connect_bd_intf_net [get_bd_intf_pins rx_rate/m_axis] [get_bd_intf_pins udp_streamer/s_axis]
    connect_bd_intf_net [get_bd_intf_pins udp_player/m_axis_dac] [get_bd_intf_pins tx_slice/S_AXIS]
  } else {
    # channel-major (rfdc combiner/broadcaster) <-> sample-major
    # (udp_streamer / udp_player, the wire order)
    foreach {name dir} {adc_c2s 0 dac_s2c 1} {
      set c [create_bd_cell -type ip -vlnv user.org:uhd:ch_interleave:1.0 $name]
      set_property -dict [list CONFIG.N_CH $nch CONFIG.BEAT_W $beat_w CONFIG.DIR $dir] $c
      connect_bd_net [get_bd_pins adc_clk] [get_bd_pins $name/aclk]
    }
    # RX beamformer on the channel-major beat, between the ADC combiner and
    # the interleave
    create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_RBF
    set rbf [create_bd_cell -type ip -vlnv user.org:uhd:rx_beamformer:1.0 rx_beamformer]
    set_property -dict [list CONFIG.N_CH $nch CONFIG.BEAT_W $beat_w] $rbf
    connect_bd_intf_net [get_bd_intf_pins rx_rate/m_axis]        [get_bd_intf_pins rx_beamformer/s_axis]
    connect_bd_intf_net [get_bd_intf_pins rx_beamformer/m_axis]  [get_bd_intf_pins adc_c2s/s_axis]
    connect_bd_intf_net [get_bd_intf_pins S_AXI_RBF]             [get_bd_intf_pins rx_beamformer/s_axi]
    connect_bd_net [get_bd_pins adc_clk]       [get_bd_pins rx_beamformer/aclk]
    connect_bd_net [get_bd_pins adc_aresetn]   [get_bd_pins rx_beamformer/aresetn]
    connect_bd_net [get_bd_pins s_axi_aclk]    [get_bd_pins rx_beamformer/s_axi_aclk]
    connect_bd_net [get_bd_pins s_axi_aresetn] [get_bd_pins rx_beamformer/s_axi_aresetn]
    connect_bd_intf_net [get_bd_intf_pins adc_c2s/m_axis]        [get_bd_intf_pins udp_streamer/s_axis]
    connect_bd_intf_net [get_bd_intf_pins udp_player/m_axis_dac] [get_bd_intf_pins dac_s2c/s_axis]
    # TX beamformer on the channel-major beat, between the player and the
    # DAC broadcaster
    create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_BF
    set bf [create_bd_cell -type ip -vlnv user.org:uhd:tx_beamformer:1.0 tx_beamformer]
    set_property -dict [list CONFIG.N_CH $nch CONFIG.BEAT_W $beat_w CONFIG.PIPE $bf_pipe] $bf
    connect_bd_intf_net [get_bd_intf_pins dac_s2c/m_axis]        [get_bd_intf_pins tx_beamformer/s_axis]
    connect_bd_intf_net [get_bd_intf_pins tx_beamformer/m_axis]  [get_bd_intf_pins tx_slice/S_AXIS]
    connect_bd_intf_net [get_bd_intf_pins S_AXI_BF]              [get_bd_intf_pins tx_beamformer/s_axi]
    connect_bd_net [get_bd_pins adc_clk]       [get_bd_pins tx_beamformer/aclk]
    connect_bd_net [get_bd_pins adc_aresetn]   [get_bd_pins tx_beamformer/aresetn]
    connect_bd_net [get_bd_pins s_axi_aclk]    [get_bd_pins tx_beamformer/s_axi_aclk]
    connect_bd_net [get_bd_pins s_axi_aresetn] [get_bd_pins tx_beamformer/s_axi_aresetn]
  }
  # pass-through ports unused: no ADC copy sink, no alternative DAC source
  set one [create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:xlconstant:1.1] adc_tready_one]
  set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {1}] $one
  set zero [create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:xlconstant:1.1] dma_tvalid_zero]
  set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {0}] $zero
  connect_bd_net [get_bd_pins adc_tready_one/dout]  [get_bd_pins udp_streamer/m_axis_adc_tready]
  connect_bd_net [get_bd_pins dma_tvalid_zero/dout] [get_bd_pins udp_player/s_axis_dma_tvalid]
  connect_bd_intf_net [get_bd_intf_pins udp_streamer/m_axis] [get_bd_intf_pins axis_pkt_arb/s0_axis]
  connect_bd_intf_net [get_bd_intf_pins udp_player/m_axis_ctl] [get_bd_intf_pins axis_pkt_arb/s1_axis]
  connect_bd_intf_net [get_bd_intf_pins axis_pkt_arb/m_axis] [get_bd_intf_pins M_AXIS_CMAC_TX]
  connect_bd_intf_net [get_bd_intf_pins S_AXIS_CMAC_RX] [get_bd_intf_pins udp_player/s_axis_rx]
  connect_bd_intf_net [get_bd_intf_pins S_AXI_STREAMER] [get_bd_intf_pins udp_streamer/s_axi]
  connect_bd_intf_net [get_bd_intf_pins S_AXI_PLAYER]   [get_bd_intf_pins udp_player/s_axi]
  connect_bd_intf_net [get_bd_intf_pins S_AXI_GPIO]     [get_bd_intf_pins cmac_gpio/S_AXI]

  # ---- clocks and resets
  connect_bd_net [get_bd_pins adc_clk] [get_bd_pins udp_streamer/adc_clk] [get_bd_pins udp_player/adc_clk]
  connect_bd_net [get_bd_pins adc_aresetn] [get_bd_pins udp_streamer/adc_aresetn] [get_bd_pins udp_player/adc_aresetn]
  connect_bd_net [get_bd_pins s_axi_aclk] [get_bd_pins udp_streamer/s_axi_aclk] [get_bd_pins udp_player/s_axi_aclk] \
                 [get_bd_pins cmac_gpio/s_axi_aclk] [get_bd_pins cmac_freq/s_axi_aclk]
  connect_bd_net [get_bd_pins s_axi_aresetn] [get_bd_pins udp_streamer/s_axi_aresetn] [get_bd_pins udp_player/s_axi_aresetn] \
                 [get_bd_pins cmac_gpio/s_axi_aresetn] [get_bd_pins cmac_freq/s_axi_aresetn]
  connect_bd_net [get_bd_pins usr_clk] [get_bd_pins udp_streamer/tx_clk] [get_bd_pins udp_player/tx_clk] \
                 [get_bd_pins axis_pkt_arb/clk]
  connect_bd_net [get_bd_pins usr_rstn] [get_bd_pins udp_streamer/tx_aresetn] [get_bd_pins udp_player/tx_aresetn] \
                 [get_bd_pins axis_pkt_arb/aresetn]

  # ---- shared time base, CMAC control/status
  connect_bd_net [get_bd_pins udp_streamer/adc_time] [get_bd_pins udp_player/adc_time]
  connect_bd_net [get_bd_pins udp_streamer/adc_tick] [get_bd_pins udp_player/adc_tick]
  connect_bd_net [get_bd_pins cmac_gpio/gpio_io_o] [get_bd_pins cmac_ctl]
  connect_bd_net [get_bd_pins cmac_status] [get_bd_pins cmac_gpio/gpio2_io_i]
  set aligned [create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:xlslice:1.0] cmac_aligned]
  set_property -dict [list CONFIG.DIN_WIDTH {32} CONFIG.DIN_FROM {0} CONFIG.DIN_TO {0}] $aligned
  set txen [create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:xlslice:1.0] cmac_txen]
  set_property -dict [list CONFIG.DIN_WIDTH {32} CONFIG.DIN_FROM {27} CONFIG.DIN_TO {27}] $txen
  connect_bd_net [get_bd_pins cmac_status] [get_bd_pins cmac_aligned/Din] [get_bd_pins cmac_txen/Din]
  connect_bd_net [get_bd_pins cmac_aligned/Dout] [get_bd_pins udp_streamer/cmac_rx_aligned]
  connect_bd_net [get_bd_pins cmac_txen/Dout] [get_bd_pins udp_streamer/cmac_tx_ready]

  # ---- SFP sideband
  connect_bd_net [get_bd_pins sfp_tx_disable_b] [get_bd_pins sfp_tx_en/dout]

  current_bd_instance $oldCurInst
}

# The eth100g AXI-Lite slaves, in the order they follow the four base
# masters on axi_interconnect_pl (and the address map: 0x8002_0000 ..)
proc v49_eth100g_slaves {nch} {
  set s {S_AXI_STREAMER S_AXI_PLAYER S_AXI_GPIO S_AXI_FREQ}
  if {$nch > 1} { lappend s S_AXI_BF S_AXI_RBF }
  lappend s S_AXI_RATE
  return $s
}

# Converter geometry per channel count N (Protocol §9).
# The factor F is a BLOCK DESIGN parameter (never a run-time one), set on
# EVERY ADC and DAC tile and slice, and
#     Fabric_Freq = fs / F / (Data_Width / 2)  ==  MTS_clk_wiz clk_out1,
# the converter AXIS clock of the whole design. Data_Width counts 16-bit words
# per channel per beat (2 = one complex sample); beat_w = N x 16 x Data_Width
# is the combined width of rfdc/M_ADC_AXIS and rfdc/S_DAC_AXIS (N channels
# side by side, channel-major) and the S_WIDTH / M_WIDTH of udp_streamer /
# udp_player. ADC and DAC sample at fs = 2457.6 MS/s (LMX2594 from a 245.76
# MHz reference; PL_CLK 122.88 MHz, SYSREF 7.68 MHz).
#
# One family: each channel count's template is its highest rate whose
# stream fits the 100G link in SOME wire format (Protocol §10), at a 512-bit
# (or narrower) beat, so that every format can be converted; the daemon
# retunes it at run time to every lower Gen3 factor (Protocol §8). Which
# formats a rate carries is the daemon's link check: at 4 channels F2 (1228.8
# MS/s) streams sc8 only, F3 sc8 / sc12, F4 and below sc16 too.
#
#   N   fs      F (template first)                 DW  beat   fabric = fs/F/(DW/2)
#   1  2457.6  2 3 4 5 6 8 10 12 16 20 24 40        8  128 b  307.2 .. 15.36 MHz
#   2  2457.6  2 3 4 5 6 8 10 12 16 20 24 40        8  256 b  307.2 .. 15.36 MHz
#   4  2457.6  2 3 4 5 6 8 10 12 16 20 24 40        8  512 b  307.2 .. 15.36 MHz
#   8  2457.6  4 5 6 8 10 12 16 20 24 40            4  512 b  307.2 .. 30.72 MHz
#  16  2457.6  8 10 12 16 20 24 40                  2  512 b  307.2 .. 61.44 MHz
#
# Per-channel rate at the template: 1228.8 MS/s at 1, 2 and 4 channels, 614.4
# at 8, 307.2 at 16. The largest sc16 rate is 1228.8 MS/s at 1 and 2 channels,
# 614.4 / 307.2 / 153.6 MS/s at 4 / 8 / 16 (2.46 GS/s, 79 Gb/s). Every row is
# also a fixed build. v49_build.tcl names a build
# zcu216_v49_<N>ch_qsfp_f<F>_fs<fs> with the decimal point of fs as p
# (_fs2457p6) and runs from LMX2594_245.76_491.52.txt (v49_refclk).
#
# TICK_STEP 1 on every build: one tick is one 32-bit slot time, tick_rate =
# N x per-channel rate (udp_streamer aligns times to whole beats with a mask,
# so TICK_STEP must be a power of two; the old 1-channel rule F/2 would
# exclude factors 6 10 12 20 24 40).
# The converter sample rate fs (MS/s, ADC = DAC, every tile): V49_FS, set by
# fpga/flow/build.tcl, 2457.6 by default. Each design Tcl writes it into its
# rfdc creation dict.
# The tile clock: ONE reference for every ADC and DAC tile. DAC tile 1 (229), the
# entry tile, takes the LMX2594's v49_refclk MHz (dac1_clk) and forwards it to the
# other seven tiles; each tile's PLL makes fs from it (PG269 "PLL Reference
# Clock Forwarding (Gen 3/DFE)": a group with RF-ADC and RF-DAC tiles is
# sourced by an RF-DAC tile). fs itself cannot be forwarded like this: with the
# PLLs bypassed RF-ADC tiles 0 and 1 take no clock from an RF-DAC tile.
# adc1_clk is not used. The reference is 491.52 MHz for fs 2457.6 / 4915.2:
# an integer multiple to fs, and an integer-N LMX2594 plan.
# Clock_Source: ADC tile t is t, DAC tile t is 4 + t.
proc v49_refclk {} {
  return 491.52
}
proc v49_fs {} {
  expr {[info exists ::V49_FS] ? double($::V49_FS) : 2457.6}
}

proc v49_geometry {nch {F ""}} {
  # N -> list of {F Data_Width}, default first
  set rows [dict create \
    1  {{2 8} {3 8} {4 8} {5 8} {6 8} {8 8} {10 8} {12 8} {16 8} {20 8} {24 8} {40 8}} \
    2  {{2 8} {3 8} {4 8} {5 8} {6 8} {8 8} {10 8} {12 8} {16 8} {20 8} {24 8} {40 8}} \
    4  {{2 8} {3 8} {4 8} {5 8} {6 8} {8 8} {10 8} {12 8} {16 8} {20 8} {24 8} {40 8}} \
    8  {{4 4} {5 4} {6 4} {8 4} {10 4} {12 4} {16 4} {20 4} {24 4} {40 4}} \
    16 {{8 2} {10 2} {12 2} {16 2} {20 2} {24 2} {40 2}} ]
  set fs [v49_fs]
  if {![dict exists $rows $nch]} { error "v49: no geometry for $nch channels (1, 2, 4, 8, 16)" }
  set row ""
  set factors {}
  foreach r [dict get $rows $nch] {
    lappend factors [lindex $r 0]
    if {$row eq "" && ($F eq "" || [lindex $r 0] == $F)} { set row $r }
  }
  if {$row eq ""} { error "v49: $nch channels is built at factor [join $factors {, }] only, not $F" }
  lassign $row F dw
  set beat [expr {$nch * 16 * $dw}]
  # at most 512 bits: every wire format converts (Protocol §10)
  if {$beat != 128 && $beat != 256 && $beat != 512} { error "v49: N=$nch Data_Width $dw gives a $beat-bit beat (128, 256 or 512)" }
  set fab [expr {$fs / $F / ($dw / 2)}]
  # 312.5 MHz: the fastest converter clock the v49 data path is timed at
  # (the templates here run at 307.2)
  if {$fab > 312.5} { error "v49: N=$nch F=$F Data_Width $dw at $fs MS/s needs a $fab MHz fabric (max 312.5)" }
  set ts 1
  # tx_beamformer PIPE (N >= 2): the beamformer IP as-is (3-cycle latency)
  # meets 150 MHz but not 300 MHz (-0.42 ns routed); PIPE = 1 is the same
  # math pipelined into the DSPs (5 cycles), used above 150 MHz
  set pipe [expr {$fab > 150.0 ? 1 : 0}]
  # the low-rate chains (create_hier_cell_rate): 5 stages below F = 40, at
  # spc samples per channel per beat
  return [dict create rate_k 5 spc [expr {$dw / 2}] F $F dw $dw beat_w $beat fabric $fab tick_step $ts bf_pipe $pipe fs $fs]
}

# The 16 converter positions of the ZU49DR, tile t block b as "tb", in
# channel order: channel c is tile c/4 block c%4.
proc v49_tile_blocks {} {
  set l {}
  for {set t 0} {$t < 4} {incr t} { for {set b 0} {$b < 4} {incr b} { lappend l $t$b } }
  return $l
}

# The clk_wiz solver only approximates some fabric frequencies of the rate
# ladder (e.g. 2500/24 MHz -> 104.132), and the converter
# AXIS clock must equal Fabric_Freq. An MMCM gets every ladder frequency
# exactly from the 122.88 MHz input: VCO = 122.88 x M / D, f = VCO / O with M and
# the CLKOUT0 divide O in 1/8 steps, VCO 800..1600 MHz, PFD >= 10 MHz. When
# the solver misses (> 1 kHz), write the first exact solution as an override.
proc v49_clk_exact {fout} {
  set cw [get_bd_cells MTS_block/MTS_clk_wiz]
  set got [expr {[get_property CONFIG.FREQ_HZ [get_bd_pins $cw/clk_out1]] / 1e6}]
  if {abs($got - $fout) <= 0.001} return
  set fin [get_property CONFIG.PRIM_IN_FREQ $cw]
  for {set d 1} {$d <= 30 && $fin / $d >= 10.0} {incr d} {
    for {set o8 8} {$o8 <= 1024} {incr o8} {
      set vco [expr {$fout * $o8 / 8.0}]
      if {$vco < 800.0 || $vco > 1600.0} continue
      set m8 [expr {$vco * $d * 8.0 / $fin}]
      if {abs($m8 - round($m8)) > 1e-6 || $m8 < 16 || $m8 > 1024} continue
      set m [format %.3f [expr {round($m8) / 8.0}]]
      set o [format %.3f [expr {$o8 / 8.0}]]
      set_property -dict [list CONFIG.OVERRIDE_MMCM {true} CONFIG.MMCM_DIVCLK_DIVIDE $d \
          CONFIG.MMCM_CLKFBOUT_MULT_F $m CONFIG.MMCM_CLKOUT0_DIVIDE_F $o] $cw
      set got [expr {[get_property CONFIG.FREQ_HZ [get_bd_pins $cw/clk_out1]] / 1e6}]
      puts "V49_CLK exact $fout MHz: D $d M $m O $o (VCO $vco MHz) -> clk_out1 $got MHz"
      return
    }
  }
  error "v49: no exact MMCM setting for $fout MHz from $fin MHz"
}

# Write the build's geometry (v49_geometry N F) into the block design: the
# converter AXIS clock (MTS_clk_wiz clk_out1 = Fabric_Freq), factor F and
# Data_Width on EVERY ADC and DAC tile and slice (the factor is a block-design
# parameter, never a run-time one), TICK_STEP of the eth100g cores and, for
# N > 1, the combiner / broadcaster widths. The sample rate fs itself is set
# when the RFDC is created (create_hier_cell_rfdc): the RFDC forwards the tile
# reference from DAC tile 1 (DAC1_Clock_Dist = 1), and rewriting Sampling_Rate /
# Refclk_Freq afterwards detaches the other tiles from it (BD 41-758, clock
# pins with no source).
proc v49_apply_geometry {nch F} {
  set g [v49_geometry $nch $F]
  dict with g {}
  puts "V49_GEOMETRY N=$nch fs $fs MS/s factor $F Data_Width $dw -> [expr {$fs / $F}] MS/s per channel,\
        fabric $fabric MHz, beat $beat_w b, TICK_STEP $tick_step"
  set_property -dict [list CONFIG.CLKOUT1_REQUESTED_OUT_FREQ [format %g $fabric]] \
      [get_bd_cells MTS_block/MTS_clk_wiz]
  v49_clk_exact $fabric
  set rfdc [get_bd_cells rfdc/usp_rf_data_converter]
  for {set t 0} {$t < 4} {incr t} {
    foreach k {ADC DAC} {
      set sr [get_property CONFIG.${k}${t}_Sampling_Rate $rfdc]
      if {abs($sr - $fs / 1000.0) > 1e-6} { error "v49: ${k}${t}_Sampling_Rate is $sr GS/s, expected [expr {$fs / 1000.0}]" }
    }
  }
  set cfg {}
  for {set t 0} {$t < 4} {incr t} {
    for {set b 0} {$b < 4} {incr b} {
      lappend cfg CONFIG.ADC_Decimation_Mode${t}${b} $F
      lappend cfg CONFIG.DAC_Interpolation_Mode${t}${b} $F
      lappend cfg CONFIG.ADC_Data_Width${t}${b} $dw
      lappend cfg CONFIG.DAC_Data_Width${t}${b} $dw
    }
    # re-asserted in the SAME dict: writing a converter mode makes the IP
    # recompute dependents and drop MTS back to false
    lappend cfg CONFIG.ADC${t}_Multi_Tile_Sync {true}
    lappend cfg CONFIG.DAC${t}_Multi_Tile_Sync {true}
  }
  set_property -dict $cfg $rfdc
  foreach c {eth100g/udp_streamer eth100g/udp_player} {
    set_property CONFIG.TICK_STEP $tick_step [get_bd_cells $c]
  }
  if {$nch > 1} { v49_converter_streams $nch $beat_w }
  set_property USER_COMMENTS.comment_1 "[current_bd_design] (v49, fpga/flow/build.tcl)
- $nch DACs + $nch ADCs @ [format %g [expr {$fs / 1000.0}]] GSPS, factor $F, Data_Width $dw -> [format %g [expr {$fs / $F}]] MS/s per channel
- converter AXIS [format %g $fabric] MHz, combined beat $beat_w b
- 100GbE UHD data plane: eth100g (udp_streamer, udp_player, axis_pkt_arb)" [current_bd_design]
}

# The rfdc hierarchy's N-channel axis_combiner (ADC) and axis_broadcaster
# (DAC), set from the geometry: channel c is combiner S<c> / broadcaster M<c>
# = tile c/4 block c%4 (create_hier_cell_rfdc, checked by verify_rate_variant)
# and occupies bits [c*W +: W] of the beat, W = beat_w/N. The combiner's
# widths follow the RFDC's Data_Width by propagation; the broadcaster's are
# written (only the values that differ).
proc v49_converter_streams {nch beat_w} {
  lassign [v49_stream_cells] comb bcst
  set w [expr {$beat_w / $nch}]
  if {[get_property CONFIG.NUM_SI $comb] != $nch} { set_property CONFIG.NUM_SI $nch $comb }
  set want [list CONFIG.NUM_MI $nch CONFIG.S_TDATA_NUM_BYTES [expr {$beat_w / 8}] \
                 CONFIG.M_TDATA_NUM_BYTES [expr {$w / 8}]]
  for {set c 0} {$c < $nch} {incr c} {
    lappend want CONFIG.M[format %02d $c]_TDATA_REMAP "tdata\[[expr {($c + 1) * $w - 1}]:[expr {$c * $w}]\]"
  }
  set cfg {}
  foreach {k v} $want {
    if {[get_property $k $bcst] ne $v} { lappend cfg $k $v }
  }
  if {[llength $cfg]} {
    puts "V49_GEOMETRY $bcst: $cfg"
    set_property -dict $cfg $bcst
  }
}

proc v49_stream_cells {} {
  set comb [get_bd_cells -filter {VLNV =~ "*axis_combiner*"} rfdc/*]
  set bcst [get_bd_cells -filter {VLNV =~ "*axis_broadcaster*"} rfdc/*]
  if {[llength $comb] != 1 || [llength $bcst] != 1} { error "v49: expected one combiner and one broadcaster in rfdc, got '$comb' '$bcst'" }
  return [list $comb $bcst]
}

# Errors on any mismatch between the compiled block design and v49_geometry:
# factor and Data_Width on EVERY enabled ADC and DAC slice, MTS and sampling
# rate on every tile, Fabric_Freq on every tile, the relation
# Fabric_Freq = fs/F/(Data_Width/2), the clock the BD propagates from
# MTS_clk_wiz, the combined stream widths, the eth100g widths/TICK_STEP/TX
# buffer, the eth100g pass-through tie-offs, the PS address map and,
# for N > 1, the combiner/broadcaster widths, that their port c is tile c/4
# block c%4 at bits [c*W +: W], and the ch_interleave N_CH/BEAT_W/DIR.
proc verify_rate_variant {F {nch 1}} {
  set g [v49_geometry $nch $F]
  dict with g {}
  set rfdc [get_bd_cells rfdc/usp_rf_data_converter]
  set nslice 0
  for {set t 0} {$t < 4} {incr t} {
    for {set b 0} {$b < 4} {incr b} {
      foreach {k mode} {ADC Decimation DAC Interpolation} {
        set used [expr {$t * 4 + $b < $nch}]
        set en [get_property CONFIG.${k}_Slice${t}${b}_Enable $rfdc]
        if {$used && $en ne "true"} { error "v49: channel [expr {$t*4+$b}] needs ${k} tile $t slice $b, which is disabled" }
        if {$en ne "true"} continue
        incr nslice
        set v [get_property CONFIG.${k}_${mode}_Mode${t}${b} $rfdc]
        if {$v ne $F} { error "v49: ${k}_${mode}_Mode${t}${b} is '$v', expected $F on every tile and slice" }
        set v [get_property CONFIG.${k}_Data_Width${t}${b} $rfdc]
        if {$v ne $dw} { error "v49: ${k}_Data_Width${t}${b} is '$v', expected $dw on every tile and slice" }
      }
    }
    foreach k {ADC DAC} {
      if {[get_property CONFIG.${k}${t}_Enable $rfdc] != 1} continue
      if {[get_property CONFIG.${k}${t}_Multi_Tile_Sync $rfdc] ne "true"} { error "v49: ${k}${t}_Multi_Tile_Sync dropped to false" }
      set sr [get_property CONFIG.${k}${t}_Sampling_Rate $rfdc]
      if {abs($sr - $fs / 1000.0) > 1e-6} { error "v49: ${k}${t}_Sampling_Rate is $sr GS/s, expected [expr {$fs / 1000.0}]" }
      set rc [get_property CONFIG.${k}${t}_Refclk_Freq $rfdc]
      if {[get_property CONFIG.${k}${t}_PLL_Enable $rfdc] ne "true"} { error "v49: the ${k}${t} tile PLL is bypassed (it makes fs from the shared reference)" }
      if {abs($rc - [v49_refclk]) > 1e-3} { error "v49: ${k}${t}_Refclk_Freq is $rc MHz, expected [v49_refclk]" }
      if {[get_property CONFIG.${k}${t}_Clock_Source $rfdc] != 5} { error "v49: ${k}${t}_Clock_Source is [get_property CONFIG.${k}${t}_Clock_Source $rfdc], expected 5 (DAC tile 1)" }
      set v [get_property CONFIG.${k}${t}_Fabric_Freq $rfdc]
      if {abs($v - $fabric) > 0.01} { error "v49: ${k}${t}_Fabric_Freq is $v MHz, expected $fabric" }
      set rel [expr {$sr * 1000.0 / $F / ($dw / 2)}]
      if {abs($v - $rel) > 0.01} { error "v49: ${k}${t}_Fabric_Freq $v != fs/F/(Data_Width/2) = $rel" }
    }
  }
  # the frequency the BD propagates to every converter-clock consumer
  set hz [get_property CONFIG.FREQ_HZ [get_bd_pins MTS_block/MTS_clk_wiz/clk_out1]]
  set clk [expr {$hz / 1e6}]
  if {abs($clk - $fabric) > 0.01} { error "v49: MTS_clk_wiz clk_out1 is $clk MHz, expected $fabric" }
  if {[get_property CONFIG.USE_DYN_RECONFIG [get_bd_cells MTS_block/MTS_clk_wiz]] ne "true"} { error "v49: MTS_clk_wiz has no dynamic reconfiguration (run-time rate change)" }
  foreach pin {rfdc/M_ADC_AXIS rfdc/S_DAC_AXIS} {
    set nb [get_property CONFIG.TDATA_NUM_BYTES [get_bd_intf_pins $pin]]
    if {$nb ne "" && $nb * 8 != $beat_w} { error "v49: $pin is [expr {$nb*8}] bits, expected $beat_w" }
  }
  foreach {c p} {eth100g/udp_streamer S_WIDTH eth100g/udp_player M_WIDTH} {
    set v [get_property CONFIG.TICK_STEP [get_bd_cells $c]]
    if {$v != $tick_step} { error "v49: $c TICK_STEP is $v, expected $tick_step" }
    set v [get_property CONFIG.$p [get_bd_cells $c]]
    if {$v != $beat_w} { error "v49: $c $p is $v, expected $beat_w" }
  }
  # every converter-side stream at the beat width: the RFDC's combined
  # streams and the eth100g ends of them
  foreach pin {eth100g/udp_streamer/s_axis eth100g/udp_player/m_axis_dac} {
    set nb [get_property CONFIG.TDATA_NUM_BYTES [get_bd_intf_pins $pin]]
    if {$nb * 8 != $beat_w} { error "v49: $pin is [expr {$nb*8}] bits, expected $beat_w" }
  }
  set tbuf [v49_tx_buffer]
  foreach k {TX_BUF_WORDS META_DEPTH XFER_DEPTH CHAIN_STAGES CHAIN_DEPTH} {
    set v [get_property CONFIG.$k [get_bd_cells eth100g/udp_player]]
    if {$v != [dict get $tbuf $k]} { error "v49: eth100g/udp_player $k is $v, expected [dict get $tbuf $k]" }
  }
  # the eth100g pass-through ports: tied off, unconnected
  foreach {pin val} {eth100g/udp_streamer/m_axis_adc_tready 1 eth100g/udp_player/s_axis_dma_tvalid 0} {
    set src [get_bd_pins -of_objects [get_bd_nets -of_objects [get_bd_pins $pin]] -filter {DIR == O}]
    if {[llength $src] != 1 || [get_property CONFIG.CONST_VAL [get_bd_cells -of_objects $src]] != $val} { error "v49: $pin is not tied to $val" }
  }
  foreach pin {eth100g/udp_streamer/m_axis_adc eth100g/udp_player/s_axis_dma} {
    if {[get_bd_intf_nets -quiet -of_objects [get_bd_intf_pins $pin]] ne ""} { error "v49: $pin is connected" }
  }
  # TX beamformer: N >= 2 only, on the channel-major beat between dac_s2c and
  # the DAC broadcaster, sized to the row
  set bf [get_bd_cells -quiet eth100g/tx_beamformer]
  if {$nch == 1} {
    if {$bf ne ""} { error "v49: the 1-channel build has a tx_beamformer" }
  } else {
    if {$bf eq ""} { error "v49: eth100g/tx_beamformer is missing" }
    foreach {k v} [list N_CH $nch BEAT_W $beat_w PIPE $bf_pipe] {
      if {[get_property CONFIG.$k $bf] != $v} { error "v49: $bf $k is [get_property CONFIG.$k $bf], expected $v" }
    }
    # (eth100g/M_AXIS_DAC is the hierarchy pin: compare with its inside net)
    foreach {a z bt} {eth100g/dac_s2c/m_axis eth100g/tx_beamformer/s_axis upper
                      eth100g/tx_beamformer/m_axis eth100g/tx_slice/S_AXIS upper} {
      set na [get_bd_intf_nets -quiet -of_objects [get_bd_intf_pins $a]]
      set nz [get_bd_intf_nets -quiet -boundary_type $bt -of_objects [get_bd_intf_pins $z]]
      if {$na eq "" || $na ne $nz} { error "v49: $a is not wired to $z ('$na' '$nz')" }
    }
    foreach {pin bits} [list eth100g/tx_beamformer/s_axis $beat_w eth100g/tx_beamformer/m_axis $beat_w] {
      set nb [get_property CONFIG.TDATA_NUM_BYTES [get_bd_intf_pins $pin]]
      if {$nb * 8 != $bits} { error "v49: $pin is [expr {$nb*8}] bits, expected $bits" }
    }
  }
  # RX beamformer: N >= 2 only, between the ADC combiner (eth100g/S_AXIS_ADC)
  # and adc_c2s, sized to the row
  set rbf [get_bd_cells -quiet eth100g/rx_beamformer]
  if {$nch == 1} {
    if {$rbf ne ""} { error "v49: the 1-channel build has an rx_beamformer" }
  } else {
    if {$rbf eq ""} { error "v49: eth100g/rx_beamformer is missing" }
    foreach {k v} [list N_CH $nch BEAT_W $beat_w] {
      if {[get_property CONFIG.$k $rbf] != $v} { error "v49: $rbf $k is [get_property CONFIG.$k $rbf], expected $v" }
    }
    foreach {a z bt} {eth100g/rx_beamformer/m_axis eth100g/adc_c2s/s_axis upper
                      eth100g/rx_beamformer/s_axis eth100g/rx_rate/m_axis upper} {
      set na [get_bd_intf_nets -quiet -of_objects [get_bd_intf_pins $a]]
      set nz [get_bd_intf_nets -quiet -boundary_type $bt -of_objects [get_bd_intf_pins $z]]
      if {$na eq "" || $na ne $nz} { error "v49: $a is not wired to $z ('$na' '$nz')" }
    }
    foreach {pin bits} [list eth100g/rx_beamformer/s_axis $beat_w eth100g/rx_beamformer/m_axis $beat_w] {
      set nb [get_property CONFIG.TDATA_NUM_BYTES [get_bd_intf_pins $pin]]
      if {$nb * 8 != $bits} { error "v49: $pin is [expr {$nb*8}] bits, expected $bits" }
    }
  }
  # converter streams straight into / out of eth100g
  foreach {a z} {rfdc/M_ADC_AXIS eth100g/S_AXIS_ADC rfdc/S_DAC_AXIS eth100g/M_AXIS_DAC} {
    set na [get_bd_intf_nets -quiet -of_objects [get_bd_intf_pins $a]]
    if {$na eq "" || $na ne [get_bd_intf_nets -quiet -of_objects [get_bd_intf_pins $z]]} { error "v49: $a is not wired to $z" }
  }
  # the PS address map: every surviving and added slave where software expects it
  set amap [dict create \
    rfdc/usp_rf_data_converter/s_axi/Reg 0x80280000  MTS_block/MTS_clk_wiz/s_axi_lite/Reg 0x80200000 \
    axi_gpio_led/S_AXI/Reg 0x80230000  axi_intp/S_AXI/Reg 0x80240000 \
    eth100g/udp_streamer/s_axi/reg0 0x80020000  eth100g/udp_player/s_axi/reg0 0x80030000 \
    eth100g/cmac_gpio/S_AXI/Reg 0x80040000  eth100g/cmac_freq/S_AXI/Reg 0x80050000]
  if {$nch > 1} {
    foreach {cell off} {tx_beamformer 0x80060000 rx_beamformer 0x80070000} {
      set bseg [get_bd_addr_segs eth100g/$cell/s_axi/*]
      if {[llength $bseg] != 1} { error "v49: $cell has [llength $bseg] address blocks" }
      dict set amap [string trimleft $bseg /] $off
    }
  }
  set bseg [get_bd_addr_segs eth100g/rx_rate/s_axi/*]
  if {[llength $bseg] != 1} { error "v49: rx_rate has [llength $bseg] address blocks" }
  dict set amap [string trimleft $bseg /] 0x80090000
  # the low-rate chains: both hubs at this geometry, 2 x K x G FIR stages,
  # each the build's configuration, at the converter edges of eth100g
  set rg [v49_rate_groups $nch]
  foreach d {rx tx} {
    set c [get_bd_cells eth100g/${d}_rate]
    if {$c eq ""} { error "v49: no eth100g/${d}_rate" }
    foreach {p v} [list N_CH $nch SPC $spc K $rate_k G $rg] {
      if {[get_property CONFIG.$p $c] != $v} { error "v49: eth100g/${d}_rate $p is [get_property CONFIG.$p $c], expected $v" }
    }
  }
  # the player's timed start counts the timekeeper's ticks (adc_tick)
  set tn [get_bd_nets -quiet -of_objects [get_bd_pins eth100g/udp_player/adc_tick]]
  if {$tn eq "" || $tn ne [get_bd_nets -quiet -of_objects [get_bd_pins eth100g/udp_streamer/adc_tick]]} { error "v49: udp_player/adc_tick is not udp_streamer/adc_tick" }
  set nfir [llength [get_bd_cells -quiet -filter {VLNV =~ "xilinx.com:ip:fir_compiler:*"} eth100g/*]]
  if {$nfir != 2 * $rate_k * $rg} { error "v49: $nfir FIR Compiler cells in eth100g, expected [expr {2 * $rate_k * $rg}]" }
  foreach {a z} {rfdc/M_ADC_AXIS eth100g/rx_rate/s_axis eth100g/tx_rate/m_axis rfdc/S_DAC_AXIS} {
    set ia [get_bd_intf_nets -quiet -boundary_type upper -of_objects [get_bd_intf_pins $a]]
    if {$ia eq ""} { error "v49: $a is not connected" }
  }
  set segs [get_bd_addr_segs -of_objects [get_bd_addr_spaces zynq_ultra_ps_e/Data]]
  set seen {}
  foreach seg $segs {
    set slave [string trimleft [get_bd_addr_segs -of_objects $seg] /]
    if {![dict exists $amap $slave]} { error "v49: unexpected PS address segment $seg -> $slave" }
    if {[get_property OFFSET $seg] != [dict get $amap $slave]} { error "v49: $slave at [get_property OFFSET $seg], expected [dict get $amap $slave]" }
    lappend seen $slave
  }
  foreach slave [dict keys $amap] {
    if {$slave ni $seen} { error "v49: $slave is not mapped in the PS address space" }
  }
  if {$nch != 1} {
    lassign [v49_stream_cells] comb bcst
    if {[get_property CONFIG.NUM_SI $comb] != $nch} { error "v49: $comb NUM_SI != $nch" }
    if {[get_property CONFIG.NUM_MI $bcst] != $nch} { error "v49: $bcst NUM_MI != $nch" }
    set w [expr {$beat_w / $nch}]
    foreach {pin bits} [list $comb/S00_AXIS $w $comb/M_AXIS $beat_w $bcst/S_AXIS $beat_w $bcst/M00_AXIS $w] {
      set nb [get_property CONFIG.TDATA_NUM_BYTES [get_bd_intf_pins $pin]]
      if {$nb * 8 != $bits} { error "v49: $pin is [expr {$nb*8}] bits, expected $bits" }
    }
    # channel-major <-> sample-major converters around the eth100g cores
    foreach {name dir} {adc_c2s 0 dac_s2c 1} {
      set c [get_bd_cells eth100g/$name]
      if {$c eq ""} { error "v49: eth100g/$name is missing" }
      foreach {k v} [list N_CH $nch BEAT_W $beat_w DIR $dir] {
        if {[get_property CONFIG.$k $c] != $v} { error "v49: $c $k is [get_property CONFIG.$k $c], expected $v" }
      }
    }
    for {set c 0} {$c < $nch} {incr c} {
      set tb "[expr {$c / 4}][expr {$c % 4}]"
      set cc [format %02d $c]
      foreach {a z} [list $comb/S${cc}_AXIS rfdc/usp_rf_data_converter/m${tb}_axis \
                          $bcst/M${cc}_AXIS rfdc/usp_rf_data_converter/s${tb}_axis] {
        set na [get_bd_intf_nets -of_objects [get_bd_intf_pins $a]]
        set nz [get_bd_intf_nets -of_objects [get_bd_intf_pins $z]]
        if {$na eq "" || $na ne $nz} { error "v49: channel $c: $a is not wired to $z" }
      }
      set lo [expr {$c * $beat_w / $nch}]
      set hi [expr {$lo + $beat_w / $nch - 1}]
      set rm [get_property CONFIG.M${cc}_TDATA_REMAP $bcst]
      if {$rm ne "tdata\[$hi:$lo\]"} { error "v49: $bcst M${cc}_TDATA_REMAP is '$rm', expected tdata\[$hi:$lo\]" }
    }
  }
  puts "V49_RATE verified: N=$nch, factor $F and Data_Width $dw on all $nslice enabled slices,\
        fabric $fabric MHz on every tile, clk_wiz $clk MHz, beat $beat_w b, TICK_STEP $tick_step,\
        TX buffer [dict get $tbuf TX_BUF_WORDS] words,\
        [expr {$nch > 1 ? "tx_beamformer N_CH $nch PIPE $bf_pipe, rx_beamformer N_CH $nch" : "no beamformers"}], PS address map as expected"
}

if {[info exists ::V49_DEFINE_ONLY] && $::V49_DEFINE_ONLY} { return }

################################################################
# Parameters
################################################################
if {![info exists ::V49_NCH]} { error "zcu216_uhd_v49_245m76: set V49_NCH (1, 2, 4, 8, 16) before sourcing" }
set v49_nch $::V49_NCH
if {![info exists ::V49_FACTOR] || $::V49_FACTOR eq ""} { set ::V49_FACTOR [dict get [v49_geometry $v49_nch] F] }
# (v49_geometry errors on an N or F it has no row for)
set v49_F [dict get [v49_geometry $v49_nch $::V49_FACTOR] F]

################################################################
# Check if script is running in correct Vivado version.
################################################################
set scripts_vivado_version 2021.1
set current_vivado_version [version -short]

# another release only through fpga/flow/build.tcl, which sets V49_VIVADO
# (a release of fpga/flow/versions.txt) and maps the IP versions (v49_vlnv)
if { [string first $scripts_vivado_version $current_vivado_version] == -1 && ![info exists ::V49_VIVADO] } {
   puts ""
   catch {common::send_gid_msg -ssname BD::TCL -id 2041 -severity "ERROR" "This script was generated using Vivado <$scripts_vivado_version> and is being run in <$current_vivado_version> of Vivado. Please run the script in Vivado <$scripts_vivado_version> then open the design in Vivado <$current_vivado_version>. Upgrade the design by running \"Tools => Report => Report IP Status...\", then run write_bd_tcl to create an updated script."}
   error "zcu216_uhd_v49_245m76: Vivado $current_vivado_version: build it through fpga/flow/build.tcl (make -C fpga BOARD=<board> PYNQ=<version>)"
}

################################################################
# START
################################################################
set list_projs [get_projects -quiet]
if { $list_projs eq "" } {
   create_project project_1 myproj -part xczu49dr-ffvf1760-2-e
   set_property BOARD_PART xilinx.com:zcu216:part0:2.0 [current_project]
}
# ZCU216 ONLY: a netlist for another die would build without complaint.
if { [get_property PART [current_project]] ne "xczu49dr-ffvf1760-2-e" } {
   error "zcu216_uhd_v49_245m76 targets the ZCU216 (xczu49dr-ffvf1760-2-e), not [get_property PART [current_project]]"
}

variable design_name
set design_name zcu216_v49_${v49_nch}ch_qsfp
if { [get_files -quiet ${design_name}.bd] ne "" } {
   error "Design <$design_name> already exists in the project"
}
create_bd_design $design_name
current_bd_design $design_name

##################################################################
# CHECK IPs
##################################################################
# (the VLNVs as the flow's v49_vlnv maps them for the running release;
# sourced without the flow, as written)
if {[info commands v49_vlnv] eq ""} { proc v49_vlnv {vlnv} { return $vlnv } }
set list_check_ips {
xilinx.com:ip:axi_gpio:2.0
xilinx.com:ip:smartconnect:1.0
xilinx.com:ip:axi_intc:4.1
xilinx.com:ip:proc_sys_reset:5.0
xilinx.com:ip:xlconcat:2.1
xilinx.com:ip:clk_wiz:6.0
xilinx.com:ip:util_ds_buf:2.2
xilinx.com:ip:xpm_cdc_gen:1.0
xilinx.com:ip:zynq_ultra_ps_e:3.3
xilinx.com:ip:axis_register_slice:1.1
xilinx.com:ip:axis_combiner:1.1
xilinx.com:ip:axis_broadcaster:1.1
xilinx.com:ip:usp_rf_data_converter:2.5
xilinx.com:ip:xlconstant:1.1
xilinx.com:ip:xlslice:1.0
user.org:uhd:udp_streamer:1.0
user.org:uhd:udp_player:1.0
user.org:uhd:axis_pkt_arb:1.0
user.org:uhd:ch_interleave:1.0
user.org:uhd:tx_beamformer:1.0
user.org:uhd:rx_beamformer:1.0
}
set list_ips_missing {}
foreach ip_vlnv $list_check_ips {
   if { [get_ipdefs -all [v49_vlnv $ip_vlnv]] eq "" } { lappend list_ips_missing $ip_vlnv }
}
if { $list_ips_missing ne "" } {
   error "zcu216_uhd_v49_245m76: IPs not in the catalog: $list_ips_missing (user.org:uhd:*: run 'make package' in fpga/ip/src/uhd_ip and add fpga/ip/repo/uhd_ip to ip_repo_paths)"
}

##################################################################
# DESIGN PROCs
##################################################################

proc create_hier_cell_MTS_block { parentCell nameHier } {

  variable script_folder

  if { $parentCell eq "" || $nameHier eq "" } {
     catch {common::send_gid_msg -ssname BD::TCL -id 2092 -severity "ERROR" "create_hier_cell_MTS_block() - Empty argument(s)!"}
     return
  }

  # Get object for parentCell
  set parentObj [get_bd_cells $parentCell]
  if { $parentObj == "" } {
     catch {common::send_gid_msg -ssname BD::TCL -id 2090 -severity "ERROR" "Unable to find parent cell <$parentCell>!"}
     return
  }

  # Make sure parentObj is hier blk
  set parentType [get_property TYPE $parentObj]
  if { $parentType ne "hier" } {
     catch {common::send_gid_msg -ssname BD::TCL -id 2091 -severity "ERROR" "Parent <$parentObj> has TYPE = <$parentType>. Expected to be <hier>."}
     return
  }

  # Save current instance; Restore later
  set oldCurInst [current_bd_instance .]

  # Set parent object as current
  current_bd_instance $parentObj

  # Create cell and set as current instance
  set hier_obj [create_bd_cell -type hier $nameHier]
  current_bd_instance $hier_obj

  # Create interface pins
  create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 PL_CLK

  create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 PL_SYSREF

  create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 s_axi_lite


  # Create pins
  create_bd_pin -dir O -type clk dac_adc_clk
  create_bd_pin -dir O -type intr interrupt
  create_bd_pin -dir I -type rst pl_aresetn
  create_bd_pin -dir I -type clk pl_clk
  create_bd_pin -dir O -from 0 -to 0 user_sysref

  # Create instance: BUFG_PL_CLK, and set properties
  set BUFG_PL_CLK [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:util_ds_buf:2.2] BUFG_PL_CLK ]
  set_property -dict [ list \
   CONFIG.C_BUF_TYPE {BUFG} \
 ] $BUFG_PL_CLK

  # Create instance: IBUFDS_PL_CLK, and set properties
  set IBUFDS_PL_CLK [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:util_ds_buf:2.2] IBUFDS_PL_CLK ]

  # Create instance: IBUFDS_SYSREF, and set properties
  set IBUFDS_SYSREF [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:util_ds_buf:2.2] IBUFDS_SYSREF ]

  # Create instance: MTS_clk_wiz, and set properties
  # USE_DYN_RECONFIG: the daemon retunes clk_out1 (the converter AXIS clock)
  # at run time over s_axi_lite (register file at 0x200, shared with the
  # clock monitor), so one bitstream serves every factor F of its row. The
  # build is timed at the clk_out1 it is generated with: the highest.
  set MTS_clk_wiz [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:clk_wiz:6.0] MTS_clk_wiz ]
  set_property -dict [ list \
   CONFIG.CLKIN1_JITTER_PS {81.38} \
   CONFIG.CLKOUT1_DRIVES {Buffer} \
   CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {307.2} \
   CONFIG.CLKOUT2_DRIVES {Buffer} \
   CONFIG.CLKOUT3_DRIVES {Buffer} \
   CONFIG.CLKOUT4_DRIVES {Buffer} \
   CONFIG.CLKOUT5_DRIVES {Buffer} \
   CONFIG.CLKOUT6_DRIVES {Buffer} \
   CONFIG.CLKOUT7_DRIVES {Buffer} \
   CONFIG.ENABLE_CLOCK_MONITOR {true} \
   CONFIG.JITTER_SEL {Min_O_Jitter} \
   CONFIG.MMCM_BANDWIDTH {HIGH} \
   CONFIG.MMCM_CLKFBOUT_MULT_F {10.000} \
   CONFIG.MMCM_CLKIN1_PERIOD {8.138} \
   CONFIG.MMCM_CLKIN2_PERIOD {10.0} \
   CONFIG.MMCM_CLKOUT0_DIVIDE_F {4.000} \
   CONFIG.MMCM_DIVCLK_DIVIDE {1} \
   CONFIG.PRIMITIVE {MMCM} \
   CONFIG.PRIM_IN_FREQ {122.88} \
   CONFIG.SECONDARY_SOURCE {Single_ended_clock_capable_pin} \
   CONFIG.USE_DYN_RECONFIG {true} \
   CONFIG.USE_PHASE_ALIGNMENT {true} \
 ] $MTS_clk_wiz

  # Create instance: SYSREF_sync, and set properties
  set SYSREF_sync [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:xpm_cdc_gen:1.0] SYSREF_sync ]
  set_property -dict [ list \
   CONFIG.CDC_TYPE {xpm_cdc_single} \
   CONFIG.DEST_SYNC_FF {2} \
   CONFIG.INIT_SYNC_FF {true} \
   CONFIG.WIDTH {1} \
 ] $SYSREF_sync

  # Create interface connections
  connect_bd_intf_net -intf_net Conn1 [get_bd_intf_pins PL_SYSREF] [get_bd_intf_pins IBUFDS_SYSREF/CLK_IN_D]
  connect_bd_intf_net -intf_net Conn2 [get_bd_intf_pins PL_CLK] [get_bd_intf_pins IBUFDS_PL_CLK/CLK_IN_D]
  connect_bd_intf_net -intf_net axi_interconnect_pl_M04_AXI [get_bd_intf_pins s_axi_lite] [get_bd_intf_pins MTS_clk_wiz/s_axi_lite]

  # Create port connections
  connect_bd_net -net BUFG_PL_CLK_BUFG_O [get_bd_pins BUFG_PL_CLK/BUFG_O] [get_bd_pins MTS_clk_wiz/clk_in1] [get_bd_pins SYSREF_sync/src_clk]
  connect_bd_net -net IBUFDS_SYSREF_IBUF_OUT [get_bd_pins IBUFDS_SYSREF/IBUF_OUT] [get_bd_pins SYSREF_sync/src_in]
  connect_bd_net -net IBUF_PL_CLK_IBUF_OUT [get_bd_pins BUFG_PL_CLK/BUFG_I] [get_bd_pins IBUFDS_PL_CLK/IBUF_OUT]
  connect_bd_net -net MTS_clk_wiz_interrupt [get_bd_pins interrupt] [get_bd_pins MTS_clk_wiz/interrupt]
  connect_bd_net -net SYSREF_sync_dest_out [get_bd_pins user_sysref] [get_bd_pins SYSREF_sync/dest_out]
  connect_bd_net -net adc_clk_convt_clk_out1 [get_bd_pins dac_adc_clk] [get_bd_pins MTS_clk_wiz/clk_out1] [get_bd_pins SYSREF_sync/dest_clk]
  connect_bd_net -net rst_ps8_99M_peripheral_aresetn [get_bd_pins pl_aresetn] [get_bd_pins MTS_clk_wiz/s_axi_aresetn]
  connect_bd_net -net zynq_ultra_ps_e_pl_clk1 [get_bd_pins pl_clk] [get_bd_pins MTS_clk_wiz/ref_clk] [get_bd_pins MTS_clk_wiz/s_axi_aclk]

  # Restore current instance
  current_bd_instance $oldCurInst
}

# Hierarchical cell: rfdc -- the RF data converter with every ADC and DAC
# (4 tiles x 4 blocks) enabled, and its combined converter streams:
#   M_ADC_AXIS  channel-major beat of ADC channels 0..N-1 (N > 1: axis_combiner,
#               channel c = S<c>_AXIS = m<t><b>_axis, tile t = c/4, block b = c%4)
#   S_DAC_AXIS  the same beat to DAC channels 0..N-1 (N > 1: axis_broadcaster,
#               M<c>_AXIS = s<t><b>_axis, bits [c*W +: W], W = beat/N)
# N = 1: m00_axis / s00_axis directly. Both through an axis_register_slice.
proc create_hier_cell_rfdc { parentCell nameHier nch } {
  set oldCurInst [current_bd_instance .]
  current_bd_instance [get_bd_cells $parentCell]
  set hier_obj [create_bd_cell -type hier $nameHier]
  current_bd_instance $hier_obj

  # Create interface pins
  create_bd_intf_pin -mode Master -vlnv xilinx.com:interface:axis_rtl:1.0 M_ADC_AXIS
  create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:axis_rtl:1.0 S_DAC_AXIS
  create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 dac1_clk
  create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 s_axi
  create_bd_intf_pin -mode Slave -vlnv xilinx.com:display_usp_rf_data_converter:diff_pins_rtl:1.0 sysref_in
  foreach tb [v49_tile_blocks] {
    create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:diff_analog_io_rtl:1.0 vin$tb
  }
  foreach tb [v49_tile_blocks] {
    create_bd_intf_pin -mode Master -vlnv xilinx.com:interface:diff_analog_io_rtl:1.0 vout$tb
  }

  # Create pins
  create_bd_pin -dir I -type clk dac_adc_axis_aclk
  create_bd_pin -dir I -type rst dac_adc_axis_aresetn
  create_bd_pin -dir O -type intr irq
  create_bd_pin -dir I -type clk s_axi_aclk
  create_bd_pin -dir I -type rst s_axi_aresetn
  create_bd_pin -dir I user_sysref_dac

  # Create instance: axis_register_slice_0 (ADC) and _1 (DAC)
  create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:axis_register_slice:1.1] axis_register_slice_0
  create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:axis_register_slice:1.1] axis_register_slice_1

  # Create instance: usp_rf_data_converter, and set properties
  # Every tile at fs = V49_FS (default 2457.6 MS/s), made by its PLL from the
  # shared reference (Refclk_Freq = v49_refclk). Both must be right
  # here, at creation (v49_apply_geometry). The creation geometry -- factor 2,
  # Data_Width 8, Fabric/Outclk fs/8 -- is a starting point:
  # v49_apply_geometry writes the build's factor and Data_Width.
  set fs [v49_fs]
  set fs_gsps [format %g [expr {$fs / 1000.0}]]
  set refclk [format %.3f [v49_refclk]]
  # the creation clocks below were generated at fs 2400 and scale with fs
  set fs_k [expr {$fs / 2400.0}]
  set usp_rf_data_converter [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:usp_rf_data_converter:2.5] usp_rf_data_converter ]
  set_property -dict [ list \
   CONFIG.ADC0_Clock_Dist {0} \
   CONFIG.ADC0_Clock_Source {5} \
   CONFIG.ADC0_Enable {1} \
   CONFIG.ADC0_Fabric_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.ADC0_Multi_Tile_Sync {true} \
   CONFIG.ADC0_Outclk_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.ADC0_PLL_Enable {true} \
   CONFIG.ADC0_Refclk_Freq $refclk \
   CONFIG.ADC0_Sampling_Rate $fs_gsps \
   CONFIG.ADC1_Clock_Dist {0} \
   CONFIG.ADC1_Clock_Source {5} \
   CONFIG.ADC1_Enable {1} \
   CONFIG.ADC1_Fabric_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.ADC1_Multi_Tile_Sync {true} \
   CONFIG.ADC1_Outclk_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.ADC1_PLL_Enable {true} \
   CONFIG.ADC1_Refclk_Div {1} \
   CONFIG.ADC1_Refclk_Freq $refclk \
   CONFIG.ADC1_Sampling_Rate $fs_gsps \
   CONFIG.ADC2_Clock_Dist {0} \
   CONFIG.ADC2_Clock_Source {5} \
   CONFIG.ADC2_Enable {1} \
   CONFIG.ADC2_Fabric_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.ADC2_Multi_Tile_Sync {true} \
   CONFIG.ADC2_Outclk_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.ADC2_PLL_Enable {true} \
   CONFIG.ADC2_Refclk_Div {1} \
   CONFIG.ADC2_Refclk_Freq $refclk \
   CONFIG.ADC2_Sampling_Rate $fs_gsps \
   CONFIG.ADC3_Clock_Source {5} \
   CONFIG.ADC3_Enable {1} \
   CONFIG.ADC3_Fabric_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.ADC3_Multi_Tile_Sync {true} \
   CONFIG.ADC3_Outclk_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.ADC3_PLL_Enable {true} \
   CONFIG.ADC3_Refclk_Freq $refclk \
   CONFIG.ADC3_Sampling_Rate $fs_gsps \
   CONFIG.ADC_CalOpt_Mode00 {2} \
   CONFIG.ADC_CalOpt_Mode01 {2} \
   CONFIG.ADC_CalOpt_Mode02 {2} \
   CONFIG.ADC_CalOpt_Mode03 {2} \
   CONFIG.ADC_CalOpt_Mode10 {2} \
   CONFIG.ADC_CalOpt_Mode11 {2} \
   CONFIG.ADC_CalOpt_Mode12 {2} \
   CONFIG.ADC_CalOpt_Mode13 {2} \
   CONFIG.ADC_CalOpt_Mode20 {2} \
   CONFIG.ADC_CalOpt_Mode21 {2} \
   CONFIG.ADC_CalOpt_Mode22 {2} \
   CONFIG.ADC_CalOpt_Mode23 {2} \
   CONFIG.ADC_CalOpt_Mode30 {2} \
   CONFIG.ADC_CalOpt_Mode31 {2} \
   CONFIG.ADC_CalOpt_Mode32 {2} \
   CONFIG.ADC_CalOpt_Mode33 {2} \
   CONFIG.ADC_Coarse_Mixer_Freq00 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq01 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq02 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq03 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq10 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq11 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq12 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq13 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq20 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq21 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq22 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq23 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq30 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq31 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq32 {0} \
   CONFIG.ADC_Coarse_Mixer_Freq33 {0} \
   CONFIG.ADC_Data_Type00 {1} \
   CONFIG.ADC_Data_Type01 {1} \
   CONFIG.ADC_Data_Type02 {1} \
   CONFIG.ADC_Data_Type03 {1} \
   CONFIG.ADC_Data_Type10 {1} \
   CONFIG.ADC_Data_Type11 {1} \
   CONFIG.ADC_Data_Type12 {1} \
   CONFIG.ADC_Data_Type13 {1} \
   CONFIG.ADC_Data_Type20 {1} \
   CONFIG.ADC_Data_Type21 {1} \
   CONFIG.ADC_Data_Type22 {1} \
   CONFIG.ADC_Data_Type23 {1} \
   CONFIG.ADC_Data_Type30 {1} \
   CONFIG.ADC_Data_Type31 {1} \
   CONFIG.ADC_Data_Type32 {1} \
   CONFIG.ADC_Data_Type33 {1} \
   CONFIG.ADC_Data_Width00 {2} \
   CONFIG.ADC_Data_Width01 {2} \
   CONFIG.ADC_Data_Width02 {2} \
   CONFIG.ADC_Data_Width03 {2} \
   CONFIG.ADC_Data_Width10 {2} \
   CONFIG.ADC_Data_Width11 {2} \
   CONFIG.ADC_Data_Width12 {2} \
   CONFIG.ADC_Data_Width13 {2} \
   CONFIG.ADC_Data_Width20 {2} \
   CONFIG.ADC_Data_Width21 {2} \
   CONFIG.ADC_Data_Width22 {2} \
   CONFIG.ADC_Data_Width23 {2} \
   CONFIG.ADC_Data_Width30 {2} \
   CONFIG.ADC_Data_Width31 {2} \
   CONFIG.ADC_Data_Width32 {2} \
   CONFIG.ADC_Data_Width33 {2} \
   CONFIG.ADC_Decimation_Mode00 {8} \
   CONFIG.ADC_Decimation_Mode01 {8} \
   CONFIG.ADC_Decimation_Mode02 {8} \
   CONFIG.ADC_Decimation_Mode03 {8} \
   CONFIG.ADC_Decimation_Mode10 {8} \
   CONFIG.ADC_Decimation_Mode11 {8} \
   CONFIG.ADC_Decimation_Mode12 {8} \
   CONFIG.ADC_Decimation_Mode13 {8} \
   CONFIG.ADC_Decimation_Mode20 {8} \
   CONFIG.ADC_Decimation_Mode21 {8} \
   CONFIG.ADC_Decimation_Mode22 {8} \
   CONFIG.ADC_Decimation_Mode23 {8} \
   CONFIG.ADC_Decimation_Mode30 {8} \
   CONFIG.ADC_Decimation_Mode31 {8} \
   CONFIG.ADC_Decimation_Mode32 {8} \
   CONFIG.ADC_Decimation_Mode33 {8} \
   CONFIG.ADC_Mixer_Mode00 {0} \
   CONFIG.ADC_Mixer_Mode01 {0} \
   CONFIG.ADC_Mixer_Mode02 {0} \
   CONFIG.ADC_Mixer_Mode03 {0} \
   CONFIG.ADC_Mixer_Mode10 {0} \
   CONFIG.ADC_Mixer_Mode11 {0} \
   CONFIG.ADC_Mixer_Mode12 {0} \
   CONFIG.ADC_Mixer_Mode13 {0} \
   CONFIG.ADC_Mixer_Mode20 {0} \
   CONFIG.ADC_Mixer_Mode21 {0} \
   CONFIG.ADC_Mixer_Mode22 {0} \
   CONFIG.ADC_Mixer_Mode23 {0} \
   CONFIG.ADC_Mixer_Mode30 {0} \
   CONFIG.ADC_Mixer_Mode31 {0} \
   CONFIG.ADC_Mixer_Mode32 {0} \
   CONFIG.ADC_Mixer_Mode33 {0} \
   CONFIG.ADC_Mixer_Type00 {2} \
   CONFIG.ADC_Mixer_Type01 {2} \
   CONFIG.ADC_Mixer_Type02 {2} \
   CONFIG.ADC_Mixer_Type03 {2} \
   CONFIG.ADC_Mixer_Type10 {2} \
   CONFIG.ADC_Mixer_Type11 {2} \
   CONFIG.ADC_Mixer_Type12 {2} \
   CONFIG.ADC_Mixer_Type13 {2} \
   CONFIG.ADC_Mixer_Type20 {2} \
   CONFIG.ADC_Mixer_Type21 {2} \
   CONFIG.ADC_Mixer_Type22 {2} \
   CONFIG.ADC_Mixer_Type23 {2} \
   CONFIG.ADC_Mixer_Type30 {2} \
   CONFIG.ADC_Mixer_Type31 {2} \
   CONFIG.ADC_Mixer_Type32 {2} \
   CONFIG.ADC_Mixer_Type33 {2} \
   CONFIG.ADC_OBS01 {false} \
   CONFIG.ADC_OBS02 {false} \
   CONFIG.ADC_OBS03 {false} \
   CONFIG.ADC_OBS11 {false} \
   CONFIG.ADC_OBS12 {false} \
   CONFIG.ADC_OBS13 {false} \
   CONFIG.ADC_OBS21 {false} \
   CONFIG.ADC_OBS22 {false} \
   CONFIG.ADC_OBS23 {false} \
   CONFIG.ADC_OBS31 {false} \
   CONFIG.ADC_OBS32 {false} \
   CONFIG.ADC_OBS33 {false} \
   CONFIG.ADC_RESERVED_1_00 {false} \
   CONFIG.ADC_RESERVED_1_01 {false} \
   CONFIG.ADC_RESERVED_1_02 {false} \
   CONFIG.ADC_RESERVED_1_03 {false} \
   CONFIG.ADC_RESERVED_1_10 {false} \
   CONFIG.ADC_RESERVED_1_11 {false} \
   CONFIG.ADC_RESERVED_1_12 {false} \
   CONFIG.ADC_RESERVED_1_13 {false} \
   CONFIG.ADC_RESERVED_1_20 {false} \
   CONFIG.ADC_RESERVED_1_21 {false} \
   CONFIG.ADC_RESERVED_1_22 {false} \
   CONFIG.ADC_RESERVED_1_23 {false} \
   CONFIG.ADC_RESERVED_1_30 {false} \
   CONFIG.ADC_RESERVED_1_31 {false} \
   CONFIG.ADC_RESERVED_1_32 {false} \
   CONFIG.ADC_RESERVED_1_33 {false} \
   CONFIG.ADC_Slice00_Enable {true} \
   CONFIG.ADC_Slice01_Enable {true} \
   CONFIG.ADC_Slice02_Enable {true} \
   CONFIG.ADC_Slice03_Enable {true} \
   CONFIG.ADC_Slice10_Enable {true} \
   CONFIG.ADC_Slice11_Enable {true} \
   CONFIG.ADC_Slice12_Enable {true} \
   CONFIG.ADC_Slice13_Enable {true} \
   CONFIG.ADC_Slice20_Enable {true} \
   CONFIG.ADC_Slice21_Enable {true} \
   CONFIG.ADC_Slice22_Enable {true} \
   CONFIG.ADC_Slice23_Enable {true} \
   CONFIG.ADC_Slice30_Enable {true} \
   CONFIG.ADC_Slice31_Enable {true} \
   CONFIG.ADC_Slice32_Enable {true} \
   CONFIG.ADC_Slice33_Enable {true} \
   CONFIG.DAC0_Clock_Dist {0} \
   CONFIG.DAC0_Clock_Source {5} \
   CONFIG.DAC0_Enable {1} \
   CONFIG.DAC0_Fabric_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.DAC0_Multi_Tile_Sync {true} \
   CONFIG.DAC0_Outclk_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.DAC0_PLL_Enable {true} \
   CONFIG.DAC0_Refclk_Freq $refclk \
   CONFIG.DAC0_Sampling_Rate $fs_gsps \
   CONFIG.DAC1_Clock_Dist {1} \
   CONFIG.DAC1_Clock_Source {5} \
   CONFIG.DAC1_Enable {1} \
   CONFIG.DAC1_Fabric_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.DAC1_Link_Coupling {0} \
   CONFIG.DAC1_Multi_Tile_Sync {true} \
   CONFIG.DAC1_Outclk_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.DAC1_PLL_Enable {true} \
   CONFIG.DAC1_Refclk_Div {1} \
   CONFIG.DAC1_Refclk_Freq $refclk \
   CONFIG.DAC1_Sampling_Rate $fs_gsps \
   CONFIG.DAC1_VOP {20.0} \
   CONFIG.DAC2_Clock_Dist {0} \
   CONFIG.DAC2_Clock_Source {5} \
   CONFIG.DAC2_Enable {1} \
   CONFIG.DAC2_Fabric_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.DAC2_Multi_Tile_Sync {true} \
   CONFIG.DAC2_Outclk_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.DAC2_PLL_Enable {true} \
   CONFIG.DAC2_Refclk_Freq $refclk \
   CONFIG.DAC2_Sampling_Rate $fs_gsps \
   CONFIG.DAC2_VOP {20.0} \
   CONFIG.DAC3_Clock_Source {5} \
   CONFIG.DAC3_Enable {1} \
   CONFIG.DAC3_Fabric_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.DAC3_Multi_Tile_Sync {true} \
   CONFIG.DAC3_Outclk_Freq [format %.3f [expr {300 * $fs_k}]] \
   CONFIG.DAC3_PLL_Enable {true} \
   CONFIG.DAC3_Refclk_Freq $refclk \
   CONFIG.DAC3_Sampling_Rate $fs_gsps \
   CONFIG.DAC_Coarse_Mixer_Freq00 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq01 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq02 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq03 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq10 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq11 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq12 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq13 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq20 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq21 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq22 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq23 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq30 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq31 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq32 {3} \
   CONFIG.DAC_Coarse_Mixer_Freq33 {3} \
   CONFIG.DAC_Data_Type00 {0} \
   CONFIG.DAC_Data_Type10 {0} \
   CONFIG.DAC_Data_Type20 {0} \
   CONFIG.DAC_Data_Width00 {2} \
   CONFIG.DAC_Data_Width01 {2} \
   CONFIG.DAC_Data_Width02 {2} \
   CONFIG.DAC_Data_Width03 {2} \
   CONFIG.DAC_Data_Width10 {2} \
   CONFIG.DAC_Data_Width11 {2} \
   CONFIG.DAC_Data_Width12 {2} \
   CONFIG.DAC_Data_Width13 {2} \
   CONFIG.DAC_Data_Width20 {2} \
   CONFIG.DAC_Data_Width21 {2} \
   CONFIG.DAC_Data_Width22 {2} \
   CONFIG.DAC_Data_Width23 {2} \
   CONFIG.DAC_Data_Width30 {2} \
   CONFIG.DAC_Data_Width31 {2} \
   CONFIG.DAC_Data_Width32 {2} \
   CONFIG.DAC_Data_Width33 {2} \
   CONFIG.DAC_Interpolation_Mode00 {8} \
   CONFIG.DAC_Interpolation_Mode01 {8} \
   CONFIG.DAC_Interpolation_Mode02 {8} \
   CONFIG.DAC_Interpolation_Mode03 {8} \
   CONFIG.DAC_Interpolation_Mode10 {8} \
   CONFIG.DAC_Interpolation_Mode11 {8} \
   CONFIG.DAC_Interpolation_Mode12 {8} \
   CONFIG.DAC_Interpolation_Mode13 {8} \
   CONFIG.DAC_Interpolation_Mode20 {8} \
   CONFIG.DAC_Interpolation_Mode21 {8} \
   CONFIG.DAC_Interpolation_Mode22 {8} \
   CONFIG.DAC_Interpolation_Mode23 {8} \
   CONFIG.DAC_Interpolation_Mode30 {8} \
   CONFIG.DAC_Interpolation_Mode31 {8} \
   CONFIG.DAC_Interpolation_Mode32 {8} \
   CONFIG.DAC_Interpolation_Mode33 {8} \
   CONFIG.DAC_Invsinc_Ctrl00 {true} \
   CONFIG.DAC_Invsinc_Ctrl01 {true} \
   CONFIG.DAC_Invsinc_Ctrl02 {true} \
   CONFIG.DAC_Invsinc_Ctrl03 {true} \
   CONFIG.DAC_Invsinc_Ctrl10 {true} \
   CONFIG.DAC_Invsinc_Ctrl11 {true} \
   CONFIG.DAC_Invsinc_Ctrl12 {true} \
   CONFIG.DAC_Invsinc_Ctrl13 {true} \
   CONFIG.DAC_Invsinc_Ctrl20 {true} \
   CONFIG.DAC_Invsinc_Ctrl21 {true} \
   CONFIG.DAC_Invsinc_Ctrl22 {true} \
   CONFIG.DAC_Invsinc_Ctrl23 {true} \
   CONFIG.DAC_Invsinc_Ctrl30 {true} \
   CONFIG.DAC_Invsinc_Ctrl31 {true} \
   CONFIG.DAC_Invsinc_Ctrl32 {true} \
   CONFIG.DAC_Invsinc_Ctrl33 {true} \
   CONFIG.DAC_Mixer_Mode00 {0} \
   CONFIG.DAC_Mixer_Mode01 {0} \
   CONFIG.DAC_Mixer_Mode02 {0} \
   CONFIG.DAC_Mixer_Mode03 {0} \
   CONFIG.DAC_Mixer_Mode10 {0} \
   CONFIG.DAC_Mixer_Mode11 {0} \
   CONFIG.DAC_Mixer_Mode12 {0} \
   CONFIG.DAC_Mixer_Mode13 {0} \
   CONFIG.DAC_Mixer_Mode20 {0} \
   CONFIG.DAC_Mixer_Mode21 {0} \
   CONFIG.DAC_Mixer_Mode22 {0} \
   CONFIG.DAC_Mixer_Mode23 {0} \
   CONFIG.DAC_Mixer_Mode30 {0} \
   CONFIG.DAC_Mixer_Mode31 {0} \
   CONFIG.DAC_Mixer_Mode32 {0} \
   CONFIG.DAC_Mixer_Mode33 {0} \
   CONFIG.DAC_Mixer_Type00 {2} \
   CONFIG.DAC_Mixer_Type01 {2} \
   CONFIG.DAC_Mixer_Type02 {2} \
   CONFIG.DAC_Mixer_Type03 {2} \
   CONFIG.DAC_Mixer_Type10 {2} \
   CONFIG.DAC_Mixer_Type11 {2} \
   CONFIG.DAC_Mixer_Type12 {2} \
   CONFIG.DAC_Mixer_Type13 {2} \
   CONFIG.DAC_Mixer_Type20 {2} \
   CONFIG.DAC_Mixer_Type21 {2} \
   CONFIG.DAC_Mixer_Type22 {2} \
   CONFIG.DAC_Mixer_Type23 {2} \
   CONFIG.DAC_Mixer_Type30 {2} \
   CONFIG.DAC_Mixer_Type31 {2} \
   CONFIG.DAC_Mixer_Type32 {2} \
   CONFIG.DAC_Mixer_Type33 {2} \
   CONFIG.DAC_Mode10 {0} \
   CONFIG.DAC_Mode20 {0} \
   CONFIG.DAC_Neg_Quadrature32 {false} \
   CONFIG.DAC_Nyquist10 {0} \
   CONFIG.DAC_Output_Current {1} \
   CONFIG.DAC_RESERVED_1_00 {false} \
   CONFIG.DAC_RESERVED_1_01 {false} \
   CONFIG.DAC_RESERVED_1_02 {false} \
   CONFIG.DAC_RESERVED_1_03 {false} \
   CONFIG.DAC_RESERVED_1_10 {false} \
   CONFIG.DAC_RESERVED_1_11 {false} \
   CONFIG.DAC_RESERVED_1_12 {false} \
   CONFIG.DAC_RESERVED_1_13 {false} \
   CONFIG.DAC_RESERVED_1_20 {false} \
   CONFIG.DAC_RESERVED_1_21 {false} \
   CONFIG.DAC_RESERVED_1_22 {false} \
   CONFIG.DAC_RESERVED_1_23 {false} \
   CONFIG.DAC_RESERVED_1_30 {false} \
   CONFIG.DAC_RESERVED_1_31 {false} \
   CONFIG.DAC_RESERVED_1_32 {false} \
   CONFIG.DAC_RESERVED_1_33 {false} \
   CONFIG.DAC_Slice00_Enable {true} \
   CONFIG.DAC_Slice01_Enable {true} \
   CONFIG.DAC_Slice02_Enable {true} \
   CONFIG.DAC_Slice03_Enable {true} \
   CONFIG.DAC_Slice10_Enable {true} \
   CONFIG.DAC_Slice11_Enable {true} \
   CONFIG.DAC_Slice12_Enable {true} \
   CONFIG.DAC_Slice13_Enable {true} \
   CONFIG.DAC_Slice20_Enable {true} \
   CONFIG.DAC_Slice21_Enable {true} \
   CONFIG.DAC_Slice22_Enable {true} \
   CONFIG.DAC_Slice23_Enable {true} \
   CONFIG.DAC_Slice30_Enable {true} \
   CONFIG.DAC_Slice31_Enable {true} \
   CONFIG.DAC_Slice32_Enable {true} \
   CONFIG.DAC_Slice33_Enable {true} \
   CONFIG.DAC_VOP_Mode {0} \
 ] $usp_rf_data_converter

  # converter streams
  set stream_cells {axis_register_slice_0 axis_register_slice_1}
  if {$nch == 1} {
    connect_bd_intf_net -intf_net usp_rf_data_converter_m00_axis [get_bd_intf_pins axis_register_slice_0/S_AXIS] [get_bd_intf_pins usp_rf_data_converter/m00_axis]
    connect_bd_intf_net -intf_net axis_register_slice_1_M_AXIS [get_bd_intf_pins axis_register_slice_1/M_AXIS] [get_bd_intf_pins usp_rf_data_converter/s00_axis]
  } else {
    # widths and remaps: v49_converter_streams (v49_apply_geometry)
    set axis_combiner [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:axis_combiner:1.1] axis_combiner ]
    set_property CONFIG.NUM_SI $nch $axis_combiner
    set axis_broadcaster [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:axis_broadcaster:1.1] axis_broadcaster ]
    set_property CONFIG.NUM_MI $nch $axis_broadcaster
    lappend stream_cells axis_combiner axis_broadcaster
    for {set c 0} {$c < $nch} {incr c} {
      set tb [lindex [v49_tile_blocks] $c]
      set cc [format %02d $c]
      connect_bd_intf_net -intf_net usp_rf_data_converter_m${tb}_axis [get_bd_intf_pins axis_combiner/S${cc}_AXIS] [get_bd_intf_pins usp_rf_data_converter/m${tb}_axis]
      connect_bd_intf_net -intf_net axis_broadcaster_M${cc}_AXIS [get_bd_intf_pins axis_broadcaster/M${cc}_AXIS] [get_bd_intf_pins usp_rf_data_converter/s${tb}_axis]
    }
    connect_bd_intf_net -intf_net axis_combiner_M_AXIS [get_bd_intf_pins axis_combiner/M_AXIS] [get_bd_intf_pins axis_register_slice_0/S_AXIS]
    connect_bd_intf_net -intf_net axis_register_slice_1_M_AXIS [get_bd_intf_pins axis_broadcaster/S_AXIS] [get_bd_intf_pins axis_register_slice_1/M_AXIS]
  }
  connect_bd_intf_net -intf_net S_DAC_AXIS_1 [get_bd_intf_pins S_DAC_AXIS] [get_bd_intf_pins axis_register_slice_1/S_AXIS]
  connect_bd_intf_net -intf_net axis_register_slice_0_M_AXIS [get_bd_intf_pins M_ADC_AXIS] [get_bd_intf_pins axis_register_slice_0/M_AXIS]

  # Create interface connections
  connect_bd_intf_net -intf_net dac1_clk_1 [get_bd_intf_pins dac1_clk] [get_bd_intf_pins usp_rf_data_converter/dac1_clk]
  connect_bd_intf_net -intf_net axi_interconnect_pl_M00_AXI [get_bd_intf_pins s_axi] [get_bd_intf_pins usp_rf_data_converter/s_axi]
  connect_bd_intf_net -intf_net sysref_in_0_1 [get_bd_intf_pins sysref_in] [get_bd_intf_pins usp_rf_data_converter/sysref_in]
  foreach tb [v49_tile_blocks] {
    connect_bd_intf_net -intf_net vin${tb}_1 [get_bd_intf_pins vin$tb] [get_bd_intf_pins usp_rf_data_converter/vin$tb]
    connect_bd_intf_net -intf_net usp_rf_data_converter_vout$tb [get_bd_intf_pins vout$tb] [get_bd_intf_pins usp_rf_data_converter/vout$tb]
  }

  # Create port connections
  set clks [list [get_bd_pins dac_adc_axis_aclk]]
  set rsts [list [get_bd_pins dac_adc_axis_aresetn]]
  foreach c $stream_cells {
    lappend clks [get_bd_pins $c/aclk]
    lappend rsts [get_bd_pins $c/aresetn]
  }
  for {set t 0} {$t < 4} {incr t} {
    foreach d {m s} {
      lappend clks [get_bd_pins usp_rf_data_converter/${d}${t}_axis_aclk]
      lappend rsts [get_bd_pins usp_rf_data_converter/${d}${t}_axis_aresetn]
    }
  }
  connect_bd_net -net adc_clk_convt_clk_out1 {*}$clks
  connect_bd_net -net dac_clk_aresetn_peripheral_aresetn {*}$rsts
  connect_bd_net -net MTS_block_user_sysref [get_bd_pins user_sysref_dac] [get_bd_pins usp_rf_data_converter/user_sysref_adc] [get_bd_pins usp_rf_data_converter/user_sysref_dac]
  connect_bd_net -net rst_ps8_99M_peripheral_aresetn [get_bd_pins s_axi_aresetn] [get_bd_pins usp_rf_data_converter/s_axi_aresetn]
  connect_bd_net -net usp_rf_data_converter_irq [get_bd_pins irq] [get_bd_pins usp_rf_data_converter/irq]
  connect_bd_net -net zynq_ultra_ps_e_pl_clk1 [get_bd_pins s_axi_aclk] [get_bd_pins usp_rf_data_converter/s_axi_aclk]

  current_bd_instance $oldCurInst
}

# Procedure to create entire design; Provide argument to make
# procedure reusable. If parentCell is "", will use root.
proc create_root_design { parentCell nch } {

  if { $parentCell eq "" } {
     set parentCell [get_bd_cells /]
  }
  set oldCurInst [current_bd_instance .]
  current_bd_instance [get_bd_cells $parentCell]
  set g [v49_geometry $nch $::V49_FACTOR]

  # Create interface ports
  set PL_CLK [ create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 PL_CLK ]
  set_property -dict [ list \
   CONFIG.FREQ_HZ {122880000} \
   ] $PL_CLK

  set PL_SYSREF [ create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 PL_SYSREF ]
  set_property -dict [ list \
   CONFIG.FREQ_HZ {7680000} \
   ] $PL_SYSREF

  set dac1_clk [ create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 dac1_clk ]
  set_property -dict [ list \
   CONFIG.FREQ_HZ {409600000.0} \
   ] $dac1_clk

  set led_g_8bits [ create_bd_intf_port -mode Master -vlnv xilinx.com:interface:gpio_rtl:1.0 -portmaps { \
   TRI_O { physical_name led_g_8bits_tri_o direction O left 7 right 0 } \
   } \
  led_g_8bits ]
  set_property HDL_ATTRIBUTE.LOCKED {TRUE} [get_bd_intf_ports led_g_8bits]

  set led_r_8bits [ create_bd_intf_port -mode Master -vlnv xilinx.com:interface:gpio_rtl:1.0 -portmaps { \
   TRI_O { physical_name led_r_8bits_tri_o direction O left 7 right 0 } \
   } \
  led_r_8bits ]
  set_property HDL_ATTRIBUTE.LOCKED {TRUE} [get_bd_intf_ports led_r_8bits]

  set sysref_in [ create_bd_intf_port -mode Slave -vlnv xilinx.com:display_usp_rf_data_converter:diff_pins_rtl:1.0 -portmaps { \
   diff_n { physical_name sysref_in_diff_n direction I } \
   diff_p { physical_name sysref_in_diff_p direction I } \
   } \
  sysref_in ]
  set_property HDL_ATTRIBUTE.LOCKED {TRUE} [get_bd_intf_ports sysref_in]

  foreach tb [v49_tile_blocks] {
    create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_analog_io_rtl:1.0 vin$tb
  }
  foreach tb [v49_tile_blocks] {
    create_bd_intf_port -mode Master -vlnv xilinx.com:interface:diff_analog_io_rtl:1.0 vout$tb
  }

  # Create instance: MTS_block
  create_hier_cell_MTS_block [current_bd_instance .] MTS_block

  # Create instance: axi_gpio_led, and set properties
  set axi_gpio_led [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:axi_gpio:2.0] axi_gpio_led ]
  set_property -dict [ list \
   CONFIG.C_ALL_OUTPUTS {1} \
   CONFIG.C_ALL_OUTPUTS_2 {1} \
   CONFIG.C_GPIO2_WIDTH {8} \
   CONFIG.C_GPIO_WIDTH {8} \
   CONFIG.C_IS_DUAL {1} \
   CONFIG.GPIO2_BOARD_INTERFACE {led_r_8bits} \
   CONFIG.GPIO_BOARD_INTERFACE {led_g_8bits} \
   CONFIG.USE_BOARD_FLOW {true} \
 ] $axi_gpio_led

  # Create instance: axi_interconnect_pl -- the PL control smartconnect:
  # M00 rfdc, M01 axi_gpio_led, M02 MTS_clk_wiz, M03 axi_intp, then the
  # eth100g slaves (v49_eth100g_slaves)
  set slaves [v49_eth100g_slaves $nch]
  set axi_interconnect_pl [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:smartconnect:1.0] axi_interconnect_pl ]
  set_property -dict [ list \
   CONFIG.NUM_MI [expr {4 + [llength $slaves]}] \
   CONFIG.NUM_SI {1} \
 ] $axi_interconnect_pl

  # Create instance: axi_intp, and set properties
  set axi_intp [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:axi_intc:4.1] axi_intp ]

  # Create instance: dac_adc_clk_aresetn, and set properties
  set dac_adc_clk_aresetn [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:proc_sys_reset:5.0] dac_adc_clk_aresetn ]

  # Create instance: intp_concat -- In0 MTS_clk_wiz, In1 rfdc
  set intp_concat [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:xlconcat:2.1] intp_concat ]

  # Create instance: proc_sys_reset_pl, and set properties
  set proc_sys_reset_pl [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:proc_sys_reset:5.0] proc_sys_reset_pl ]

  # Create instance: rfdc
  create_hier_cell_rfdc [current_bd_instance .] rfdc $nch

  # Create instance: eth100g -- the 100GbE / UHD data plane
  create_hier_cell_eth100g [current_bd_instance .] eth100g $nch [dict get $g beat_w] [dict get $g bf_pipe] \
    [dict get $g spc] [dict get $g rate_k]

  # Create instance: zynq_ultra_ps_e, and set properties
  set zynq_ultra_ps_e [ create_bd_cell -type ip -vlnv [v49_vlnv xilinx.com:ip:zynq_ultra_ps_e:3.3] zynq_ultra_ps_e ]
  set_property -dict [ list \
   CONFIG.CAN0_BOARD_INTERFACE {custom} \
   CONFIG.CAN1_BOARD_INTERFACE {custom} \
   CONFIG.CSU_BOARD_INTERFACE {custom} \
   CONFIG.DP_BOARD_INTERFACE {custom} \
   CONFIG.GEM0_BOARD_INTERFACE {custom} \
   CONFIG.GEM1_BOARD_INTERFACE {custom} \
   CONFIG.GEM2_BOARD_INTERFACE {custom} \
   CONFIG.GEM3_BOARD_INTERFACE {custom} \
   CONFIG.GPIO_BOARD_INTERFACE {custom} \
   CONFIG.IIC0_BOARD_INTERFACE {custom} \
   CONFIG.IIC1_BOARD_INTERFACE {custom} \
   CONFIG.NAND_BOARD_INTERFACE {custom} \
   CONFIG.PCIE_BOARD_INTERFACE {custom} \
   CONFIG.PJTAG_BOARD_INTERFACE {custom} \
   CONFIG.PMU_BOARD_INTERFACE {custom} \
   CONFIG.PSU_BANK_0_IO_STANDARD {LVCMOS18} \
   CONFIG.PSU_BANK_1_IO_STANDARD {LVCMOS18} \
   CONFIG.PSU_BANK_2_IO_STANDARD {LVCMOS18} \
   CONFIG.PSU_BANK_3_IO_STANDARD {LVCMOS33} \
   CONFIG.PSU_DDR_RAM_HIGHADDR {0xFFFFFFFF} \
   CONFIG.PSU_DDR_RAM_HIGHADDR_OFFSET {0x800000000} \
   CONFIG.PSU_DDR_RAM_LOWADDR_OFFSET {0x80000000} \
   CONFIG.PSU_DYNAMIC_DDR_CONFIG_EN {0} \
   CONFIG.PSU_IMPORT_BOARD_PRESET {} \
   CONFIG.PSU_MIO_0_DIRECTION {out} \
   CONFIG.PSU_MIO_0_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_0_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_0_POLARITY {Default} \
   CONFIG.PSU_MIO_0_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_0_SLEW {fast} \
   CONFIG.PSU_MIO_10_DIRECTION {inout} \
   CONFIG.PSU_MIO_10_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_10_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_10_POLARITY {Default} \
   CONFIG.PSU_MIO_10_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_10_SLEW {fast} \
   CONFIG.PSU_MIO_11_DIRECTION {inout} \
   CONFIG.PSU_MIO_11_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_11_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_11_POLARITY {Default} \
   CONFIG.PSU_MIO_11_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_11_SLEW {fast} \
   CONFIG.PSU_MIO_12_DIRECTION {out} \
   CONFIG.PSU_MIO_12_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_12_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_12_POLARITY {Default} \
   CONFIG.PSU_MIO_12_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_12_SLEW {fast} \
   CONFIG.PSU_MIO_13_DIRECTION {inout} \
   CONFIG.PSU_MIO_13_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_13_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_13_POLARITY {Default} \
   CONFIG.PSU_MIO_13_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_13_SLEW {fast} \
   CONFIG.PSU_MIO_14_DIRECTION {inout} \
   CONFIG.PSU_MIO_14_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_14_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_14_POLARITY {Default} \
   CONFIG.PSU_MIO_14_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_14_SLEW {fast} \
   CONFIG.PSU_MIO_15_DIRECTION {inout} \
   CONFIG.PSU_MIO_15_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_15_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_15_POLARITY {Default} \
   CONFIG.PSU_MIO_15_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_15_SLEW {fast} \
   CONFIG.PSU_MIO_16_DIRECTION {inout} \
   CONFIG.PSU_MIO_16_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_16_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_16_POLARITY {Default} \
   CONFIG.PSU_MIO_16_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_16_SLEW {fast} \
   CONFIG.PSU_MIO_17_DIRECTION {inout} \
   CONFIG.PSU_MIO_17_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_17_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_17_POLARITY {Default} \
   CONFIG.PSU_MIO_17_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_17_SLEW {fast} \
   CONFIG.PSU_MIO_18_DIRECTION {in} \
   CONFIG.PSU_MIO_18_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_18_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_18_POLARITY {Default} \
   CONFIG.PSU_MIO_18_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_18_SLEW {fast} \
   CONFIG.PSU_MIO_19_DIRECTION {out} \
   CONFIG.PSU_MIO_19_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_19_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_19_POLARITY {Default} \
   CONFIG.PSU_MIO_19_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_19_SLEW {fast} \
   CONFIG.PSU_MIO_1_DIRECTION {inout} \
   CONFIG.PSU_MIO_1_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_1_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_1_POLARITY {Default} \
   CONFIG.PSU_MIO_1_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_1_SLEW {fast} \
   CONFIG.PSU_MIO_20_DIRECTION {inout} \
   CONFIG.PSU_MIO_20_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_20_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_20_POLARITY {Default} \
   CONFIG.PSU_MIO_20_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_20_SLEW {fast} \
   CONFIG.PSU_MIO_21_DIRECTION {inout} \
   CONFIG.PSU_MIO_21_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_21_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_21_POLARITY {Default} \
   CONFIG.PSU_MIO_21_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_21_SLEW {fast} \
   CONFIG.PSU_MIO_22_DIRECTION {inout} \
   CONFIG.PSU_MIO_22_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_22_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_22_POLARITY {Default} \
   CONFIG.PSU_MIO_22_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_22_SLEW {fast} \
   CONFIG.PSU_MIO_23_DIRECTION {inout} \
   CONFIG.PSU_MIO_23_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_23_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_23_POLARITY {Default} \
   CONFIG.PSU_MIO_23_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_23_SLEW {fast} \
   CONFIG.PSU_MIO_24_DIRECTION {inout} \
   CONFIG.PSU_MIO_24_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_24_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_24_POLARITY {Default} \
   CONFIG.PSU_MIO_24_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_24_SLEW {fast} \
   CONFIG.PSU_MIO_25_DIRECTION {inout} \
   CONFIG.PSU_MIO_25_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_25_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_25_POLARITY {Default} \
   CONFIG.PSU_MIO_25_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_25_SLEW {fast} \
   CONFIG.PSU_MIO_26_DIRECTION {inout} \
   CONFIG.PSU_MIO_26_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_26_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_26_POLARITY {Default} \
   CONFIG.PSU_MIO_26_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_26_SLEW {fast} \
   CONFIG.PSU_MIO_27_DIRECTION {out} \
   CONFIG.PSU_MIO_27_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_27_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_27_POLARITY {Default} \
   CONFIG.PSU_MIO_27_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_27_SLEW {fast} \
   CONFIG.PSU_MIO_28_DIRECTION {in} \
   CONFIG.PSU_MIO_28_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_28_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_28_POLARITY {Default} \
   CONFIG.PSU_MIO_28_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_28_SLEW {fast} \
   CONFIG.PSU_MIO_29_DIRECTION {out} \
   CONFIG.PSU_MIO_29_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_29_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_29_POLARITY {Default} \
   CONFIG.PSU_MIO_29_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_29_SLEW {fast} \
   CONFIG.PSU_MIO_2_DIRECTION {inout} \
   CONFIG.PSU_MIO_2_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_2_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_2_POLARITY {Default} \
   CONFIG.PSU_MIO_2_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_2_SLEW {fast} \
   CONFIG.PSU_MIO_30_DIRECTION {in} \
   CONFIG.PSU_MIO_30_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_30_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_30_POLARITY {Default} \
   CONFIG.PSU_MIO_30_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_30_SLEW {fast} \
   CONFIG.PSU_MIO_31_DIRECTION {inout} \
   CONFIG.PSU_MIO_31_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_31_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_31_POLARITY {Default} \
   CONFIG.PSU_MIO_31_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_31_SLEW {fast} \
   CONFIG.PSU_MIO_32_DIRECTION {out} \
   CONFIG.PSU_MIO_32_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_32_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_32_POLARITY {Default} \
   CONFIG.PSU_MIO_32_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_32_SLEW {fast} \
   CONFIG.PSU_MIO_33_DIRECTION {out} \
   CONFIG.PSU_MIO_33_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_33_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_33_POLARITY {Default} \
   CONFIG.PSU_MIO_33_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_33_SLEW {fast} \
   CONFIG.PSU_MIO_34_DIRECTION {out} \
   CONFIG.PSU_MIO_34_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_34_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_34_POLARITY {Default} \
   CONFIG.PSU_MIO_34_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_34_SLEW {fast} \
   CONFIG.PSU_MIO_35_DIRECTION {out} \
   CONFIG.PSU_MIO_35_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_35_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_35_POLARITY {Default} \
   CONFIG.PSU_MIO_35_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_35_SLEW {fast} \
   CONFIG.PSU_MIO_36_DIRECTION {out} \
   CONFIG.PSU_MIO_36_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_36_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_36_POLARITY {Default} \
   CONFIG.PSU_MIO_36_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_36_SLEW {fast} \
   CONFIG.PSU_MIO_37_DIRECTION {out} \
   CONFIG.PSU_MIO_37_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_37_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_37_POLARITY {Default} \
   CONFIG.PSU_MIO_37_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_37_SLEW {fast} \
   CONFIG.PSU_MIO_38_DIRECTION {inout} \
   CONFIG.PSU_MIO_38_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_38_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_38_POLARITY {Default} \
   CONFIG.PSU_MIO_38_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_38_SLEW {fast} \
   CONFIG.PSU_MIO_39_DIRECTION {inout} \
   CONFIG.PSU_MIO_39_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_39_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_39_POLARITY {Default} \
   CONFIG.PSU_MIO_39_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_39_SLEW {fast} \
   CONFIG.PSU_MIO_3_DIRECTION {inout} \
   CONFIG.PSU_MIO_3_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_3_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_3_POLARITY {Default} \
   CONFIG.PSU_MIO_3_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_3_SLEW {fast} \
   CONFIG.PSU_MIO_40_DIRECTION {inout} \
   CONFIG.PSU_MIO_40_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_40_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_40_POLARITY {Default} \
   CONFIG.PSU_MIO_40_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_40_SLEW {fast} \
   CONFIG.PSU_MIO_41_DIRECTION {inout} \
   CONFIG.PSU_MIO_41_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_41_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_41_POLARITY {Default} \
   CONFIG.PSU_MIO_41_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_41_SLEW {fast} \
   CONFIG.PSU_MIO_42_DIRECTION {inout} \
   CONFIG.PSU_MIO_42_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_42_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_42_POLARITY {Default} \
   CONFIG.PSU_MIO_42_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_42_SLEW {fast} \
   CONFIG.PSU_MIO_43_DIRECTION {inout} \
   CONFIG.PSU_MIO_43_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_43_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_43_POLARITY {Default} \
   CONFIG.PSU_MIO_43_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_43_SLEW {fast} \
   CONFIG.PSU_MIO_44_DIRECTION {inout} \
   CONFIG.PSU_MIO_44_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_44_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_44_POLARITY {Default} \
   CONFIG.PSU_MIO_44_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_44_SLEW {fast} \
   CONFIG.PSU_MIO_45_DIRECTION {in} \
   CONFIG.PSU_MIO_45_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_45_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_45_POLARITY {Default} \
   CONFIG.PSU_MIO_45_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_45_SLEW {fast} \
   CONFIG.PSU_MIO_46_DIRECTION {inout} \
   CONFIG.PSU_MIO_46_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_46_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_46_POLARITY {Default} \
   CONFIG.PSU_MIO_46_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_46_SLEW {fast} \
   CONFIG.PSU_MIO_47_DIRECTION {inout} \
   CONFIG.PSU_MIO_47_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_47_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_47_POLARITY {Default} \
   CONFIG.PSU_MIO_47_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_47_SLEW {fast} \
   CONFIG.PSU_MIO_48_DIRECTION {inout} \
   CONFIG.PSU_MIO_48_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_48_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_48_POLARITY {Default} \
   CONFIG.PSU_MIO_48_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_48_SLEW {fast} \
   CONFIG.PSU_MIO_49_DIRECTION {inout} \
   CONFIG.PSU_MIO_49_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_49_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_49_POLARITY {Default} \
   CONFIG.PSU_MIO_49_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_49_SLEW {fast} \
   CONFIG.PSU_MIO_4_DIRECTION {inout} \
   CONFIG.PSU_MIO_4_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_4_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_4_POLARITY {Default} \
   CONFIG.PSU_MIO_4_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_4_SLEW {fast} \
   CONFIG.PSU_MIO_50_DIRECTION {inout} \
   CONFIG.PSU_MIO_50_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_50_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_50_POLARITY {Default} \
   CONFIG.PSU_MIO_50_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_50_SLEW {fast} \
   CONFIG.PSU_MIO_51_DIRECTION {out} \
   CONFIG.PSU_MIO_51_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_51_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_51_POLARITY {Default} \
   CONFIG.PSU_MIO_51_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_51_SLEW {fast} \
   CONFIG.PSU_MIO_52_DIRECTION {in} \
   CONFIG.PSU_MIO_52_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_52_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_52_POLARITY {Default} \
   CONFIG.PSU_MIO_52_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_52_SLEW {fast} \
   CONFIG.PSU_MIO_53_DIRECTION {in} \
   CONFIG.PSU_MIO_53_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_53_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_53_POLARITY {Default} \
   CONFIG.PSU_MIO_53_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_53_SLEW {fast} \
   CONFIG.PSU_MIO_54_DIRECTION {inout} \
   CONFIG.PSU_MIO_54_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_54_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_54_POLARITY {Default} \
   CONFIG.PSU_MIO_54_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_54_SLEW {fast} \
   CONFIG.PSU_MIO_55_DIRECTION {in} \
   CONFIG.PSU_MIO_55_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_55_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_55_POLARITY {Default} \
   CONFIG.PSU_MIO_55_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_55_SLEW {fast} \
   CONFIG.PSU_MIO_56_DIRECTION {inout} \
   CONFIG.PSU_MIO_56_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_56_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_56_POLARITY {Default} \
   CONFIG.PSU_MIO_56_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_56_SLEW {fast} \
   CONFIG.PSU_MIO_57_DIRECTION {inout} \
   CONFIG.PSU_MIO_57_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_57_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_57_POLARITY {Default} \
   CONFIG.PSU_MIO_57_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_57_SLEW {fast} \
   CONFIG.PSU_MIO_58_DIRECTION {out} \
   CONFIG.PSU_MIO_58_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_58_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_58_POLARITY {Default} \
   CONFIG.PSU_MIO_58_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_58_SLEW {fast} \
   CONFIG.PSU_MIO_59_DIRECTION {inout} \
   CONFIG.PSU_MIO_59_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_59_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_59_POLARITY {Default} \
   CONFIG.PSU_MIO_59_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_59_SLEW {fast} \
   CONFIG.PSU_MIO_5_DIRECTION {out} \
   CONFIG.PSU_MIO_5_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_5_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_5_POLARITY {Default} \
   CONFIG.PSU_MIO_5_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_5_SLEW {fast} \
   CONFIG.PSU_MIO_60_DIRECTION {inout} \
   CONFIG.PSU_MIO_60_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_60_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_60_POLARITY {Default} \
   CONFIG.PSU_MIO_60_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_60_SLEW {fast} \
   CONFIG.PSU_MIO_61_DIRECTION {inout} \
   CONFIG.PSU_MIO_61_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_61_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_61_POLARITY {Default} \
   CONFIG.PSU_MIO_61_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_61_SLEW {fast} \
   CONFIG.PSU_MIO_62_DIRECTION {inout} \
   CONFIG.PSU_MIO_62_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_62_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_62_POLARITY {Default} \
   CONFIG.PSU_MIO_62_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_62_SLEW {fast} \
   CONFIG.PSU_MIO_63_DIRECTION {inout} \
   CONFIG.PSU_MIO_63_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_63_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_63_POLARITY {Default} \
   CONFIG.PSU_MIO_63_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_63_SLEW {fast} \
   CONFIG.PSU_MIO_64_DIRECTION {out} \
   CONFIG.PSU_MIO_64_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_64_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_64_POLARITY {Default} \
   CONFIG.PSU_MIO_64_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_64_SLEW {fast} \
   CONFIG.PSU_MIO_65_DIRECTION {out} \
   CONFIG.PSU_MIO_65_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_65_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_65_POLARITY {Default} \
   CONFIG.PSU_MIO_65_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_65_SLEW {fast} \
   CONFIG.PSU_MIO_66_DIRECTION {out} \
   CONFIG.PSU_MIO_66_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_66_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_66_POLARITY {Default} \
   CONFIG.PSU_MIO_66_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_66_SLEW {fast} \
   CONFIG.PSU_MIO_67_DIRECTION {out} \
   CONFIG.PSU_MIO_67_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_67_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_67_POLARITY {Default} \
   CONFIG.PSU_MIO_67_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_67_SLEW {fast} \
   CONFIG.PSU_MIO_68_DIRECTION {out} \
   CONFIG.PSU_MIO_68_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_68_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_68_POLARITY {Default} \
   CONFIG.PSU_MIO_68_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_68_SLEW {fast} \
   CONFIG.PSU_MIO_69_DIRECTION {out} \
   CONFIG.PSU_MIO_69_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_69_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_69_POLARITY {Default} \
   CONFIG.PSU_MIO_69_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_69_SLEW {fast} \
   CONFIG.PSU_MIO_6_DIRECTION {out} \
   CONFIG.PSU_MIO_6_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_6_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_6_POLARITY {Default} \
   CONFIG.PSU_MIO_6_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_6_SLEW {fast} \
   CONFIG.PSU_MIO_70_DIRECTION {in} \
   CONFIG.PSU_MIO_70_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_70_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_70_POLARITY {Default} \
   CONFIG.PSU_MIO_70_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_70_SLEW {fast} \
   CONFIG.PSU_MIO_71_DIRECTION {in} \
   CONFIG.PSU_MIO_71_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_71_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_71_POLARITY {Default} \
   CONFIG.PSU_MIO_71_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_71_SLEW {fast} \
   CONFIG.PSU_MIO_72_DIRECTION {in} \
   CONFIG.PSU_MIO_72_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_72_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_72_POLARITY {Default} \
   CONFIG.PSU_MIO_72_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_72_SLEW {fast} \
   CONFIG.PSU_MIO_73_DIRECTION {in} \
   CONFIG.PSU_MIO_73_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_73_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_73_POLARITY {Default} \
   CONFIG.PSU_MIO_73_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_73_SLEW {fast} \
   CONFIG.PSU_MIO_74_DIRECTION {in} \
   CONFIG.PSU_MIO_74_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_74_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_74_POLARITY {Default} \
   CONFIG.PSU_MIO_74_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_74_SLEW {fast} \
   CONFIG.PSU_MIO_75_DIRECTION {in} \
   CONFIG.PSU_MIO_75_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_75_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_75_POLARITY {Default} \
   CONFIG.PSU_MIO_75_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_75_SLEW {fast} \
   CONFIG.PSU_MIO_76_DIRECTION {out} \
   CONFIG.PSU_MIO_76_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_76_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_76_POLARITY {Default} \
   CONFIG.PSU_MIO_76_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_76_SLEW {fast} \
   CONFIG.PSU_MIO_77_DIRECTION {inout} \
   CONFIG.PSU_MIO_77_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_77_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_77_POLARITY {Default} \
   CONFIG.PSU_MIO_77_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_77_SLEW {fast} \
   CONFIG.PSU_MIO_7_DIRECTION {out} \
   CONFIG.PSU_MIO_7_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_7_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_7_POLARITY {Default} \
   CONFIG.PSU_MIO_7_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_7_SLEW {fast} \
   CONFIG.PSU_MIO_8_DIRECTION {inout} \
   CONFIG.PSU_MIO_8_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_8_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_8_POLARITY {Default} \
   CONFIG.PSU_MIO_8_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_8_SLEW {fast} \
   CONFIG.PSU_MIO_9_DIRECTION {inout} \
   CONFIG.PSU_MIO_9_DRIVE_STRENGTH {12} \
   CONFIG.PSU_MIO_9_INPUT_TYPE {cmos} \
   CONFIG.PSU_MIO_9_POLARITY {Default} \
   CONFIG.PSU_MIO_9_PULLUPDOWN {pullup} \
   CONFIG.PSU_MIO_9_SLEW {fast} \
   CONFIG.PSU_MIO_TREE_PERIPHERALS {Quad SPI Flash#Quad SPI Flash#Quad SPI Flash#Quad SPI Flash#Quad SPI Flash#Quad\
SPI Flash#Feedback Clk#Quad SPI Flash#Quad SPI Flash#Quad SPI Flash#Quad SPI\
Flash#Quad SPI Flash#Quad SPI Flash#GPIO0 MIO#I2C 0#I2C 0#I2C 1#I2C 1#UART\
0#UART 0#GPIO0 MIO#GPIO0 MIO#GPIO0 MIO#GPIO0 MIO#GPIO0 MIO#GPIO0 MIO#GPIO1\
MIO#DPAUX#DPAUX#DPAUX#DPAUX#GPIO1 MIO#PMU GPO 0#PMU GPO 1#PMU GPO 2#PMU GPO\
3#PMU GPO 4#PMU GPO 5#GPIO1 MIO#SD 1#SD 1#SD 1#SD 1#GPIO1 MIO#GPIO1 MIO#SD 1#SD\
1#SD 1#SD 1#SD 1#SD 1#SD 1#USB 0#USB 0#USB 0#USB 0#USB 0#USB 0#USB 0#USB 0#USB\
0#USB 0#USB 0#USB 0#Gem 3#Gem 3#Gem 3#Gem 3#Gem 3#Gem 3#Gem 3#Gem 3#Gem 3#Gem\
3#Gem 3#Gem 3#MDIO 3#MDIO 3}\
   CONFIG.PSU_MIO_TREE_SIGNALS {sclk_out#miso_mo1#mo2#mo3#mosi_mi0#n_ss_out#clk_for_lpbk#n_ss_out_upper#mo_upper[0]#mo_upper[1]#mo_upper[2]#mo_upper[3]#sclk_out_upper#gpio0[13]#scl_out#sda_out#scl_out#sda_out#rxd#txd#gpio0[20]#gpio0[21]#gpio0[22]#gpio0[23]#gpio0[24]#gpio0[25]#gpio1[26]#dp_aux_data_out#dp_hot_plug_detect#dp_aux_data_oe#dp_aux_data_in#gpio1[31]#gpo[0]#gpo[1]#gpo[2]#gpo[3]#gpo[4]#gpo[5]#gpio1[38]#sdio1_data_out[4]#sdio1_data_out[5]#sdio1_data_out[6]#sdio1_data_out[7]#gpio1[43]#gpio1[44]#sdio1_cd_n#sdio1_data_out[0]#sdio1_data_out[1]#sdio1_data_out[2]#sdio1_data_out[3]#sdio1_cmd_out#sdio1_clk_out#ulpi_clk_in#ulpi_dir#ulpi_tx_data[2]#ulpi_nxt#ulpi_tx_data[0]#ulpi_tx_data[1]#ulpi_stp#ulpi_tx_data[3]#ulpi_tx_data[4]#ulpi_tx_data[5]#ulpi_tx_data[6]#ulpi_tx_data[7]#rgmii_tx_clk#rgmii_txd[0]#rgmii_txd[1]#rgmii_txd[2]#rgmii_txd[3]#rgmii_tx_ctl#rgmii_rx_clk#rgmii_rxd[0]#rgmii_rxd[1]#rgmii_rxd[2]#rgmii_rxd[3]#rgmii_rx_ctl#gem3_mdc#gem3_mdio_out}\
   CONFIG.PSU_PERIPHERAL_BOARD_PRESET {} \
   CONFIG.PSU_SD0_INTERNAL_BUS_WIDTH {8} \
   CONFIG.PSU_SD1_INTERNAL_BUS_WIDTH {8} \
   CONFIG.PSU_SMC_CYCLE_T0 {NA} \
   CONFIG.PSU_SMC_CYCLE_T1 {NA} \
   CONFIG.PSU_SMC_CYCLE_T2 {NA} \
   CONFIG.PSU_SMC_CYCLE_T3 {NA} \
   CONFIG.PSU_SMC_CYCLE_T4 {NA} \
   CONFIG.PSU_SMC_CYCLE_T5 {NA} \
   CONFIG.PSU_SMC_CYCLE_T6 {NA} \
   CONFIG.PSU_USB3__DUAL_CLOCK_ENABLE {1} \
   CONFIG.PSU_VALUE_SILVERSION {3} \
   CONFIG.PSU__ACPU0__POWER__ON {1} \
   CONFIG.PSU__ACPU1__POWER__ON {1} \
   CONFIG.PSU__ACPU2__POWER__ON {1} \
   CONFIG.PSU__ACPU3__POWER__ON {1} \
   CONFIG.PSU__ACTUAL__IP {1} \
   CONFIG.PSU__ACT_DDR_FREQ_MHZ {1066.656006} \
   CONFIG.PSU__AFI0_COHERENCY {0} \
   CONFIG.PSU__AFI1_COHERENCY {0} \
   CONFIG.PSU__AUX_REF_CLK__FREQMHZ {33.333} \
   CONFIG.PSU__CAN0_LOOP_CAN1__ENABLE {0} \
   CONFIG.PSU__CAN0__GRP_CLK__ENABLE {0} \
   CONFIG.PSU__CAN0__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__CAN1__GRP_CLK__ENABLE {0} \
   CONFIG.PSU__CAN1__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__CRF_APB__ACPU_CTRL__ACT_FREQMHZ {1199.988037} \
   CONFIG.PSU__CRF_APB__ACPU_CTRL__DIVISOR0 {1} \
   CONFIG.PSU__CRF_APB__ACPU_CTRL__FREQMHZ {1200} \
   CONFIG.PSU__CRF_APB__ACPU_CTRL__SRCSEL {APLL} \
   CONFIG.PSU__CRF_APB__ACPU__FRAC_ENABLED {0} \
   CONFIG.PSU__CRF_APB__AFI0_REF_CTRL__ACT_FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI0_REF_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__AFI0_REF_CTRL__FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI0_REF_CTRL__SRCSEL {DPLL} \
   CONFIG.PSU__CRF_APB__AFI0_REF__ENABLE {0} \
   CONFIG.PSU__CRF_APB__AFI1_REF_CTRL__ACT_FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI1_REF_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__AFI1_REF_CTRL__FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI1_REF_CTRL__SRCSEL {DPLL} \
   CONFIG.PSU__CRF_APB__AFI1_REF__ENABLE {0} \
   CONFIG.PSU__CRF_APB__AFI2_REF_CTRL__ACT_FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI2_REF_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__AFI2_REF_CTRL__FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI2_REF_CTRL__SRCSEL {DPLL} \
   CONFIG.PSU__CRF_APB__AFI2_REF__ENABLE {0} \
   CONFIG.PSU__CRF_APB__AFI3_REF_CTRL__ACT_FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI3_REF_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__AFI3_REF_CTRL__FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI3_REF_CTRL__SRCSEL {DPLL} \
   CONFIG.PSU__CRF_APB__AFI3_REF__ENABLE {0} \
   CONFIG.PSU__CRF_APB__AFI4_REF_CTRL__ACT_FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI4_REF_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__AFI4_REF_CTRL__FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI4_REF_CTRL__SRCSEL {DPLL} \
   CONFIG.PSU__CRF_APB__AFI4_REF__ENABLE {0} \
   CONFIG.PSU__CRF_APB__AFI5_REF_CTRL__ACT_FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI5_REF_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__AFI5_REF_CTRL__FREQMHZ {667} \
   CONFIG.PSU__CRF_APB__AFI5_REF_CTRL__SRCSEL {DPLL} \
   CONFIG.PSU__CRF_APB__AFI5_REF__ENABLE {0} \
   CONFIG.PSU__CRF_APB__APLL_CTRL__DIV2 {1} \
   CONFIG.PSU__CRF_APB__APLL_CTRL__FBDIV {72} \
   CONFIG.PSU__CRF_APB__APLL_CTRL__FRACDATA {0.000000} \
   CONFIG.PSU__CRF_APB__APLL_CTRL__FRACFREQ {27.138} \
   CONFIG.PSU__CRF_APB__APLL_CTRL__SRCSEL {PSS_REF_CLK} \
   CONFIG.PSU__CRF_APB__APLL_FRAC_CFG__ENABLED {0} \
   CONFIG.PSU__CRF_APB__APLL_TO_LPD_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRF_APB__APM_CTRL__ACT_FREQMHZ {1} \
   CONFIG.PSU__CRF_APB__APM_CTRL__DIVISOR0 {1} \
   CONFIG.PSU__CRF_APB__APM_CTRL__FREQMHZ {1} \
   CONFIG.PSU__CRF_APB__DBG_FPD_CTRL__ACT_FREQMHZ {249.997498} \
   CONFIG.PSU__CRF_APB__DBG_FPD_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__DBG_FPD_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRF_APB__DBG_FPD_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRF_APB__DBG_TRACE_CTRL__ACT_FREQMHZ {250} \
   CONFIG.PSU__CRF_APB__DBG_TRACE_CTRL__DIVISOR0 {5} \
   CONFIG.PSU__CRF_APB__DBG_TRACE_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRF_APB__DBG_TRACE_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRF_APB__DBG_TSTMP_CTRL__ACT_FREQMHZ {249.997498} \
   CONFIG.PSU__CRF_APB__DBG_TSTMP_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__DBG_TSTMP_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRF_APB__DBG_TSTMP_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRF_APB__DDR_CTRL__ACT_FREQMHZ {533.328003} \
   CONFIG.PSU__CRF_APB__DDR_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__DDR_CTRL__FREQMHZ {1067} \
   CONFIG.PSU__CRF_APB__DDR_CTRL__SRCSEL {DPLL} \
   CONFIG.PSU__CRF_APB__DPDMA_REF_CTRL__ACT_FREQMHZ {599.994019} \
   CONFIG.PSU__CRF_APB__DPDMA_REF_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__DPDMA_REF_CTRL__FREQMHZ {600} \
   CONFIG.PSU__CRF_APB__DPDMA_REF_CTRL__SRCSEL {APLL} \
   CONFIG.PSU__CRF_APB__DPLL_CTRL__DIV2 {1} \
   CONFIG.PSU__CRF_APB__DPLL_CTRL__FBDIV {64} \
   CONFIG.PSU__CRF_APB__DPLL_CTRL__FRACDATA {0.000000} \
   CONFIG.PSU__CRF_APB__DPLL_CTRL__FRACFREQ {27.138} \
   CONFIG.PSU__CRF_APB__DPLL_CTRL__SRCSEL {PSS_REF_CLK} \
   CONFIG.PSU__CRF_APB__DPLL_FRAC_CFG__ENABLED {0} \
   CONFIG.PSU__CRF_APB__DPLL_TO_LPD_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__DP_AUDIO_REF_CTRL__ACT_FREQMHZ {24.999750} \
   CONFIG.PSU__CRF_APB__DP_AUDIO_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRF_APB__DP_AUDIO_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRF_APB__DP_AUDIO_REF_CTRL__FREQMHZ {25} \
   CONFIG.PSU__CRF_APB__DP_AUDIO_REF_CTRL__SRCSEL {RPLL} \
   CONFIG.PSU__CRF_APB__DP_AUDIO__FRAC_ENABLED {0} \
   CONFIG.PSU__CRF_APB__DP_STC_REF_CTRL__ACT_FREQMHZ {26.785446} \
   CONFIG.PSU__CRF_APB__DP_STC_REF_CTRL__DIVISOR0 {14} \
   CONFIG.PSU__CRF_APB__DP_STC_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRF_APB__DP_STC_REF_CTRL__FREQMHZ {27} \
   CONFIG.PSU__CRF_APB__DP_STC_REF_CTRL__SRCSEL {RPLL} \
   CONFIG.PSU__CRF_APB__DP_VIDEO_REF_CTRL__ACT_FREQMHZ {299.997009} \
   CONFIG.PSU__CRF_APB__DP_VIDEO_REF_CTRL__DIVISOR0 {5} \
   CONFIG.PSU__CRF_APB__DP_VIDEO_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRF_APB__DP_VIDEO_REF_CTRL__FREQMHZ {300} \
   CONFIG.PSU__CRF_APB__DP_VIDEO_REF_CTRL__SRCSEL {VPLL} \
   CONFIG.PSU__CRF_APB__DP_VIDEO__FRAC_ENABLED {0} \
   CONFIG.PSU__CRF_APB__GDMA_REF_CTRL__ACT_FREQMHZ {599.994019} \
   CONFIG.PSU__CRF_APB__GDMA_REF_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__GDMA_REF_CTRL__FREQMHZ {600} \
   CONFIG.PSU__CRF_APB__GDMA_REF_CTRL__SRCSEL {APLL} \
   CONFIG.PSU__CRF_APB__GPU_REF_CTRL__ACT_FREQMHZ {0} \
   CONFIG.PSU__CRF_APB__GPU_REF_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRF_APB__GPU_REF_CTRL__FREQMHZ {500} \
   CONFIG.PSU__CRF_APB__GPU_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRF_APB__GTGREF0_REF_CTRL__ACT_FREQMHZ {-1} \
   CONFIG.PSU__CRF_APB__GTGREF0_REF_CTRL__DIVISOR0 {-1} \
   CONFIG.PSU__CRF_APB__GTGREF0_REF_CTRL__FREQMHZ {-1} \
   CONFIG.PSU__CRF_APB__GTGREF0_REF_CTRL__SRCSEL {NA} \
   CONFIG.PSU__CRF_APB__GTGREF0__ENABLE {NA} \
   CONFIG.PSU__CRF_APB__PCIE_REF_CTRL__ACT_FREQMHZ {250} \
   CONFIG.PSU__CRF_APB__PCIE_REF_CTRL__DIVISOR0 {6} \
   CONFIG.PSU__CRF_APB__PCIE_REF_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRF_APB__PCIE_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRF_APB__SATA_REF_CTRL__ACT_FREQMHZ {249.997498} \
   CONFIG.PSU__CRF_APB__SATA_REF_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__SATA_REF_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRF_APB__SATA_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRF_APB__TOPSW_LSBUS_CTRL__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__CRF_APB__TOPSW_LSBUS_CTRL__DIVISOR0 {5} \
   CONFIG.PSU__CRF_APB__TOPSW_LSBUS_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRF_APB__TOPSW_LSBUS_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRF_APB__TOPSW_MAIN_CTRL__ACT_FREQMHZ {533.328003} \
   CONFIG.PSU__CRF_APB__TOPSW_MAIN_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRF_APB__TOPSW_MAIN_CTRL__FREQMHZ {533.33} \
   CONFIG.PSU__CRF_APB__TOPSW_MAIN_CTRL__SRCSEL {DPLL} \
   CONFIG.PSU__CRF_APB__VPLL_CTRL__DIV2 {1} \
   CONFIG.PSU__CRF_APB__VPLL_CTRL__FBDIV {90} \
   CONFIG.PSU__CRF_APB__VPLL_CTRL__FRACDATA {0.000000} \
   CONFIG.PSU__CRF_APB__VPLL_CTRL__FRACFREQ {27.138} \
   CONFIG.PSU__CRF_APB__VPLL_CTRL__SRCSEL {PSS_REF_CLK} \
   CONFIG.PSU__CRF_APB__VPLL_FRAC_CFG__ENABLED {0} \
   CONFIG.PSU__CRF_APB__VPLL_TO_LPD_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRL_APB__ADMA_REF_CTRL__ACT_FREQMHZ {499.994995} \
   CONFIG.PSU__CRL_APB__ADMA_REF_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRL_APB__ADMA_REF_CTRL__FREQMHZ {500} \
   CONFIG.PSU__CRL_APB__ADMA_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__AFI6_REF_CTRL__ACT_FREQMHZ {500} \
   CONFIG.PSU__CRL_APB__AFI6_REF_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRL_APB__AFI6_REF_CTRL__FREQMHZ {500} \
   CONFIG.PSU__CRL_APB__AFI6_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__AFI6__ENABLE {0} \
   CONFIG.PSU__CRL_APB__AMS_REF_CTRL__ACT_FREQMHZ {49.999500} \
   CONFIG.PSU__CRL_APB__AMS_REF_CTRL__DIVISOR0 {30} \
   CONFIG.PSU__CRL_APB__AMS_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__AMS_REF_CTRL__FREQMHZ {50} \
   CONFIG.PSU__CRL_APB__AMS_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__CAN0_REF_CTRL__ACT_FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__CAN0_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__CAN0_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__CAN0_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__CAN0_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__CAN1_REF_CTRL__ACT_FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__CAN1_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__CAN1_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__CAN1_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__CAN1_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__CPU_R5_CTRL__ACT_FREQMHZ {499.994995} \
   CONFIG.PSU__CRL_APB__CPU_R5_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRL_APB__CPU_R5_CTRL__FREQMHZ {500} \
   CONFIG.PSU__CRL_APB__CPU_R5_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__CSU_PLL_CTRL__ACT_FREQMHZ {180} \
   CONFIG.PSU__CRL_APB__CSU_PLL_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRL_APB__CSU_PLL_CTRL__FREQMHZ {180} \
   CONFIG.PSU__CRL_APB__CSU_PLL_CTRL__SRCSEL {SysOsc} \
   CONFIG.PSU__CRL_APB__DBG_LPD_CTRL__ACT_FREQMHZ {249.997498} \
   CONFIG.PSU__CRL_APB__DBG_LPD_CTRL__DIVISOR0 {6} \
   CONFIG.PSU__CRL_APB__DBG_LPD_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRL_APB__DBG_LPD_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__DEBUG_R5_ATCLK_CTRL__ACT_FREQMHZ {1000} \
   CONFIG.PSU__CRL_APB__DEBUG_R5_ATCLK_CTRL__DIVISOR0 {6} \
   CONFIG.PSU__CRL_APB__DEBUG_R5_ATCLK_CTRL__FREQMHZ {1000} \
   CONFIG.PSU__CRL_APB__DEBUG_R5_ATCLK_CTRL__SRCSEL {RPLL} \
   CONFIG.PSU__CRL_APB__DLL_REF_CTRL__ACT_FREQMHZ {1499.984985} \
   CONFIG.PSU__CRL_APB__DLL_REF_CTRL__FREQMHZ {1500} \
   CONFIG.PSU__CRL_APB__DLL_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__GEM0_REF_CTRL__ACT_FREQMHZ {125} \
   CONFIG.PSU__CRL_APB__GEM0_REF_CTRL__DIVISOR0 {12} \
   CONFIG.PSU__CRL_APB__GEM0_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__GEM0_REF_CTRL__FREQMHZ {125} \
   CONFIG.PSU__CRL_APB__GEM0_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__GEM1_REF_CTRL__ACT_FREQMHZ {125} \
   CONFIG.PSU__CRL_APB__GEM1_REF_CTRL__DIVISOR0 {12} \
   CONFIG.PSU__CRL_APB__GEM1_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__GEM1_REF_CTRL__FREQMHZ {125} \
   CONFIG.PSU__CRL_APB__GEM1_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__GEM2_REF_CTRL__ACT_FREQMHZ {125} \
   CONFIG.PSU__CRL_APB__GEM2_REF_CTRL__DIVISOR0 {12} \
   CONFIG.PSU__CRL_APB__GEM2_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__GEM2_REF_CTRL__FREQMHZ {125} \
   CONFIG.PSU__CRL_APB__GEM2_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__GEM3_REF_CTRL__ACT_FREQMHZ {124.998749} \
   CONFIG.PSU__CRL_APB__GEM3_REF_CTRL__DIVISOR0 {12} \
   CONFIG.PSU__CRL_APB__GEM3_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__GEM3_REF_CTRL__FREQMHZ {125} \
   CONFIG.PSU__CRL_APB__GEM3_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__GEM_TSU_REF_CTRL__ACT_FREQMHZ {249.997498} \
   CONFIG.PSU__CRL_APB__GEM_TSU_REF_CTRL__DIVISOR0 {6} \
   CONFIG.PSU__CRL_APB__GEM_TSU_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__GEM_TSU_REF_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRL_APB__GEM_TSU_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__I2C0_REF_CTRL__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__CRL_APB__I2C0_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__I2C0_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__I2C0_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__I2C0_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__I2C1_REF_CTRL__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__CRL_APB__I2C1_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__I2C1_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__I2C1_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__I2C1_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__IOPLL_CTRL__DIV2 {1} \
   CONFIG.PSU__CRL_APB__IOPLL_CTRL__FBDIV {90} \
   CONFIG.PSU__CRL_APB__IOPLL_CTRL__FRACDATA {0.000000} \
   CONFIG.PSU__CRL_APB__IOPLL_CTRL__FRACFREQ {27.138} \
   CONFIG.PSU__CRL_APB__IOPLL_CTRL__SRCSEL {PSS_REF_CLK} \
   CONFIG.PSU__CRL_APB__IOPLL_FRAC_CFG__ENABLED {0} \
   CONFIG.PSU__CRL_APB__IOPLL_TO_FPD_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRL_APB__IOU_SWITCH_CTRL__ACT_FREQMHZ {249.997498} \
   CONFIG.PSU__CRL_APB__IOU_SWITCH_CTRL__DIVISOR0 {6} \
   CONFIG.PSU__CRL_APB__IOU_SWITCH_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRL_APB__IOU_SWITCH_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__LPD_LSBUS_CTRL__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__CRL_APB__LPD_LSBUS_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__LPD_LSBUS_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__LPD_LSBUS_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__LPD_SWITCH_CTRL__ACT_FREQMHZ {499.994995} \
   CONFIG.PSU__CRL_APB__LPD_SWITCH_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRL_APB__LPD_SWITCH_CTRL__FREQMHZ {500} \
   CONFIG.PSU__CRL_APB__LPD_SWITCH_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__NAND_REF_CTRL__ACT_FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__NAND_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__NAND_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__NAND_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__NAND_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__OCM_MAIN_CTRL__ACT_FREQMHZ {500} \
   CONFIG.PSU__CRL_APB__OCM_MAIN_CTRL__DIVISOR0 {3} \
   CONFIG.PSU__CRL_APB__OCM_MAIN_CTRL__FREQMHZ {500} \
   CONFIG.PSU__CRL_APB__OCM_MAIN_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__PCAP_CTRL__ACT_FREQMHZ {187.498123} \
   CONFIG.PSU__CRL_APB__PCAP_CTRL__DIVISOR0 {8} \
   CONFIG.PSU__CRL_APB__PCAP_CTRL__FREQMHZ {200} \
   CONFIG.PSU__CRL_APB__PCAP_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__PL0_REF_CTRL__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__CRL_APB__PL0_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__PL0_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__PL0_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__PL1_REF_CTRL__ACT_FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__PL1_REF_CTRL__DIVISOR0 {4} \
   CONFIG.PSU__CRL_APB__PL1_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__PL1_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__PL1_REF_CTRL__SRCSEL {RPLL} \
   CONFIG.PSU__CRL_APB__PL2_REF_CTRL__ACT_FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__PL2_REF_CTRL__DIVISOR0 {4} \
   CONFIG.PSU__CRL_APB__PL2_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__PL2_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__PL2_REF_CTRL__SRCSEL {RPLL} \
   CONFIG.PSU__CRL_APB__PL3_REF_CTRL__ACT_FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__PL3_REF_CTRL__DIVISOR0 {4} \
   CONFIG.PSU__CRL_APB__PL3_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__PL3_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__PL3_REF_CTRL__SRCSEL {RPLL} \
   CONFIG.PSU__CRL_APB__QSPI_REF_CTRL__ACT_FREQMHZ {124.998749} \
   CONFIG.PSU__CRL_APB__QSPI_REF_CTRL__DIVISOR0 {12} \
   CONFIG.PSU__CRL_APB__QSPI_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__QSPI_REF_CTRL__FREQMHZ {125} \
   CONFIG.PSU__CRL_APB__QSPI_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__RPLL_CTRL__DIV2 {1} \
   CONFIG.PSU__CRL_APB__RPLL_CTRL__FBDIV {45} \
   CONFIG.PSU__CRL_APB__RPLL_CTRL__FRACDATA {0.000000} \
   CONFIG.PSU__CRL_APB__RPLL_CTRL__FRACFREQ {27.138} \
   CONFIG.PSU__CRL_APB__RPLL_CTRL__SRCSEL {PSS_REF_CLK} \
   CONFIG.PSU__CRL_APB__RPLL_FRAC_CFG__ENABLED {0} \
   CONFIG.PSU__CRL_APB__RPLL_TO_FPD_CTRL__DIVISOR0 {2} \
   CONFIG.PSU__CRL_APB__SDIO0_REF_CTRL__ACT_FREQMHZ {200} \
   CONFIG.PSU__CRL_APB__SDIO0_REF_CTRL__DIVISOR0 {7} \
   CONFIG.PSU__CRL_APB__SDIO0_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__SDIO0_REF_CTRL__FREQMHZ {200} \
   CONFIG.PSU__CRL_APB__SDIO0_REF_CTRL__SRCSEL {RPLL} \
   CONFIG.PSU__CRL_APB__SDIO1_REF_CTRL__ACT_FREQMHZ {187.498123} \
   CONFIG.PSU__CRL_APB__SDIO1_REF_CTRL__DIVISOR0 {8} \
   CONFIG.PSU__CRL_APB__SDIO1_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__SDIO1_REF_CTRL__FREQMHZ {200} \
   CONFIG.PSU__CRL_APB__SDIO1_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__SPI0_REF_CTRL__ACT_FREQMHZ {214} \
   CONFIG.PSU__CRL_APB__SPI0_REF_CTRL__DIVISOR0 {7} \
   CONFIG.PSU__CRL_APB__SPI0_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__SPI0_REF_CTRL__FREQMHZ {200} \
   CONFIG.PSU__CRL_APB__SPI0_REF_CTRL__SRCSEL {RPLL} \
   CONFIG.PSU__CRL_APB__SPI1_REF_CTRL__ACT_FREQMHZ {214} \
   CONFIG.PSU__CRL_APB__SPI1_REF_CTRL__DIVISOR0 {7} \
   CONFIG.PSU__CRL_APB__SPI1_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__SPI1_REF_CTRL__FREQMHZ {200} \
   CONFIG.PSU__CRL_APB__SPI1_REF_CTRL__SRCSEL {RPLL} \
   CONFIG.PSU__CRL_APB__TIMESTAMP_REF_CTRL__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__CRL_APB__TIMESTAMP_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__TIMESTAMP_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__TIMESTAMP_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__UART0_REF_CTRL__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__CRL_APB__UART0_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__UART0_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__UART0_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__UART0_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__UART1_REF_CTRL__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__CRL_APB__UART1_REF_CTRL__DIVISOR0 {15} \
   CONFIG.PSU__CRL_APB__UART1_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__UART1_REF_CTRL__FREQMHZ {100} \
   CONFIG.PSU__CRL_APB__UART1_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__USB0_BUS_REF_CTRL__ACT_FREQMHZ {249.997498} \
   CONFIG.PSU__CRL_APB__USB0_BUS_REF_CTRL__DIVISOR0 {6} \
   CONFIG.PSU__CRL_APB__USB0_BUS_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__USB0_BUS_REF_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRL_APB__USB0_BUS_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__USB1_BUS_REF_CTRL__ACT_FREQMHZ {250} \
   CONFIG.PSU__CRL_APB__USB1_BUS_REF_CTRL__DIVISOR0 {6} \
   CONFIG.PSU__CRL_APB__USB1_BUS_REF_CTRL__DIVISOR1 {1} \
   CONFIG.PSU__CRL_APB__USB1_BUS_REF_CTRL__FREQMHZ {250} \
   CONFIG.PSU__CRL_APB__USB1_BUS_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__USB3_DUAL_REF_CTRL__ACT_FREQMHZ {19.999800} \
   CONFIG.PSU__CRL_APB__USB3_DUAL_REF_CTRL__DIVISOR0 {25} \
   CONFIG.PSU__CRL_APB__USB3_DUAL_REF_CTRL__DIVISOR1 {3} \
   CONFIG.PSU__CRL_APB__USB3_DUAL_REF_CTRL__FREQMHZ {20} \
   CONFIG.PSU__CRL_APB__USB3_DUAL_REF_CTRL__SRCSEL {IOPLL} \
   CONFIG.PSU__CRL_APB__USB3__ENABLE {1} \
   CONFIG.PSU__CSUPMU__PERIPHERAL__VALID {1} \
   CONFIG.PSU__CSU_COHERENCY {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_0__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_0__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_10__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_10__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_11__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_11__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_12__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_12__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_1__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_1__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_2__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_2__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_3__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_3__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_4__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_4__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_5__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_5__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_6__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_6__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_7__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_7__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_8__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_8__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_9__ENABLE {0} \
   CONFIG.PSU__CSU__CSU_TAMPER_9__ERASE_BBRAM {0} \
   CONFIG.PSU__CSU__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__DDRC__ADDR_MIRROR {0} \
   CONFIG.PSU__DDRC__AL {0} \
   CONFIG.PSU__DDRC__BANK_ADDR_COUNT {2} \
   CONFIG.PSU__DDRC__BG_ADDR_COUNT {1} \
   CONFIG.PSU__DDRC__BRC_MAPPING {ROW_BANK_COL} \
   CONFIG.PSU__DDRC__BUS_WIDTH {64 Bit} \
   CONFIG.PSU__DDRC__CL {15} \
   CONFIG.PSU__DDRC__CLOCK_STOP_EN {0} \
   CONFIG.PSU__DDRC__COL_ADDR_COUNT {10} \
   CONFIG.PSU__DDRC__COMPONENTS {UDIMM} \
   CONFIG.PSU__DDRC__CWL {14} \
   CONFIG.PSU__DDRC__DDR3L_T_REF_RANGE {NA} \
   CONFIG.PSU__DDRC__DDR3_T_REF_RANGE {NA} \
   CONFIG.PSU__DDRC__DDR4_ADDR_MAPPING {0} \
   CONFIG.PSU__DDRC__DDR4_CAL_MODE_ENABLE {0} \
   CONFIG.PSU__DDRC__DDR4_CRC_CONTROL {0} \
   CONFIG.PSU__DDRC__DDR4_MAXPWR_SAVING_EN {0} \
   CONFIG.PSU__DDRC__DDR4_T_REF_MODE {0} \
   CONFIG.PSU__DDRC__DDR4_T_REF_RANGE {Normal (0-85)} \
   CONFIG.PSU__DDRC__DEEP_PWR_DOWN_EN {0} \
   CONFIG.PSU__DDRC__DEVICE_CAPACITY {8192 MBits} \
   CONFIG.PSU__DDRC__DIMM_ADDR_MIRROR {0} \
   CONFIG.PSU__DDRC__DM_DBI {DM_NO_DBI} \
   CONFIG.PSU__DDRC__DQMAP_0_3 {0} \
   CONFIG.PSU__DDRC__DQMAP_12_15 {0} \
   CONFIG.PSU__DDRC__DQMAP_16_19 {0} \
   CONFIG.PSU__DDRC__DQMAP_20_23 {0} \
   CONFIG.PSU__DDRC__DQMAP_24_27 {0} \
   CONFIG.PSU__DDRC__DQMAP_28_31 {0} \
   CONFIG.PSU__DDRC__DQMAP_32_35 {0} \
   CONFIG.PSU__DDRC__DQMAP_36_39 {0} \
   CONFIG.PSU__DDRC__DQMAP_40_43 {0} \
   CONFIG.PSU__DDRC__DQMAP_44_47 {0} \
   CONFIG.PSU__DDRC__DQMAP_48_51 {0} \
   CONFIG.PSU__DDRC__DQMAP_4_7 {0} \
   CONFIG.PSU__DDRC__DQMAP_52_55 {0} \
   CONFIG.PSU__DDRC__DQMAP_56_59 {0} \
   CONFIG.PSU__DDRC__DQMAP_60_63 {0} \
   CONFIG.PSU__DDRC__DQMAP_64_67 {0} \
   CONFIG.PSU__DDRC__DQMAP_68_71 {0} \
   CONFIG.PSU__DDRC__DQMAP_8_11 {0} \
   CONFIG.PSU__DDRC__DRAM_WIDTH {16 Bits} \
   CONFIG.PSU__DDRC__ECC {Disabled} \
   CONFIG.PSU__DDRC__ECC_SCRUB {0} \
   CONFIG.PSU__DDRC__ENABLE {1} \
   CONFIG.PSU__DDRC__ENABLE_2T_TIMING {0} \
   CONFIG.PSU__DDRC__ENABLE_DP_SWITCH {0} \
   CONFIG.PSU__DDRC__ENABLE_LP4_HAS_ECC_COMP {0} \
   CONFIG.PSU__DDRC__ENABLE_LP4_SLOWBOOT {0} \
   CONFIG.PSU__DDRC__EN_2ND_CLK {0} \
   CONFIG.PSU__DDRC__FGRM {1X} \
   CONFIG.PSU__DDRC__FREQ_MHZ {1} \
   CONFIG.PSU__DDRC__LPDDR3_DUALRANK_SDP {0} \
   CONFIG.PSU__DDRC__LPDDR3_T_REF_RANGE {NA} \
   CONFIG.PSU__DDRC__LPDDR4_T_REF_RANGE {NA} \
   CONFIG.PSU__DDRC__LP_ASR {manual normal} \
   CONFIG.PSU__DDRC__MEMORY_TYPE {DDR 4} \
   CONFIG.PSU__DDRC__PARITY_ENABLE {0} \
   CONFIG.PSU__DDRC__PER_BANK_REFRESH {0} \
   CONFIG.PSU__DDRC__PHY_DBI_MODE {0} \
   CONFIG.PSU__DDRC__PLL_BYPASS {0} \
   CONFIG.PSU__DDRC__PWR_DOWN_EN {0} \
   CONFIG.PSU__DDRC__RANK_ADDR_COUNT {0} \
   CONFIG.PSU__DDRC__RD_DQS_CENTER {0} \
   CONFIG.PSU__DDRC__ROW_ADDR_COUNT {16} \
   CONFIG.PSU__DDRC__SB_TARGET {15-15-15} \
   CONFIG.PSU__DDRC__SELF_REF_ABORT {0} \
   CONFIG.PSU__DDRC__SPEED_BIN {DDR4_2133P} \
   CONFIG.PSU__DDRC__STATIC_RD_MODE {0} \
   CONFIG.PSU__DDRC__TRAIN_DATA_EYE {1} \
   CONFIG.PSU__DDRC__TRAIN_READ_GATE {1} \
   CONFIG.PSU__DDRC__TRAIN_WRITE_LEVEL {1} \
   CONFIG.PSU__DDRC__T_FAW {30.0} \
   CONFIG.PSU__DDRC__T_RAS_MIN {33} \
   CONFIG.PSU__DDRC__T_RC {47.06} \
   CONFIG.PSU__DDRC__T_RCD {15} \
   CONFIG.PSU__DDRC__T_RP {15} \
   CONFIG.PSU__DDRC__VENDOR_PART {OTHERS} \
   CONFIG.PSU__DDRC__VIDEO_BUFFER_SIZE {0} \
   CONFIG.PSU__DDRC__VREF {1} \
   CONFIG.PSU__DDR_HIGH_ADDRESS_GUI_ENABLE {1} \
   CONFIG.PSU__DDR_QOS_ENABLE {0} \
   CONFIG.PSU__DDR_QOS_FIX_HP0_RDQOS {} \
   CONFIG.PSU__DDR_QOS_FIX_HP0_WRQOS {} \
   CONFIG.PSU__DDR_QOS_FIX_HP1_RDQOS {} \
   CONFIG.PSU__DDR_QOS_FIX_HP1_WRQOS {} \
   CONFIG.PSU__DDR_QOS_FIX_HP2_RDQOS {} \
   CONFIG.PSU__DDR_QOS_FIX_HP2_WRQOS {} \
   CONFIG.PSU__DDR_QOS_FIX_HP3_RDQOS {} \
   CONFIG.PSU__DDR_QOS_FIX_HP3_WRQOS {} \
   CONFIG.PSU__DDR_QOS_HP0_RDQOS {} \
   CONFIG.PSU__DDR_QOS_HP0_WRQOS {} \
   CONFIG.PSU__DDR_QOS_HP1_RDQOS {} \
   CONFIG.PSU__DDR_QOS_HP1_WRQOS {} \
   CONFIG.PSU__DDR_QOS_HP2_RDQOS {} \
   CONFIG.PSU__DDR_QOS_HP2_WRQOS {} \
   CONFIG.PSU__DDR_QOS_HP3_RDQOS {} \
   CONFIG.PSU__DDR_QOS_HP3_WRQOS {} \
   CONFIG.PSU__DDR_QOS_RD_HPR_THRSHLD {} \
   CONFIG.PSU__DDR_QOS_RD_LPR_THRSHLD {} \
   CONFIG.PSU__DDR_QOS_WR_THRSHLD {} \
   CONFIG.PSU__DDR_SW_REFRESH_ENABLED {1} \
   CONFIG.PSU__DDR__INTERFACE__FREQMHZ {533.500} \
   CONFIG.PSU__DEVICE_TYPE {RFSOC} \
   CONFIG.PSU__DISPLAYPORT__LANE0__ENABLE {1} \
   CONFIG.PSU__DISPLAYPORT__LANE0__IO {GT Lane1} \
   CONFIG.PSU__DISPLAYPORT__LANE1__ENABLE {1} \
   CONFIG.PSU__DISPLAYPORT__LANE1__IO {GT Lane0} \
   CONFIG.PSU__DISPLAYPORT__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__DLL__ISUSED {1} \
   CONFIG.PSU__DPAUX__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__DPAUX__PERIPHERAL__IO {MIO 27 .. 30} \
   CONFIG.PSU__DP__LANE_SEL {Dual Lower} \
   CONFIG.PSU__DP__REF_CLK_FREQ {27} \
   CONFIG.PSU__DP__REF_CLK_SEL {Ref Clk1} \
   CONFIG.PSU__ENABLE__DDR__REFRESH__SIGNALS {0} \
   CONFIG.PSU__ENET0__FIFO__ENABLE {0} \
   CONFIG.PSU__ENET0__GRP_MDIO__ENABLE {0} \
   CONFIG.PSU__ENET0__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__ENET0__PTP__ENABLE {0} \
   CONFIG.PSU__ENET0__TSU__ENABLE {0} \
   CONFIG.PSU__ENET1__FIFO__ENABLE {0} \
   CONFIG.PSU__ENET1__GRP_MDIO__ENABLE {0} \
   CONFIG.PSU__ENET1__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__ENET1__PTP__ENABLE {0} \
   CONFIG.PSU__ENET1__TSU__ENABLE {0} \
   CONFIG.PSU__ENET2__FIFO__ENABLE {0} \
   CONFIG.PSU__ENET2__GRP_MDIO__ENABLE {0} \
   CONFIG.PSU__ENET2__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__ENET2__PTP__ENABLE {0} \
   CONFIG.PSU__ENET2__TSU__ENABLE {0} \
   CONFIG.PSU__ENET3__FIFO__ENABLE {0} \
   CONFIG.PSU__ENET3__GRP_MDIO__ENABLE {1} \
   CONFIG.PSU__ENET3__GRP_MDIO__IO {MIO 76 .. 77} \
   CONFIG.PSU__ENET3__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__ENET3__PERIPHERAL__IO {MIO 64 .. 75} \
   CONFIG.PSU__ENET3__PTP__ENABLE {0} \
   CONFIG.PSU__ENET3__TSU__ENABLE {0} \
   CONFIG.PSU__EN_AXI_STATUS_PORTS {0} \
   CONFIG.PSU__EN_EMIO_TRACE {0} \
   CONFIG.PSU__EP__IP {0} \
   CONFIG.PSU__EXPAND__CORESIGHT {0} \
   CONFIG.PSU__EXPAND__FPD_SLAVES {0} \
   CONFIG.PSU__EXPAND__GIC {0} \
   CONFIG.PSU__EXPAND__LOWER_LPS_SLAVES {0} \
   CONFIG.PSU__EXPAND__UPPER_LPS_SLAVES {0} \
   CONFIG.PSU__FPDMASTERS_COHERENCY {0} \
   CONFIG.PSU__FPD_SLCR__WDT1__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__FPD_SLCR__WDT1__FREQMHZ {99.999001} \
   CONFIG.PSU__FPD_SLCR__WDT_CLK_SEL__SELECT {APB} \
   CONFIG.PSU__FPGA_PL0_ENABLE {1} \
   CONFIG.PSU__FPGA_PL1_ENABLE {0} \
   CONFIG.PSU__FPGA_PL2_ENABLE {0} \
   CONFIG.PSU__FPGA_PL3_ENABLE {0} \
   CONFIG.PSU__FP__POWER__ON {1} \
   CONFIG.PSU__FTM__CTI_IN_0 {0} \
   CONFIG.PSU__FTM__CTI_IN_1 {0} \
   CONFIG.PSU__FTM__CTI_IN_2 {0} \
   CONFIG.PSU__FTM__CTI_IN_3 {0} \
   CONFIG.PSU__FTM__CTI_OUT_0 {0} \
   CONFIG.PSU__FTM__CTI_OUT_1 {0} \
   CONFIG.PSU__FTM__CTI_OUT_2 {0} \
   CONFIG.PSU__FTM__CTI_OUT_3 {0} \
   CONFIG.PSU__FTM__GPI {0} \
   CONFIG.PSU__FTM__GPO {0} \
   CONFIG.PSU__GEM0_COHERENCY {0} \
   CONFIG.PSU__GEM0_ROUTE_THROUGH_FPD {0} \
   CONFIG.PSU__GEM1_COHERENCY {0} \
   CONFIG.PSU__GEM1_ROUTE_THROUGH_FPD {0} \
   CONFIG.PSU__GEM2_COHERENCY {0} \
   CONFIG.PSU__GEM2_ROUTE_THROUGH_FPD {0} \
   CONFIG.PSU__GEM3_COHERENCY {0} \
   CONFIG.PSU__GEM3_ROUTE_THROUGH_FPD {0} \
   CONFIG.PSU__GEM__TSU__ENABLE {0} \
   CONFIG.PSU__GEN_IPI_0__MASTER {APU} \
   CONFIG.PSU__GEN_IPI_10__MASTER {NONE} \
   CONFIG.PSU__GEN_IPI_1__MASTER {RPU0} \
   CONFIG.PSU__GEN_IPI_2__MASTER {RPU1} \
   CONFIG.PSU__GEN_IPI_3__MASTER {PMU} \
   CONFIG.PSU__GEN_IPI_4__MASTER {PMU} \
   CONFIG.PSU__GEN_IPI_5__MASTER {PMU} \
   CONFIG.PSU__GEN_IPI_6__MASTER {PMU} \
   CONFIG.PSU__GEN_IPI_7__MASTER {NONE} \
   CONFIG.PSU__GEN_IPI_8__MASTER {NONE} \
   CONFIG.PSU__GEN_IPI_9__MASTER {NONE} \
   CONFIG.PSU__GPIO0_MIO__IO {MIO 0 .. 25} \
   CONFIG.PSU__GPIO0_MIO__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__GPIO1_MIO__IO {MIO 26 .. 51} \
   CONFIG.PSU__GPIO1_MIO__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__GPIO2_MIO__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__GPIO_EMIO_WIDTH {1} \
   CONFIG.PSU__GPIO_EMIO__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__GPIO_EMIO__PERIPHERAL__IO {<Select>} \
   CONFIG.PSU__GPIO_EMIO__WIDTH {[94:0]} \
   CONFIG.PSU__GPU_PP0__POWER__ON {0} \
   CONFIG.PSU__GPU_PP1__POWER__ON {0} \
   CONFIG.PSU__GT_REF_CLK__FREQMHZ {33.333} \
   CONFIG.PSU__GT__LINK_SPEED {HBR} \
   CONFIG.PSU__GT__PRE_EMPH_LVL_4 {0} \
   CONFIG.PSU__GT__VLT_SWNG_LVL_4 {0} \
   CONFIG.PSU__HIGH_ADDRESS__ENABLE {1} \
   CONFIG.PSU__HPM0_FPD__NUM_READ_THREADS {4} \
   CONFIG.PSU__HPM0_FPD__NUM_WRITE_THREADS {4} \
   CONFIG.PSU__HPM0_LPD__NUM_READ_THREADS {4} \
   CONFIG.PSU__HPM0_LPD__NUM_WRITE_THREADS {4} \
   CONFIG.PSU__HPM1_FPD__NUM_READ_THREADS {4} \
   CONFIG.PSU__HPM1_FPD__NUM_WRITE_THREADS {4} \
   CONFIG.PSU__I2C0_LOOP_I2C1__ENABLE {0} \
   CONFIG.PSU__I2C0__GRP_INT__ENABLE {0} \
   CONFIG.PSU__I2C0__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__I2C0__PERIPHERAL__IO {MIO 14 .. 15} \
   CONFIG.PSU__I2C1__GRP_INT__ENABLE {0} \
   CONFIG.PSU__I2C1__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__I2C1__PERIPHERAL__IO {MIO 16 .. 17} \
   CONFIG.PSU__IOU_SLCR__IOU_TTC_APB_CLK__TTC0_SEL {APB} \
   CONFIG.PSU__IOU_SLCR__IOU_TTC_APB_CLK__TTC1_SEL {APB} \
   CONFIG.PSU__IOU_SLCR__IOU_TTC_APB_CLK__TTC2_SEL {APB} \
   CONFIG.PSU__IOU_SLCR__IOU_TTC_APB_CLK__TTC3_SEL {APB} \
   CONFIG.PSU__IOU_SLCR__TTC0__ACT_FREQMHZ {100.000000} \
   CONFIG.PSU__IOU_SLCR__TTC0__FREQMHZ {100.000000} \
   CONFIG.PSU__IOU_SLCR__TTC1__ACT_FREQMHZ {100.000000} \
   CONFIG.PSU__IOU_SLCR__TTC1__FREQMHZ {100.000000} \
   CONFIG.PSU__IOU_SLCR__TTC2__ACT_FREQMHZ {100.000000} \
   CONFIG.PSU__IOU_SLCR__TTC2__FREQMHZ {100.000000} \
   CONFIG.PSU__IOU_SLCR__TTC3__ACT_FREQMHZ {100.000000} \
   CONFIG.PSU__IOU_SLCR__TTC3__FREQMHZ {100.000000} \
   CONFIG.PSU__IOU_SLCR__WDT0__ACT_FREQMHZ {99.999001} \
   CONFIG.PSU__IOU_SLCR__WDT0__FREQMHZ {99.999001} \
   CONFIG.PSU__IOU_SLCR__WDT_CLK_SEL__SELECT {APB} \
   CONFIG.PSU__IRQ_P2F_ADMA_CHAN__INT {0} \
   CONFIG.PSU__IRQ_P2F_AIB_AXI__INT {0} \
   CONFIG.PSU__IRQ_P2F_AMS__INT {0} \
   CONFIG.PSU__IRQ_P2F_APM_FPD__INT {0} \
   CONFIG.PSU__IRQ_P2F_APU_COMM__INT {0} \
   CONFIG.PSU__IRQ_P2F_APU_CPUMNT__INT {0} \
   CONFIG.PSU__IRQ_P2F_APU_CTI__INT {0} \
   CONFIG.PSU__IRQ_P2F_APU_EXTERR__INT {0} \
   CONFIG.PSU__IRQ_P2F_APU_IPI__INT {0} \
   CONFIG.PSU__IRQ_P2F_APU_L2ERR__INT {0} \
   CONFIG.PSU__IRQ_P2F_APU_PMU__INT {0} \
   CONFIG.PSU__IRQ_P2F_APU_REGS__INT {0} \
   CONFIG.PSU__IRQ_P2F_ATB_LPD__INT {0} \
   CONFIG.PSU__IRQ_P2F_CAN0__INT {0} \
   CONFIG.PSU__IRQ_P2F_CAN1__INT {0} \
   CONFIG.PSU__IRQ_P2F_CLKMON__INT {0} \
   CONFIG.PSU__IRQ_P2F_CSUPMU_WDT__INT {0} \
   CONFIG.PSU__IRQ_P2F_CSU_DMA__INT {0} \
   CONFIG.PSU__IRQ_P2F_CSU__INT {0} \
   CONFIG.PSU__IRQ_P2F_DDR_SS__INT {0} \
   CONFIG.PSU__IRQ_P2F_DPDMA__INT {0} \
   CONFIG.PSU__IRQ_P2F_DPORT__INT {0} \
   CONFIG.PSU__IRQ_P2F_EFUSE__INT {0} \
   CONFIG.PSU__IRQ_P2F_ENT0_WAKEUP__INT {0} \
   CONFIG.PSU__IRQ_P2F_ENT0__INT {0} \
   CONFIG.PSU__IRQ_P2F_ENT1_WAKEUP__INT {0} \
   CONFIG.PSU__IRQ_P2F_ENT1__INT {0} \
   CONFIG.PSU__IRQ_P2F_ENT2_WAKEUP__INT {0} \
   CONFIG.PSU__IRQ_P2F_ENT2__INT {0} \
   CONFIG.PSU__IRQ_P2F_ENT3_WAKEUP__INT {0} \
   CONFIG.PSU__IRQ_P2F_ENT3__INT {0} \
   CONFIG.PSU__IRQ_P2F_FPD_APB__INT {0} \
   CONFIG.PSU__IRQ_P2F_FPD_ATB_ERR__INT {0} \
   CONFIG.PSU__IRQ_P2F_FP_WDT__INT {0} \
   CONFIG.PSU__IRQ_P2F_GDMA_CHAN__INT {0} \
   CONFIG.PSU__IRQ_P2F_GPIO__INT {0} \
   CONFIG.PSU__IRQ_P2F_GPU__INT {0} \
   CONFIG.PSU__IRQ_P2F_I2C0__INT {0} \
   CONFIG.PSU__IRQ_P2F_I2C1__INT {0} \
   CONFIG.PSU__IRQ_P2F_LPD_APB__INT {0} \
   CONFIG.PSU__IRQ_P2F_LPD_APM__INT {0} \
   CONFIG.PSU__IRQ_P2F_LP_WDT__INT {0} \
   CONFIG.PSU__IRQ_P2F_NAND__INT {0} \
   CONFIG.PSU__IRQ_P2F_OCM_ERR__INT {0} \
   CONFIG.PSU__IRQ_P2F_PCIE_DMA__INT {0} \
   CONFIG.PSU__IRQ_P2F_PCIE_LEGACY__INT {0} \
   CONFIG.PSU__IRQ_P2F_PCIE_MSC__INT {0} \
   CONFIG.PSU__IRQ_P2F_PCIE_MSI__INT {0} \
   CONFIG.PSU__IRQ_P2F_PL_IPI__INT {0} \
   CONFIG.PSU__IRQ_P2F_QSPI__INT {0} \
   CONFIG.PSU__IRQ_P2F_R5_CORE0_ECC_ERR__INT {0} \
   CONFIG.PSU__IRQ_P2F_R5_CORE1_ECC_ERR__INT {0} \
   CONFIG.PSU__IRQ_P2F_RPU_IPI__INT {0} \
   CONFIG.PSU__IRQ_P2F_RPU_PERMON__INT {0} \
   CONFIG.PSU__IRQ_P2F_RTC_ALARM__INT {0} \
   CONFIG.PSU__IRQ_P2F_RTC_SECONDS__INT {0} \
   CONFIG.PSU__IRQ_P2F_SATA__INT {0} \
   CONFIG.PSU__IRQ_P2F_SDIO0_WAKE__INT {0} \
   CONFIG.PSU__IRQ_P2F_SDIO0__INT {0} \
   CONFIG.PSU__IRQ_P2F_SDIO1_WAKE__INT {0} \
   CONFIG.PSU__IRQ_P2F_SDIO1__INT {0} \
   CONFIG.PSU__IRQ_P2F_SPI0__INT {0} \
   CONFIG.PSU__IRQ_P2F_SPI1__INT {0} \
   CONFIG.PSU__IRQ_P2F_TTC0__INT0 {0} \
   CONFIG.PSU__IRQ_P2F_TTC0__INT1 {0} \
   CONFIG.PSU__IRQ_P2F_TTC0__INT2 {0} \
   CONFIG.PSU__IRQ_P2F_TTC1__INT0 {0} \
   CONFIG.PSU__IRQ_P2F_TTC1__INT1 {0} \
   CONFIG.PSU__IRQ_P2F_TTC1__INT2 {0} \
   CONFIG.PSU__IRQ_P2F_TTC2__INT0 {0} \
   CONFIG.PSU__IRQ_P2F_TTC2__INT1 {0} \
   CONFIG.PSU__IRQ_P2F_TTC2__INT2 {0} \
   CONFIG.PSU__IRQ_P2F_TTC3__INT0 {0} \
   CONFIG.PSU__IRQ_P2F_TTC3__INT1 {0} \
   CONFIG.PSU__IRQ_P2F_TTC3__INT2 {0} \
   CONFIG.PSU__IRQ_P2F_UART0__INT {0} \
   CONFIG.PSU__IRQ_P2F_UART1__INT {0} \
   CONFIG.PSU__IRQ_P2F_USB3_ENDPOINT__INT0 {0} \
   CONFIG.PSU__IRQ_P2F_USB3_ENDPOINT__INT1 {0} \
   CONFIG.PSU__IRQ_P2F_USB3_OTG__INT0 {0} \
   CONFIG.PSU__IRQ_P2F_USB3_OTG__INT1 {0} \
   CONFIG.PSU__IRQ_P2F_USB3_PMU_WAKEUP__INT {0} \
   CONFIG.PSU__IRQ_P2F_XMPU_FPD__INT {0} \
   CONFIG.PSU__IRQ_P2F_XMPU_LPD__INT {0} \
   CONFIG.PSU__IRQ_P2F__INTF_FPD_SMMU__INT {0} \
   CONFIG.PSU__IRQ_P2F__INTF_PPD_CCI__INT {0} \
   CONFIG.PSU__L2_BANK0__POWER__ON {1} \
   CONFIG.PSU__LPDMA0_COHERENCY {0} \
   CONFIG.PSU__LPDMA1_COHERENCY {0} \
   CONFIG.PSU__LPDMA2_COHERENCY {0} \
   CONFIG.PSU__LPDMA3_COHERENCY {0} \
   CONFIG.PSU__LPDMA4_COHERENCY {0} \
   CONFIG.PSU__LPDMA5_COHERENCY {0} \
   CONFIG.PSU__LPDMA6_COHERENCY {0} \
   CONFIG.PSU__LPDMA7_COHERENCY {0} \
   CONFIG.PSU__LPD_SLCR__CSUPMU_WDT_CLK_SEL__SELECT {APB} \
   CONFIG.PSU__LPD_SLCR__CSUPMU__ACT_FREQMHZ {100.000000} \
   CONFIG.PSU__LPD_SLCR__CSUPMU__FREQMHZ {100.000000} \
   CONFIG.PSU__MAXIGP0__DATA_WIDTH {128} \
   CONFIG.PSU__MAXIGP1__DATA_WIDTH {128} \
   CONFIG.PSU__MAXIGP2__DATA_WIDTH {128} \
   CONFIG.PSU__M_AXI_GP0_SUPPORTS_NARROW_BURST {1} \
   CONFIG.PSU__M_AXI_GP1_SUPPORTS_NARROW_BURST {1} \
   CONFIG.PSU__M_AXI_GP2_SUPPORTS_NARROW_BURST {1} \
   CONFIG.PSU__NAND_COHERENCY {0} \
   CONFIG.PSU__NAND_ROUTE_THROUGH_FPD {0} \
   CONFIG.PSU__NAND__CHIP_ENABLE__ENABLE {0} \
   CONFIG.PSU__NAND__DATA_STROBE__ENABLE {0} \
   CONFIG.PSU__NAND__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__NAND__READY0_BUSY__ENABLE {0} \
   CONFIG.PSU__NAND__READY1_BUSY__ENABLE {0} \
   CONFIG.PSU__NAND__READY_BUSY__ENABLE {0} \
   CONFIG.PSU__NUM_FABRIC_RESETS {1} \
   CONFIG.PSU__OCM_BANK0__POWER__ON {1} \
   CONFIG.PSU__OCM_BANK1__POWER__ON {1} \
   CONFIG.PSU__OCM_BANK2__POWER__ON {1} \
   CONFIG.PSU__OCM_BANK3__POWER__ON {1} \
   CONFIG.PSU__OVERRIDE_HPX_QOS {0} \
   CONFIG.PSU__OVERRIDE__BASIC_CLOCK {0} \
   CONFIG.PSU__PCIE__ACS_VIOLAION {0} \
   CONFIG.PSU__PCIE__ACS_VIOLATION {0} \
   CONFIG.PSU__PCIE__AER_CAPABILITY {0} \
   CONFIG.PSU__PCIE__ATOMICOP_EGRESS_BLOCKED {0} \
   CONFIG.PSU__PCIE__BAR0_64BIT {0} \
   CONFIG.PSU__PCIE__BAR0_ENABLE {0} \
   CONFIG.PSU__PCIE__BAR0_PREFETCHABLE {0} \
   CONFIG.PSU__PCIE__BAR0_VAL {} \
   CONFIG.PSU__PCIE__BAR1_64BIT {0} \
   CONFIG.PSU__PCIE__BAR1_ENABLE {0} \
   CONFIG.PSU__PCIE__BAR1_PREFETCHABLE {0} \
   CONFIG.PSU__PCIE__BAR1_VAL {} \
   CONFIG.PSU__PCIE__BAR2_64BIT {0} \
   CONFIG.PSU__PCIE__BAR2_ENABLE {0} \
   CONFIG.PSU__PCIE__BAR2_PREFETCHABLE {0} \
   CONFIG.PSU__PCIE__BAR2_VAL {} \
   CONFIG.PSU__PCIE__BAR3_64BIT {0} \
   CONFIG.PSU__PCIE__BAR3_ENABLE {0} \
   CONFIG.PSU__PCIE__BAR3_PREFETCHABLE {0} \
   CONFIG.PSU__PCIE__BAR3_VAL {} \
   CONFIG.PSU__PCIE__BAR4_64BIT {0} \
   CONFIG.PSU__PCIE__BAR4_ENABLE {0} \
   CONFIG.PSU__PCIE__BAR4_PREFETCHABLE {0} \
   CONFIG.PSU__PCIE__BAR4_VAL {} \
   CONFIG.PSU__PCIE__BAR5_64BIT {0} \
   CONFIG.PSU__PCIE__BAR5_ENABLE {0} \
   CONFIG.PSU__PCIE__BAR5_PREFETCHABLE {0} \
   CONFIG.PSU__PCIE__BAR5_VAL {} \
   CONFIG.PSU__PCIE__CLASS_CODE_BASE {} \
   CONFIG.PSU__PCIE__CLASS_CODE_INTERFACE {} \
   CONFIG.PSU__PCIE__CLASS_CODE_SUB {} \
   CONFIG.PSU__PCIE__CLASS_CODE_VALUE {} \
   CONFIG.PSU__PCIE__COMPLETER_ABORT {0} \
   CONFIG.PSU__PCIE__COMPLTION_TIMEOUT {0} \
   CONFIG.PSU__PCIE__CORRECTABLE_INT_ERR {0} \
   CONFIG.PSU__PCIE__CRS_SW_VISIBILITY {0} \
   CONFIG.PSU__PCIE__DEVICE_ID {} \
   CONFIG.PSU__PCIE__ECRC_CHECK {0} \
   CONFIG.PSU__PCIE__ECRC_ERR {0} \
   CONFIG.PSU__PCIE__ECRC_GEN {0} \
   CONFIG.PSU__PCIE__EROM_ENABLE {0} \
   CONFIG.PSU__PCIE__EROM_VAL {} \
   CONFIG.PSU__PCIE__FLOW_CONTROL_ERR {0} \
   CONFIG.PSU__PCIE__FLOW_CONTROL_PROTOCOL_ERR {0} \
   CONFIG.PSU__PCIE__HEADER_LOG_OVERFLOW {0} \
   CONFIG.PSU__PCIE__INTX_GENERATION {0} \
   CONFIG.PSU__PCIE__LANE0__ENABLE {0} \
   CONFIG.PSU__PCIE__LANE1__ENABLE {0} \
   CONFIG.PSU__PCIE__LANE2__ENABLE {0} \
   CONFIG.PSU__PCIE__LANE3__ENABLE {0} \
   CONFIG.PSU__PCIE__MC_BLOCKED_TLP {0} \
   CONFIG.PSU__PCIE__MSIX_BAR_INDICATOR {} \
   CONFIG.PSU__PCIE__MSIX_CAPABILITY {0} \
   CONFIG.PSU__PCIE__MSIX_PBA_BAR_INDICATOR {} \
   CONFIG.PSU__PCIE__MSIX_PBA_OFFSET {0} \
   CONFIG.PSU__PCIE__MSIX_TABLE_OFFSET {0} \
   CONFIG.PSU__PCIE__MSIX_TABLE_SIZE {0} \
   CONFIG.PSU__PCIE__MSI_64BIT_ADDR_CAPABLE {0} \
   CONFIG.PSU__PCIE__MSI_CAPABILITY {0} \
   CONFIG.PSU__PCIE__MULTIHEADER {0} \
   CONFIG.PSU__PCIE__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__PCIE__PERIPHERAL__ENDPOINT_ENABLE {1} \
   CONFIG.PSU__PCIE__PERIPHERAL__ROOTPORT_ENABLE {0} \
   CONFIG.PSU__PCIE__PERM_ROOT_ERR_UPDATE {0} \
   CONFIG.PSU__PCIE__RECEIVER_ERR {0} \
   CONFIG.PSU__PCIE__RECEIVER_OVERFLOW {0} \
   CONFIG.PSU__PCIE__RESET__POLARITY {Active Low} \
   CONFIG.PSU__PCIE__REVISION_ID {} \
   CONFIG.PSU__PCIE__SUBSYSTEM_ID {} \
   CONFIG.PSU__PCIE__SUBSYSTEM_VENDOR_ID {} \
   CONFIG.PSU__PCIE__SURPRISE_DOWN {0} \
   CONFIG.PSU__PCIE__TLP_PREFIX_BLOCKED {0} \
   CONFIG.PSU__PCIE__UNCORRECTABL_INT_ERR {0} \
   CONFIG.PSU__PCIE__VENDOR_ID {} \
   CONFIG.PSU__PJTAG__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__PL_CLK0_BUF {TRUE} \
   CONFIG.PSU__PL_CLK1_BUF {FALSE} \
   CONFIG.PSU__PL_CLK2_BUF {FALSE} \
   CONFIG.PSU__PL_CLK3_BUF {FALSE} \
   CONFIG.PSU__PL__POWER__ON {1} \
   CONFIG.PSU__PMU_COHERENCY {0} \
   CONFIG.PSU__PMU__AIBACK__ENABLE {0} \
   CONFIG.PSU__PMU__EMIO_GPI__ENABLE {0} \
   CONFIG.PSU__PMU__EMIO_GPO__ENABLE {0} \
   CONFIG.PSU__PMU__GPI0__ENABLE {0} \
   CONFIG.PSU__PMU__GPI1__ENABLE {0} \
   CONFIG.PSU__PMU__GPI2__ENABLE {0} \
   CONFIG.PSU__PMU__GPI3__ENABLE {0} \
   CONFIG.PSU__PMU__GPI4__ENABLE {0} \
   CONFIG.PSU__PMU__GPI5__ENABLE {0} \
   CONFIG.PSU__PMU__GPO0__ENABLE {1} \
   CONFIG.PSU__PMU__GPO0__IO {MIO 32} \
   CONFIG.PSU__PMU__GPO1__ENABLE {1} \
   CONFIG.PSU__PMU__GPO1__IO {MIO 33} \
   CONFIG.PSU__PMU__GPO2__ENABLE {1} \
   CONFIG.PSU__PMU__GPO2__IO {MIO 34} \
   CONFIG.PSU__PMU__GPO2__POLARITY {low} \
   CONFIG.PSU__PMU__GPO3__ENABLE {1} \
   CONFIG.PSU__PMU__GPO3__IO {MIO 35} \
   CONFIG.PSU__PMU__GPO3__POLARITY {low} \
   CONFIG.PSU__PMU__GPO4__ENABLE {1} \
   CONFIG.PSU__PMU__GPO4__IO {MIO 36} \
   CONFIG.PSU__PMU__GPO4__POLARITY {low} \
   CONFIG.PSU__PMU__GPO5__ENABLE {1} \
   CONFIG.PSU__PMU__GPO5__IO {MIO 37} \
   CONFIG.PSU__PMU__GPO5__POLARITY {low} \
   CONFIG.PSU__PMU__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__PMU__PLERROR__ENABLE {0} \
   CONFIG.PSU__PRESET_APPLIED {1} \
   CONFIG.PSU__PROTECTION__DDR_SEGMENTS {NONE} \
   CONFIG.PSU__PROTECTION__DEBUG {0} \
   CONFIG.PSU__PROTECTION__ENABLE {0} \
   CONFIG.PSU__PROTECTION__FPD_SEGMENTS {SA:0xFD1A0000; SIZE:1280; UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write;\
subsystemId:PMU Firmware      |       SA:0xFD000000; SIZE:64; UNIT:KB;\
RegionTZ:Secure; WrAllowed:Read/Write; subsystemId:PMU Firmware      |      \
SA:0xFD010000; SIZE:64; UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write;\
subsystemId:PMU Firmware      |       SA:0xFD020000; SIZE:64; UNIT:KB;\
RegionTZ:Secure; WrAllowed:Read/Write; subsystemId:PMU Firmware      |      \
SA:0xFD030000; SIZE:64; UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write;\
subsystemId:PMU Firmware      |       SA:0xFD040000; SIZE:64; UNIT:KB;\
RegionTZ:Secure; WrAllowed:Read/Write; subsystemId:PMU Firmware      |      \
SA:0xFD050000; SIZE:64; UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write;\
subsystemId:PMU Firmware      |       SA:0xFD610000; SIZE:512; UNIT:KB;\
RegionTZ:Secure; WrAllowed:Read/Write; subsystemId:PMU Firmware      |      \
SA:0xFD5D0000; SIZE:64; UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write;\
subsystemId:PMU Firmware      |      SA:0xFD1A0000 ; SIZE:1280; UNIT:KB;\
RegionTZ:Secure ; WrAllowed:Read/Write; subsystemId:Secure Subsystem}\
   CONFIG.PSU__PROTECTION__LOCK_UNUSED_SEGMENTS {0} \
   CONFIG.PSU__PROTECTION__LPD_SEGMENTS {SA:0xFF980000; SIZE:64; UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write;\
subsystemId:PMU Firmware| SA:0xFF5E0000; SIZE:2560; UNIT:KB; RegionTZ:Secure;\
WrAllowed:Read/Write; subsystemId:PMU Firmware| SA:0xFFCC0000; SIZE:64;\
UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write; subsystemId:PMU Firmware|\
SA:0xFF180000; SIZE:768; UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write;\
subsystemId:PMU Firmware| SA:0xFF410000; SIZE:640; UNIT:KB; RegionTZ:Secure;\
WrAllowed:Read/Write; subsystemId:PMU Firmware| SA:0xFFA70000; SIZE:64;\
UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write; subsystemId:PMU Firmware|\
SA:0xFF9A0000; SIZE:64; UNIT:KB; RegionTZ:Secure; WrAllowed:Read/Write;\
subsystemId:PMU Firmware|SA:0xFF5E0000 ; SIZE:2560; UNIT:KB; RegionTZ:Secure ;\
WrAllowed:Read/Write; subsystemId:Secure Subsystem|SA:0xFFCC0000 ; SIZE:64;\
UNIT:KB; RegionTZ:Secure ; WrAllowed:Read/Write; subsystemId:Secure\
Subsystem|SA:0xFF180000 ; SIZE:768; UNIT:KB; RegionTZ:Secure ;\
WrAllowed:Read/Write; subsystemId:Secure Subsystem|SA:0xFF9A0000 ; SIZE:64;\
UNIT:KB; RegionTZ:Secure ; WrAllowed:Read/Write; subsystemId:Secure Subsystem}\
   CONFIG.PSU__PROTECTION__MASTERS {USB1:NonSecure;0|USB0:NonSecure;1|S_AXI_LPD:NA;0|S_AXI_HPC1_FPD:NA;0|S_AXI_HPC0_FPD:NA;0|S_AXI_HP3_FPD:NA;0|S_AXI_HP2_FPD:NA;0|S_AXI_HP1_FPD:NA;0|S_AXI_HP0_FPD:NA;1|S_AXI_ACP:NA;0|S_AXI_ACE:NA;0|SD1:NonSecure;1|SD0:NonSecure;0|SATA1:NonSecure;1|SATA0:NonSecure;1|RPU1:Secure;1|RPU0:Secure;1|QSPI:NonSecure;1|PMU:NA;1|PCIe:NonSecure;0|NAND:NonSecure;0|LDMA:NonSecure;1|GPU:NonSecure;1|GEM3:NonSecure;1|GEM2:NonSecure;0|GEM1:NonSecure;0|GEM0:NonSecure;0|FDMA:NonSecure;1|DP:NonSecure;1|DAP:NA;1|Coresight:NA;1|CSU:NA;1|APU:NA;1}\
   CONFIG.PSU__PROTECTION__MASTERS_TZ {GEM0:NonSecure|SD1:NonSecure|GEM2:NonSecure|GEM1:NonSecure|GEM3:NonSecure|PCIe:NonSecure|DP:NonSecure|NAND:NonSecure|GPU:NonSecure|USB1:NonSecure|USB0:NonSecure|LDMA:NonSecure|FDMA:NonSecure|QSPI:NonSecure|SD0:NonSecure}\
   CONFIG.PSU__PROTECTION__OCM_SEGMENTS {NONE} \
   CONFIG.PSU__PROTECTION__PRESUBSYSTEMS {NONE} \
   CONFIG.PSU__PROTECTION__SLAVES {LPD;USB3_1_XHCI;FE300000;FE3FFFFF;0|LPD;USB3_1;FF9E0000;FF9EFFFF;0|LPD;USB3_0_XHCI;FE200000;FE2FFFFF;1|LPD;USB3_0;FF9D0000;FF9DFFFF;1|LPD;UART1;FF010000;FF01FFFF;0|LPD;UART0;FF000000;FF00FFFF;1|LPD;TTC3;FF140000;FF14FFFF;1|LPD;TTC2;FF130000;FF13FFFF;1|LPD;TTC1;FF120000;FF12FFFF;1|LPD;TTC0;FF110000;FF11FFFF;1|FPD;SWDT1;FD4D0000;FD4DFFFF;1|LPD;SWDT0;FF150000;FF15FFFF;1|LPD;SPI1;FF050000;FF05FFFF;0|LPD;SPI0;FF040000;FF04FFFF;0|FPD;SMMU_REG;FD5F0000;FD5FFFFF;1|FPD;SMMU;FD800000;FDFFFFFF;1|FPD;SIOU;FD3D0000;FD3DFFFF;1|FPD;SERDES;FD400000;FD47FFFF;1|LPD;SD1;FF170000;FF17FFFF;1|LPD;SD0;FF160000;FF16FFFF;0|FPD;SATA;FD0C0000;FD0CFFFF;1|LPD;RTC;FFA60000;FFA6FFFF;1|LPD;RSA_CORE;FFCE0000;FFCEFFFF;1|LPD;RPU;FF9A0000;FF9AFFFF;1|LPD;R5_TCM_RAM_GLOBAL;FFE00000;FFE3FFFF;1|LPD;R5_1_Instruction_Cache;FFEC0000;FFECFFFF;1|LPD;R5_1_Data_Cache;FFED0000;FFEDFFFF;1|LPD;R5_1_BTCM_GLOBAL;FFEB0000;FFEBFFFF;1|LPD;R5_1_ATCM_GLOBAL;FFE90000;FFE9FFFF;1|LPD;R5_0_Instruction_Cache;FFE40000;FFE4FFFF;1|LPD;R5_0_Data_Cache;FFE50000;FFE5FFFF;1|LPD;R5_0_BTCM_GLOBAL;FFE20000;FFE2FFFF;1|LPD;R5_0_ATCM_GLOBAL;FFE00000;FFE0FFFF;1|LPD;QSPI_Linear_Address;C0000000;DFFFFFFF;1|LPD;QSPI;FF0F0000;FF0FFFFF;1|LPD;PMU_RAM;FFDC0000;FFDDFFFF;1|LPD;PMU_GLOBAL;FFD80000;FFDBFFFF;1|FPD;PCIE_MAIN;FD0E0000;FD0EFFFF;0|FPD;PCIE_LOW;E0000000;EFFFFFFF;0|FPD;PCIE_HIGH2;8000000000;BFFFFFFFFF;0|FPD;PCIE_HIGH1;600000000;7FFFFFFFF;0|FPD;PCIE_DMA;FD0F0000;FD0FFFFF;0|FPD;PCIE_ATTRIB;FD480000;FD48FFFF;0|LPD;OCM_XMPU_CFG;FFA70000;FFA7FFFF;1|LPD;OCM_SLCR;FF960000;FF96FFFF;1|OCM;OCM;FFFC0000;FFFFFFFF;1|LPD;NAND;FF100000;FF10FFFF;0|LPD;MBISTJTAG;FFCF0000;FFCFFFFF;1|LPD;LPD_XPPU_SINK;FF9C0000;FF9CFFFF;1|LPD;LPD_XPPU;FF980000;FF98FFFF;1|LPD;LPD_SLCR_SECURE;FF4B0000;FF4DFFFF;1|LPD;LPD_SLCR;FF410000;FF4AFFFF;1|LPD;LPD_GPV;FE100000;FE1FFFFF;1|LPD;LPD_DMA_7;FFAF0000;FFAFFFFF;1|LPD;LPD_DMA_6;FFAE0000;FFAEFFFF;1|LPD;LPD_DMA_5;FFAD0000;FFADFFFF;1|LPD;LPD_DMA_4;FFAC0000;FFACFFFF;1|LPD;LPD_DMA_3;FFAB0000;FFABFFFF;1|LPD;LPD_DMA_2;FFAA0000;FFAAFFFF;1|LPD;LPD_DMA_1;FFA90000;FFA9FFFF;1|LPD;LPD_DMA_0;FFA80000;FFA8FFFF;1|LPD;IPI_CTRL;FF380000;FF3FFFFF;1|LPD;IOU_SLCR;FF180000;FF23FFFF;1|LPD;IOU_SECURE_SLCR;FF240000;FF24FFFF;1|LPD;IOU_SCNTRS;FF260000;FF26FFFF;1|LPD;IOU_SCNTR;FF250000;FF25FFFF;1|LPD;IOU_GPV;FE000000;FE0FFFFF;1|LPD;I2C1;FF030000;FF03FFFF;1|LPD;I2C0;FF020000;FF02FFFF;1|FPD;GPU;FD4B0000;FD4BFFFF;0|LPD;GPIO;FF0A0000;FF0AFFFF;1|LPD;GEM3;FF0E0000;FF0EFFFF;1|LPD;GEM2;FF0D0000;FF0DFFFF;0|LPD;GEM1;FF0C0000;FF0CFFFF;0|LPD;GEM0;FF0B0000;FF0BFFFF;0|FPD;FPD_XMPU_SINK;FD4F0000;FD4FFFFF;1|FPD;FPD_XMPU_CFG;FD5D0000;FD5DFFFF;1|FPD;FPD_SLCR_SECURE;FD690000;FD6CFFFF;1|FPD;FPD_SLCR;FD610000;FD68FFFF;1|FPD;FPD_DMA_CH7;FD570000;FD57FFFF;1|FPD;FPD_DMA_CH6;FD560000;FD56FFFF;1|FPD;FPD_DMA_CH5;FD550000;FD55FFFF;1|FPD;FPD_DMA_CH4;FD540000;FD54FFFF;1|FPD;FPD_DMA_CH3;FD530000;FD53FFFF;1|FPD;FPD_DMA_CH2;FD520000;FD52FFFF;1|FPD;FPD_DMA_CH1;FD510000;FD51FFFF;1|FPD;FPD_DMA_CH0;FD500000;FD50FFFF;1|LPD;EFUSE;FFCC0000;FFCCFFFF;1|FPD;Display\
Port;FD4A0000;FD4AFFFF;1|FPD;DPDMA;FD4C0000;FD4CFFFF;1|FPD;DDR_XMPU5_CFG;FD050000;FD05FFFF;1|FPD;DDR_XMPU4_CFG;FD040000;FD04FFFF;1|FPD;DDR_XMPU3_CFG;FD030000;FD03FFFF;1|FPD;DDR_XMPU2_CFG;FD020000;FD02FFFF;1|FPD;DDR_XMPU1_CFG;FD010000;FD01FFFF;1|FPD;DDR_XMPU0_CFG;FD000000;FD00FFFF;1|FPD;DDR_QOS_CTRL;FD090000;FD09FFFF;1|FPD;DDR_PHY;FD080000;FD08FFFF;1|DDR;DDR_LOW;0;7FFFFFFF;1|DDR;DDR_HIGH;800000000;87FFFFFFF;1|FPD;DDDR_CTRL;FD070000;FD070FFF;1|LPD;Coresight;FE800000;FEFFFFFF;1|LPD;CSU_DMA;FFC80000;FFC9FFFF;1|LPD;CSU;FFCA0000;FFCAFFFF;1|LPD;CRL_APB;FF5E0000;FF85FFFF;1|FPD;CRF_APB;FD1A0000;FD2DFFFF;1|FPD;CCI_REG;FD5E0000;FD5EFFFF;1|LPD;CAN1;FF070000;FF07FFFF;0|LPD;CAN0;FF060000;FF06FFFF;0|FPD;APU;FD5C0000;FD5CFFFF;1|LPD;APM_INTC_IOU;FFA20000;FFA2FFFF;1|LPD;APM_FPD_LPD;FFA30000;FFA3FFFF;1|FPD;APM_5;FD490000;FD49FFFF;1|FPD;APM_0;FD0B0000;FD0BFFFF;1|LPD;APM2;FFA10000;FFA1FFFF;1|LPD;APM1;FFA00000;FFA0FFFF;1|LPD;AMS;FFA50000;FFA5FFFF;1|FPD;AFI_5;FD3B0000;FD3BFFFF;1|FPD;AFI_4;FD3A0000;FD3AFFFF;1|FPD;AFI_3;FD390000;FD39FFFF;1|FPD;AFI_2;FD380000;FD38FFFF;1|FPD;AFI_1;FD370000;FD37FFFF;1|FPD;AFI_0;FD360000;FD36FFFF;1|LPD;AFIFM6;FF9B0000;FF9BFFFF;1|FPD;ACPU_GIC;F9010000;F907FFFF;1}\
   CONFIG.PSU__PROTECTION__SUBSYSTEMS {PMU Firmware:PMU|Secure Subsystem:} \
   CONFIG.PSU__PSS_ALT_REF_CLK__ENABLE {0} \
   CONFIG.PSU__PSS_ALT_REF_CLK__FREQMHZ {33.333} \
   CONFIG.PSU__PSS_REF_CLK__FREQMHZ {33.333} \
   CONFIG.PSU__QSPI_COHERENCY {0} \
   CONFIG.PSU__QSPI_ROUTE_THROUGH_FPD {0} \
   CONFIG.PSU__QSPI__GRP_FBCLK__ENABLE {1} \
   CONFIG.PSU__QSPI__GRP_FBCLK__IO {MIO 6} \
   CONFIG.PSU__QSPI__PERIPHERAL__DATA_MODE {x4} \
   CONFIG.PSU__QSPI__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__QSPI__PERIPHERAL__IO {MIO 0 .. 12} \
   CONFIG.PSU__QSPI__PERIPHERAL__MODE {Dual Parallel} \
   CONFIG.PSU__REPORT__DBGLOG {0} \
   CONFIG.PSU__RPU_COHERENCY {0} \
   CONFIG.PSU__RPU__POWER__ON {1} \
   CONFIG.PSU__SATA__LANE0__ENABLE {0} \
   CONFIG.PSU__SATA__LANE1__ENABLE {1} \
   CONFIG.PSU__SATA__LANE1__IO {GT Lane3} \
   CONFIG.PSU__SATA__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__SATA__REF_CLK_FREQ {125} \
   CONFIG.PSU__SATA__REF_CLK_SEL {Ref Clk3} \
   CONFIG.PSU__SAXIGP0__DATA_WIDTH {128} \
   CONFIG.PSU__SAXIGP1__DATA_WIDTH {128} \
   CONFIG.PSU__SAXIGP2__DATA_WIDTH {128} \
   CONFIG.PSU__SAXIGP3__DATA_WIDTH {128} \
   CONFIG.PSU__SAXIGP4__DATA_WIDTH {128} \
   CONFIG.PSU__SAXIGP5__DATA_WIDTH {128} \
   CONFIG.PSU__SAXIGP6__DATA_WIDTH {128} \
   CONFIG.PSU__SD0_COHERENCY {0} \
   CONFIG.PSU__SD0_ROUTE_THROUGH_FPD {0} \
   CONFIG.PSU__SD0__GRP_CD__ENABLE {0} \
   CONFIG.PSU__SD0__GRP_POW__ENABLE {0} \
   CONFIG.PSU__SD0__GRP_WP__ENABLE {0} \
   CONFIG.PSU__SD0__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__SD0__RESET__ENABLE {0} \
   CONFIG.PSU__SD1_COHERENCY {0} \
   CONFIG.PSU__SD1_ROUTE_THROUGH_FPD {0} \
   CONFIG.PSU__SD1__DATA_TRANSFER_MODE {8Bit} \
   CONFIG.PSU__SD1__GRP_CD__ENABLE {1} \
   CONFIG.PSU__SD1__GRP_CD__IO {MIO 45} \
   CONFIG.PSU__SD1__GRP_POW__ENABLE {0} \
   CONFIG.PSU__SD1__GRP_WP__ENABLE {0} \
   CONFIG.PSU__SD1__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__SD1__PERIPHERAL__IO {MIO 39 .. 51} \
   CONFIG.PSU__SD1__RESET__ENABLE {0} \
   CONFIG.PSU__SD1__SLOT_TYPE {SD 3.0} \
   CONFIG.PSU__SPI0_LOOP_SPI1__ENABLE {0} \
   CONFIG.PSU__SPI0__GRP_SS0__ENABLE {0} \
   CONFIG.PSU__SPI0__GRP_SS1__ENABLE {0} \
   CONFIG.PSU__SPI0__GRP_SS2__ENABLE {0} \
   CONFIG.PSU__SPI0__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__SPI1__GRP_SS0__ENABLE {0} \
   CONFIG.PSU__SPI1__GRP_SS1__ENABLE {0} \
   CONFIG.PSU__SPI1__GRP_SS2__ENABLE {0} \
   CONFIG.PSU__SPI1__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__SWDT0__CLOCK__ENABLE {0} \
   CONFIG.PSU__SWDT0__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__SWDT0__PERIPHERAL__IO {NA} \
   CONFIG.PSU__SWDT0__RESET__ENABLE {0} \
   CONFIG.PSU__SWDT1__CLOCK__ENABLE {0} \
   CONFIG.PSU__SWDT1__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__SWDT1__PERIPHERAL__IO {NA} \
   CONFIG.PSU__SWDT1__RESET__ENABLE {0} \
   CONFIG.PSU__TCM0A__POWER__ON {1} \
   CONFIG.PSU__TCM0B__POWER__ON {1} \
   CONFIG.PSU__TCM1A__POWER__ON {1} \
   CONFIG.PSU__TCM1B__POWER__ON {1} \
   CONFIG.PSU__TESTSCAN__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__TRACE_PIPELINE_WIDTH {8} \
   CONFIG.PSU__TRACE__INTERNAL_WIDTH {32} \
   CONFIG.PSU__TRACE__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__TRISTATE__INVERTED {1} \
   CONFIG.PSU__TSU__BUFG_PORT_PAIR {0} \
   CONFIG.PSU__TTC0__CLOCK__ENABLE {0} \
   CONFIG.PSU__TTC0__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__TTC0__PERIPHERAL__IO {NA} \
   CONFIG.PSU__TTC0__WAVEOUT__ENABLE {0} \
   CONFIG.PSU__TTC1__CLOCK__ENABLE {0} \
   CONFIG.PSU__TTC1__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__TTC1__PERIPHERAL__IO {NA} \
   CONFIG.PSU__TTC1__WAVEOUT__ENABLE {0} \
   CONFIG.PSU__TTC2__CLOCK__ENABLE {0} \
   CONFIG.PSU__TTC2__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__TTC2__PERIPHERAL__IO {NA} \
   CONFIG.PSU__TTC2__WAVEOUT__ENABLE {0} \
   CONFIG.PSU__TTC3__CLOCK__ENABLE {0} \
   CONFIG.PSU__TTC3__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__TTC3__PERIPHERAL__IO {NA} \
   CONFIG.PSU__TTC3__WAVEOUT__ENABLE {0} \
   CONFIG.PSU__UART0_LOOP_UART1__ENABLE {0} \
   CONFIG.PSU__UART0__BAUD_RATE {115200} \
   CONFIG.PSU__UART0__MODEM__ENABLE {0} \
   CONFIG.PSU__UART0__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__UART0__PERIPHERAL__IO {MIO 18 .. 19} \
   CONFIG.PSU__UART1__BAUD_RATE {<Select>} \
   CONFIG.PSU__UART1__MODEM__ENABLE {0} \
   CONFIG.PSU__UART1__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__UART1__PERIPHERAL__IO {<Select>} \
   CONFIG.PSU__USB0_COHERENCY {0} \
   CONFIG.PSU__USB0__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__USB0__PERIPHERAL__IO {MIO 52 .. 63} \
   CONFIG.PSU__USB0__REF_CLK_FREQ {26} \
   CONFIG.PSU__USB0__REF_CLK_SEL {Ref Clk2} \
   CONFIG.PSU__USB0__RESET__ENABLE {0} \
   CONFIG.PSU__USB1_COHERENCY {0} \
   CONFIG.PSU__USB1__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__USB1__RESET__ENABLE {0} \
   CONFIG.PSU__USB2_0__EMIO__ENABLE {0} \
   CONFIG.PSU__USB2_1__EMIO__ENABLE {0} \
   CONFIG.PSU__USB3_0__EMIO__ENABLE {0} \
   CONFIG.PSU__USB3_0__PERIPHERAL__ENABLE {1} \
   CONFIG.PSU__USB3_0__PERIPHERAL__IO {GT Lane2} \
   CONFIG.PSU__USB3_1__EMIO__ENABLE {0} \
   CONFIG.PSU__USB3_1__PERIPHERAL__ENABLE {0} \
   CONFIG.PSU__USB__RESET__MODE {Boot Pin} \
   CONFIG.PSU__USB__RESET__POLARITY {Active Low} \
   CONFIG.PSU__USE_DIFF_RW_CLK_GP0 {0} \
   CONFIG.PSU__USE_DIFF_RW_CLK_GP1 {0} \
   CONFIG.PSU__USE_DIFF_RW_CLK_GP2 {0} \
   CONFIG.PSU__USE_DIFF_RW_CLK_GP3 {0} \
   CONFIG.PSU__USE_DIFF_RW_CLK_GP4 {0} \
   CONFIG.PSU__USE_DIFF_RW_CLK_GP5 {0} \
   CONFIG.PSU__USE_DIFF_RW_CLK_GP6 {0} \
   CONFIG.PSU__USE__ADMA {0} \
   CONFIG.PSU__USE__APU_LEGACY_INTERRUPT {0} \
   CONFIG.PSU__USE__AUDIO {0} \
   CONFIG.PSU__USE__CLK {0} \
   CONFIG.PSU__USE__CLK0 {0} \
   CONFIG.PSU__USE__CLK1 {0} \
   CONFIG.PSU__USE__CLK2 {0} \
   CONFIG.PSU__USE__CLK3 {0} \
   CONFIG.PSU__USE__CROSS_TRIGGER {0} \
   CONFIG.PSU__USE__DDR_INTF_REQUESTED {0} \
   CONFIG.PSU__USE__DEBUG__TEST {0} \
   CONFIG.PSU__USE__EVENT_RPU {0} \
   CONFIG.PSU__USE__FABRIC__RST {1} \
   CONFIG.PSU__USE__FTM {0} \
   CONFIG.PSU__USE__GDMA {0} \
   CONFIG.PSU__USE__IRQ {0} \
   CONFIG.PSU__USE__IRQ0 {1} \
   CONFIG.PSU__USE__IRQ1 {1} \
   CONFIG.PSU__USE__M_AXI_GP0 {0} \
   CONFIG.PSU__USE__M_AXI_GP1 {0} \
   CONFIG.PSU__USE__M_AXI_GP2 {1} \
   CONFIG.PSU__USE__PROC_EVENT_BUS {0} \
   CONFIG.PSU__USE__RPU_LEGACY_INTERRUPT {0} \
   CONFIG.PSU__USE__RST0 {0} \
   CONFIG.PSU__USE__RST1 {0} \
   CONFIG.PSU__USE__RST2 {0} \
   CONFIG.PSU__USE__RST3 {0} \
   CONFIG.PSU__USE__RTC {0} \
   CONFIG.PSU__USE__STM {0} \
   CONFIG.PSU__USE__S_AXI_ACE {0} \
   CONFIG.PSU__USE__S_AXI_ACP {0} \
   CONFIG.PSU__USE__S_AXI_GP0 {0} \
   CONFIG.PSU__USE__S_AXI_GP1 {0} \
   CONFIG.PSU__USE__S_AXI_GP2 {0} \
   CONFIG.PSU__USE__S_AXI_GP3 {0} \
   CONFIG.PSU__USE__S_AXI_GP4 {0} \
   CONFIG.PSU__USE__S_AXI_GP5 {0} \
   CONFIG.PSU__USE__S_AXI_GP6 {0} \
   CONFIG.PSU__USE__USB3_0_HUB {0} \
   CONFIG.PSU__USE__USB3_1_HUB {0} \
   CONFIG.PSU__USE__VIDEO {0} \
   CONFIG.PSU__VIDEO_REF_CLK__ENABLE {0} \
   CONFIG.PSU__VIDEO_REF_CLK__FREQMHZ {33.333} \
   CONFIG.QSPI_BOARD_INTERFACE {custom} \
   CONFIG.SATA_BOARD_INTERFACE {custom} \
   CONFIG.SD0_BOARD_INTERFACE {custom} \
   CONFIG.SD1_BOARD_INTERFACE {custom} \
   CONFIG.SPI0_BOARD_INTERFACE {custom} \
   CONFIG.SPI1_BOARD_INTERFACE {custom} \
   CONFIG.SUBPRESET1 {Custom} \
   CONFIG.SUBPRESET2 {Custom} \
   CONFIG.SWDT0_BOARD_INTERFACE {custom} \
   CONFIG.SWDT1_BOARD_INTERFACE {custom} \
   CONFIG.TRACE_BOARD_INTERFACE {custom} \
   CONFIG.TTC0_BOARD_INTERFACE {custom} \
   CONFIG.TTC1_BOARD_INTERFACE {custom} \
   CONFIG.TTC2_BOARD_INTERFACE {custom} \
   CONFIG.TTC3_BOARD_INTERFACE {custom} \
   CONFIG.UART0_BOARD_INTERFACE {custom} \
   CONFIG.UART1_BOARD_INTERFACE {custom} \
   CONFIG.USB0_BOARD_INTERFACE {custom} \
   CONFIG.USB1_BOARD_INTERFACE {custom} \
 ] $zynq_ultra_ps_e

  # Create interface connections
  connect_bd_intf_net -intf_net PL_CLK_1 [get_bd_intf_ports PL_CLK] [get_bd_intf_pins MTS_block/PL_CLK]
  connect_bd_intf_net -intf_net PL_SYSREF_1 [get_bd_intf_ports PL_SYSREF] [get_bd_intf_pins MTS_block/PL_SYSREF]
  connect_bd_intf_net -intf_net dac1_clk_1 [get_bd_intf_ports dac1_clk] [get_bd_intf_pins rfdc/dac1_clk]
  connect_bd_intf_net -intf_net axi_gpio_0_GPIO [get_bd_intf_ports led_g_8bits] [get_bd_intf_pins axi_gpio_led/GPIO]
  connect_bd_intf_net -intf_net axi_gpio_0_GPIO2 [get_bd_intf_ports led_r_8bits] [get_bd_intf_pins axi_gpio_led/GPIO2]
  connect_bd_intf_net -intf_net sysref_in_0_1 [get_bd_intf_ports sysref_in] [get_bd_intf_pins rfdc/sysref_in]
  connect_bd_intf_net -intf_net zynq_ultra_ps_e_M_AXI_HPM0_LPD [get_bd_intf_pins axi_interconnect_pl/S00_AXI] [get_bd_intf_pins zynq_ultra_ps_e/M_AXI_HPM0_LPD]
  set m 0
  set peers {rfdc/s_axi axi_gpio_led/S_AXI MTS_block/s_axi_lite axi_intp/s_axi}
  foreach s $slaves { lappend peers eth100g/$s }
  foreach peer $peers {
    set mp [format M%02d_AXI $m]
    connect_bd_intf_net -intf_net axi_interconnect_pl_$mp [get_bd_intf_pins axi_interconnect_pl/$mp] [get_bd_intf_pins $peer]
    incr m
  }
  foreach tb [v49_tile_blocks] {
    connect_bd_intf_net -intf_net vin${tb}_1 [get_bd_intf_ports vin$tb] [get_bd_intf_pins rfdc/vin$tb]
    connect_bd_intf_net -intf_net rfdc_vout$tb [get_bd_intf_ports vout$tb] [get_bd_intf_pins rfdc/vout$tb]
  }
  # the converter streams straight into / out of eth100g
  connect_bd_intf_net -intf_net rfdc_M_ADC_AXIS [get_bd_intf_pins rfdc/M_ADC_AXIS] [get_bd_intf_pins eth100g/S_AXIS_ADC]
  connect_bd_intf_net -intf_net eth100g_M_AXIS_DAC [get_bd_intf_pins eth100g/M_AXIS_DAC] [get_bd_intf_pins rfdc/S_DAC_AXIS]

  # Create port connections
  connect_bd_net -net MTS_block_user_sysref [get_bd_pins MTS_block/user_sysref] [get_bd_pins rfdc/user_sysref_dac]
  connect_bd_net -net MTS_clk_wiz_interrupt [get_bd_pins MTS_block/interrupt] [get_bd_pins intp_concat/In0]
  connect_bd_net -net usp_rf_data_converter_irq [get_bd_pins intp_concat/In1] [get_bd_pins rfdc/irq]
  connect_bd_net -net intp_concat_dout [get_bd_pins axi_intp/intr] [get_bd_pins intp_concat/dout]
  connect_bd_net -net axi_intc_0_irq [get_bd_pins axi_intp/irq] [get_bd_pins zynq_ultra_ps_e/pl_ps_irq0]
  connect_bd_net -net adc_clk_convt_clk_out1 [get_bd_pins MTS_block/dac_adc_clk] [get_bd_pins dac_adc_clk_aresetn/slowest_sync_clk] [get_bd_pins rfdc/dac_adc_axis_aclk] [get_bd_pins eth100g/adc_clk]
  connect_bd_net -net dac_clk_aresetn_peripheral_aresetn [get_bd_pins dac_adc_clk_aresetn/peripheral_aresetn] [get_bd_pins rfdc/dac_adc_axis_aresetn] [get_bd_pins eth100g/adc_aresetn]
  connect_bd_net -net rst_ps8_99M_peripheral_aresetn [get_bd_pins MTS_block/pl_aresetn] [get_bd_pins axi_gpio_led/s_axi_aresetn] [get_bd_pins axi_interconnect_pl/aresetn] [get_bd_pins axi_intp/s_axi_aresetn] [get_bd_pins proc_sys_reset_pl/peripheral_aresetn] [get_bd_pins rfdc/s_axi_aresetn] [get_bd_pins eth100g/s_axi_aresetn]
  connect_bd_net -net zynq_ultra_ps_e_pl_clk1 [get_bd_pins MTS_block/pl_clk] [get_bd_pins axi_gpio_led/s_axi_aclk] [get_bd_pins axi_interconnect_pl/aclk] [get_bd_pins axi_intp/s_axi_aclk] [get_bd_pins proc_sys_reset_pl/slowest_sync_clk] [get_bd_pins rfdc/s_axi_aclk] [get_bd_pins zynq_ultra_ps_e/maxihpm0_lpd_aclk] [get_bd_pins zynq_ultra_ps_e/pl_clk0] [get_bd_pins eth100g/s_axi_aclk]
  connect_bd_net -net zynq_ultra_ps_e_pl_resetn0 [get_bd_pins dac_adc_clk_aresetn/ext_reset_in] [get_bd_pins proc_sys_reset_pl/ext_reset_in] [get_bd_pins zynq_ultra_ps_e/pl_resetn0]

  # the CMAC side: external ports, wired to cmac_100g in the RTL top
  # (v49_gen_top in fpga/flow/build.tcl)
  create_bd_port -dir O -from 3 -to 0 sfp_tx_disable_b
  connect_bd_net [get_bd_ports sfp_tx_disable_b] [get_bd_pins eth100g/sfp_tx_disable_b]
  create_bd_port -dir I -type clk -freq_hz 322265625 cmac_usr_clk
  set p [create_bd_port -dir I -type rst cmac_usr_rstn]
  set_property CONFIG.POLARITY {ACTIVE_LOW} $p
  connect_bd_net [get_bd_ports cmac_usr_clk] [get_bd_pins eth100g/usr_clk]
  connect_bd_net [get_bd_ports cmac_usr_rstn] [get_bd_pins eth100g/usr_rstn]
  make_bd_intf_pins_external [get_bd_intf_pins eth100g/M_AXIS_CMAC_TX]
  set_property name cmac_tx [get_bd_intf_ports M_AXIS_CMAC_TX_0]
  make_bd_intf_pins_external [get_bd_intf_pins eth100g/S_AXIS_CMAC_RX]
  set_property name cmac_rx [get_bd_intf_ports S_AXIS_CMAC_RX_0]
  set_property CONFIG.ASSOCIATED_BUSIF {cmac_tx:cmac_rx} [get_bd_ports cmac_usr_clk]
  set_property CONFIG.ASSOCIATED_RESET {cmac_usr_rstn} [get_bd_ports cmac_usr_clk]
  create_bd_port -dir O -from 31 -to 0 cmac_ctl
  create_bd_port -dir I -from 31 -to 0 cmac_status
  connect_bd_net [get_bd_ports cmac_ctl] [get_bd_pins eth100g/cmac_ctl]
  connect_bd_net [get_bd_ports cmac_status] [get_bd_pins eth100g/cmac_status]
  create_bd_port -dir I -from 31 -to 0 cmac_refclk_khz
  create_bd_port -dir I -from 31 -to 0 cmac_usrclk_khz
  connect_bd_net [get_bd_ports cmac_refclk_khz] [get_bd_pins eth100g/refclk_khz]
  connect_bd_net [get_bd_ports cmac_usrclk_khz] [get_bd_pins eth100g/usrclk_khz]
  create_bd_port -dir O -type clk cmac_init_clk
  connect_bd_net [get_bd_ports cmac_init_clk] [get_bd_pins zynq_ultra_ps_e/pl_clk0]

  # Create address segments (the PS map rfsoc_lib and the daemon expect)
  set ps [get_bd_addr_spaces zynq_ultra_ps_e/Data]
  assign_bd_address -offset 0x80200000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs MTS_block/MTS_clk_wiz/s_axi_lite/Reg] -force
  assign_bd_address -offset 0x80230000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs axi_gpio_led/S_AXI/Reg] -force
  assign_bd_address -offset 0x80240000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs axi_intp/S_AXI/Reg] -force
  assign_bd_address -offset 0x80280000 -range 0x00040000 -target_address_space $ps [get_bd_addr_segs rfdc/usp_rf_data_converter/s_axi/Reg] -force
  assign_bd_address -offset 0x80020000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs eth100g/udp_streamer/s_axi/reg0] -force
  assign_bd_address -offset 0x80030000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs eth100g/udp_player/s_axi/reg0] -force
  assign_bd_address -offset 0x80040000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs eth100g/cmac_gpio/S_AXI/Reg] -force
  assign_bd_address -offset 0x80050000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs eth100g/cmac_freq/S_AXI/Reg] -force
  if {$nch > 1} {
    assign_bd_address -offset 0x80060000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs eth100g/tx_beamformer/s_axi/*] -force
    assign_bd_address -offset 0x80070000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs eth100g/rx_beamformer/s_axi/*] -force
  }
  # 0x8008_0000 stays free (eth100g/tx_dpd of the DPD builds)
  assign_bd_address -offset 0x80090000 -range 0x00010000 -target_address_space $ps [get_bd_addr_segs eth100g/rx_rate/s_axi/*] -force

  current_bd_instance $oldCurInst
}
# End of create_root_design()

##################################################################
# MAIN FLOW
##################################################################

create_root_design "" $v49_nch
v49_apply_geometry $v49_nch $v49_F
validate_bd_design
verify_rate_variant $v49_F $v49_nch
save_bd_design
