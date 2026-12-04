###########################################################################################################
# zcu216_uhd_v49_245m76.xdc -- constraints of zcu216_uhd_v49_245m76.tcl (every channel count N, the
# 245.76 MHz clock family): the ZCU216 as a
# UHD device over 100 GbE. Only the pins the design uses; the RF converter pins are dedicated and the
# LEDs come from the board flow (axi_gpio_led, led_g_8bits / led_r_8bits). Pin comments from the
# ZCU216 master XDC (10 MAR 2020).
###########################################################################################################

# MTS: PL_CLK (LMK04828, 122.88 MHz) and PL_SYSREF (7.68 MHz) into MTS_block
set_property PACKAGE_PIN D11       [get_ports PL_SYSREF_clk_n] ;# Bank  89 VCCO - VCC1V8   - IO_L8N_HDGC_AD4N_89
set_property IOSTANDARD  LVDS_25   [get_ports PL_SYSREF_clk_n] ;# Bank  89 VCCO - VCC1V8   - IO_L8N_HDGC_AD4N_89
set_property PACKAGE_PIN E11       [get_ports PL_SYSREF_clk_p] ;# Bank  89 VCCO - VCC1V8   - IO_L8P_HDGC_AD4P_89
set_property IOSTANDARD  LVDS_25   [get_ports PL_SYSREF_clk_p] ;# Bank  89 VCCO - VCC1V8   - IO_L8P_HDGC_AD4P_89
set_property PACKAGE_PIN E9        [get_ports PL_CLK_clk_n] ;# Bank  89 VCCO - VCC1V8   - IO_L7N_HDGC_AD5N_89
set_property IOSTANDARD  LVDS_25   [get_ports PL_CLK_clk_n] ;# Bank  89 VCCO - VCC1V8   - IO_L7N_HDGC_AD5N_89
set_property PACKAGE_PIN E10       [get_ports PL_CLK_clk_p] ;# Bank  89 VCCO - VCC1V8   - IO_L7P_HDGC_AD5P_89
set_property IOSTANDARD  LVDS_25   [get_ports PL_CLK_clk_p] ;# Bank  89 VCCO - VCC1V8   - IO_L7P_HDGC_AD5P_89

create_clock -period 8.138 -name PL_CLK_clk -waveform {0.000 4.069} [get_ports PL_CLK_clk_p]

# Input delay for PL_SYSREF to meet the MTS requirements (PG269)
set_input_delay -clock [get_clocks PL_CLK_clk] -min -add_delay 2.0 [get_ports PL_SYSREF_clk_p];
set_input_delay -clock [get_clocks PL_CLK_clk] -max -add_delay 2.2 [get_ports PL_SYSREF_clk_p];

# PL_CLK reaches MTS_clk_wiz through a non-dedicated route. The nets are found by their path below
# the block design instance, so one file serves every design name (zcu216_v49_<N>ch_qsfp).
set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets -hierarchical -filter {NAME =~ "*/MTS_block/IBUFDS_PL_CLK/U0/USE_IBUFDS.GEN_IBUFDS*.IBUFDS_I/O"}]
set_property CLOCK_DEDICATED_ROUTE ANY_CMT_COLUMN [get_nets -hierarchical -filter {NAME =~ "*/MTS_block/BUFG_PL_CLK/U0/BUFG_O*"}]

###########################################################################################################
# 100GbE CAUI-4 on the four zSFP28 cages (cmac_100g in the RTL top, ip_design/cmac_100g)
#   GT channel sites are fixed by the cmac_caui4_gt IP (X0Y4 X0Y5 X0Y8 X0Y9);
#   the serial pins follow from them. Refclk: 8A34001 Q11 -> MGTREFCLK1_128.
###########################################################################################################
set_property PACKAGE_PIN Y34 [get_ports sfp_refclk_p]
set_property PACKAGE_PIN Y35 [get_ports sfp_refclk_n]
create_clock -period 6.400 -name sfp_refclk [get_ports sfp_refclk_p]

set_property PACKAGE_PIN K16 [get_ports {sfp_tx_disable_b[0]}]
set_property PACKAGE_PIN K17 [get_ports {sfp_tx_disable_b[1]}]
set_property PACKAGE_PIN K14 [get_ports {sfp_tx_disable_b[2]}]
set_property PACKAGE_PIN K15 [get_ports {sfp_tx_disable_b[3]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_tx_disable_b[*]}]

# Everything clocked from the GT refclk (QPLL, TX/RX user clocks) is
# asynchronous to the converter and PS clocks: every crossing goes through an
# XPM CDC macro, which carries its own constraints. One group = async to all.
set_clock_groups -asynchronous -group [get_clocks -include_generated_clocks sfp_refclk]

# TTL event inputs: ttl_in[0..7] = PMOD0_0..PMOD0_7 (pins from the ZCU216
# master XDC, 10 MAR 2020: bank 88, VCC1V8, LVCMOS18; the master XDC's
# PMOD0_*_LS nets, level-shifted to 3.3 V on the PMOD0 header). Each pin has
# ONE synchroniser in udp_streamer, feeding the TTL stamper: asynchronous,
# false path. Its first flop (pin_s1, adc_clk) stays in the
# fabric (ASYNC_REG, IOB "FALSE" in the RTL): this bank's HD I/O-logic flops
# have an 8 ns minimum period. NOT verified against the ZCU216 schematic: the
# header pin numbering, the level-shifter part (direction, drive, pull-ups)
# and whether the header side is 5 V tolerant -- check them before wiring a
# signal. No pull-up or pull-down here (the translator type is unknown).
set_property PACKAGE_PIN G15 [get_ports {ttl_in[0]}]
set_property PACKAGE_PIN G16 [get_ports {ttl_in[1]}]
set_property PACKAGE_PIN H14 [get_ports {ttl_in[2]}]
set_property PACKAGE_PIN H15 [get_ports {ttl_in[3]}]
set_property PACKAGE_PIN G13 [get_ports {ttl_in[4]}]
set_property PACKAGE_PIN H13 [get_ports {ttl_in[5]}]
set_property PACKAGE_PIN J13 [get_ports {ttl_in[6]}]
set_property PACKAGE_PIN J14 [get_ports {ttl_in[7]}]
set_property IOSTANDARD LVCMOS18 [get_ports {ttl_in[*]}]
set_false_path -from [get_ports {ttl_in[*]}]

# Timed TTL outputs (ttl_out.v): ttl_out_tri_io[0..7] = PMOD1_0..PMOD1_7
# (bank 88, VCC1V8, LVCMOS18; the master XDC's PMOD1_*_LS nets, level-shifted
# to 3.3 V on the PMOD1 header, J47). The block design's ttl_out gpio
# interface (TRI_O / TRI_T / TRI_I): the wrapper puts an IOBUF on every pin.
# Tri-stated (high-Z) from configuration until the host sets TTL_OUT_OE.
# The output value and the tri-state enable come straight from flops in
# udp_streamer's ttl_out (adc_clk), in the FABRIC: not the I/O logic --
# bank 88 is an HD bank, whose HDIOLOGIC flops have an 8 ns minimum period
# (pulse-width check -4.8 ns at a 312.5 MHz converter clock if packed
# there with IOB / IOB_TRI_REG, so they are not). No IOB on the ports here
# (ttl_out.v also marks them IOB "FALSE"). So the pin moves a route +
# buffer delay after the adc_clk edge, fixed per build; the device time of
# that edge is set by the RTL (D_OUT, TTL_OUT_INFO). The route is bounded,
# not false-pathed: level flop -> pad at most 4.0 ns, tri-state flop
# -> pad at most 8.0 ns (datapath only: clock-to-out + route + buffer). The
# level paths' floor is the HDIO output buffer, ~3.1 ns at the slow corner,
# so the eight pins stay within ~1 ns of each other and the flops near the
# bank (a test top of ttl_out + 8 IOBUFs on these pins, 312.5 MHz: 3.16 ..
# 3.40 ns, WPWS +1.058). The tri-state enable is untimed (OE changes are
# immediate writes). The build writes the achieved delay per pin to
# <name>.ttl_out_pads.rpt (flow/build.tcl, v49_ttl_out_pads). No
# set_output_delay: nothing external samples these pins synchronously to
# an FPGA clock. The read-back (TRI_I) is synchronised in udp_streamer:
# false path too. DRIVE / SLEW are the LVCMOS18 defaults (12 mA, SLOW).
# Jumper J27 (open by default) would tie PMOD1_0 / PMOD1_1 to the MSP430:
# keep it open.
# UNVERIFIED ON HARDWARE: nobody has yet driven a ZCU216 PMOD pin outward
# through the board's level shifter (its part, direction control and drive
# are not checked against the schematic); the first hardware test measures
# whether it drives and its rise / fall times.
set_property PACKAGE_PIN L17 [get_ports {ttl_out_tri_io[0]}]
set_property PACKAGE_PIN M17 [get_ports {ttl_out_tri_io[1]}]
set_property PACKAGE_PIN M14 [get_ports {ttl_out_tri_io[2]}]
set_property PACKAGE_PIN N14 [get_ports {ttl_out_tri_io[3]}]
set_property PACKAGE_PIN M15 [get_ports {ttl_out_tri_io[4]}]
set_property PACKAGE_PIN N15 [get_ports {ttl_out_tri_io[5]}]
set_property PACKAGE_PIN M16 [get_ports {ttl_out_tri_io[6]}]
set_property PACKAGE_PIN N16 [get_ports {ttl_out_tri_io[7]}]
set_property IOSTANDARD LVCMOS18 [get_ports {ttl_out_tri_io[*]}]
set_max_delay -datapath_only 4.0 -from [get_cells -hier -filter {NAME =~ *u_tout/o_q_reg*}] -to [get_ports {ttl_out_tri_io[*]}]
set_max_delay -datapath_only 8.0 -from [get_cells -hier -filter {NAME =~ *u_tout/t_q_reg*}] -to [get_ports {ttl_out_tri_io[*]}]
set_false_path -from [get_ports {ttl_out_tri_io[*]}]
