# uhd_ip -- the UHD / 100GbE data-plane cores (udp_streamer, udp_player,
# axis_pkt_arb, ch_interleave, tx_beamformer, rx_beamformer): sources,
# testbenches and IP packaging.
#
#   src/            the RTL (Verilog-2001, XPM macros); register maps in the headers
#   sim/            xsim testbenches + Python checkers (wire format: the Protocol, top AGENTS.md)
#   package_ip.tcl  -> ../../repo/uhd_ip/<core>_1.0 (user.org:uhd:<core>:1.0), the IP
#                   repo the block designs (fpga/boards/<board>/block_designs) import
#   ooc_timing.tcl  out-of-context synth + place + route timing check
#
# After any change under src/: the matching sims (`make all` runs every one),
# then `make package`; commit src/ together with ../../repo/uhd_ip.
# Vivado 2021.1: the one on PATH, else Xilinx's default install location
VIVADO_ROOT ?= $(or $(patsubst %/bin/vivado,%,$(realpath $(shell command -v vivado 2>/dev/null))),/tools/Xilinx/Vivado/2021.1)
VIVADO      := $(VIVADO_ROOT)/bin/vivado

.PHONY: all sim sim-streamer sim-player sim-fmt sim-max sim-wide sim-interleave sim-bf sim-rbf sim-arb sim-gap sim-rate sim-loop package ooc clean

all: sim sim-fmt sim-max sim-wide sim-interleave sim-bf sim-rbf sim-arb sim-gap sim-rate sim-loop

# sc16 regression: S_WIDTH/M_WIDTH 128/256/512 x TICK_STEP 1/2
sim: sim-streamer sim-player
sim-streamer:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim.sh
sim-player:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim_player.sh

# over-the-wire format sweep (Protocol §10): sc16/sc8/sc12/fc32 x 128/256/512
sim-fmt:
	VIVADO_ROOT=$(VIVADO_ROOT) FMTS="0 1 2 3" TICK_STEPS=1 sim/run_sim.sh
	VIVADO_ROOT=$(VIVADO_ROOT) FMTS="0 1 2 3" TICK_STEPS=1 sim/run_sim_player.sh

# max-rate geometry: 512-bit beats with a 16-slot group per cycle (the
# templates' top rates, 5 GS/s): sc8 / sc12 must neither overflow nor
# underflow; sc16 there is beyond the 100G link (drops allowed). Plus the
# 2 MiB TX buffer.
sim-max:
	VIVADO_ROOT=$(VIVADO_ROOT) FAST=1 WIDTHS=512 TICK_STEPS=1 FMTS="1 2 0" sim/run_sim.sh
	VIVADO_ROOT=$(VIVADO_ROOT) FAST=1 WIDTHS=512 TICK_STEPS=1 FMTS="1 2" sim/run_sim_player.sh
	VIVADO_ROOT=$(VIVADO_ROOT) FAST=1 TXBW=32768 WIDTHS=512 TICK_STEPS=1 FMTS=1 sim/run_sim_player.sh

# the cores' 1024-bit beat (Protocol §10; no v49 build has one): 187.5 MHz,
# one sc8 wire word per cycle (6 GS/s, 96 Gb/s), sc8 only: sc8 must neither
# overflow nor underflow; the streamer must drop (and count) every packet of
# the other formats.
sim-wide:
	VIVADO_ROOT=$(VIVADO_ROOT) WIDTHS=1024 TICK_STEPS=1 FMTS="1 0 2 3" sim/run_sim.sh
	VIVADO_ROOT=$(VIVADO_ROOT) WIDTHS=1024 TICK_STEPS=1 FMTS=1 sim/run_sim_player.sh
	VIVADO_ROOT=$(VIVADO_ROOT) TXBW=32768 WIDTHS=1024 TICK_STEPS=1 FMTS=1 sim/run_sim_player.sh

# the low-rate chains (rx_rate / tx_rate) at depth g: the streamer's
# s_axis_tvalid and the player's adc_time one beat in 2^g cycles, the DAC
# tready one cycle in 2^g (phase 0 and 2^g / 2). g = 1 and 6 over every format
# and width, g = 2..5 sc16 at 128 bits.
sim-gap:
	for g in 1 6; do \
	  VIVADO_ROOT=$(VIVADO_ROOT) GAP=$$g TICK_STEPS=1 FMTS="0 1 2 3" sim/run_sim.sh || exit 1; \
	  for p in 0 $$((1 << ($$g - 1))); do \
	    VIVADO_ROOT=$(VIVADO_ROOT) GAP=$$g GPH=$$p TICK_STEPS=1 FMTS="0 1 2 3" sim/run_sim_player.sh || exit 1; \
	  done; \
	done
	for g in 2 3 4 5; do \
	  VIVADO_ROOT=$(VIVADO_ROOT) GAP=$$g WIDTHS=128 TICK_STEPS=1 FMTS=0 sim/run_sim.sh || exit 1; \
	  for p in 0 $$((1 << ($$g - 1))); do \
	    VIVADO_ROOT=$(VIVADO_ROOT) GAP=$$g GPH=$$p WIDTHS=128 TICK_STEPS=1 FMTS=0 sim/run_sim_player.sh || exit 1; \
	  done; \
	done

# the low-rate chains' hubs (rx_rate / tx_rate) with their real FIR Compiler
# stages, every geometry of the v49 designs, every depth, bit-exact against
# sim/check_rate.py (DIR=rx|tx, GEOMS="N:SPC:K:G ...", RATE_NIN=<samples>)
sim-rate:
	VIVADO_ROOT=$(VIVADO_ROOT) DIR="$(or $(DIR),rx tx)" RATE_NIN=$(or $(RATE_NIN),256) sim/run_sim_rate.sh

# the chains' TX -> RX timing end to end: udp_player -> tx_slice -> tx_rate ->
# loop -> rx_rate -> udp_streamer, real FIR stages; every timed burst of every
# chain release, with and without stream_setup_tx between bursts, at one delay
# (sim/run_sim_loop.sh: LOOPS, TOGGLES)
sim-loop:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim_loop.sh

sim-interleave:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim_interleave.sh

# axis_pkt_arb against its previous skid-buffer form (sim/axis_pkt_arb_skid_ref.v):
# every port, every cycle, random traffic and backpressure
sim-arb:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim_arb.sh

# beamformers (Protocol §11), every v49 (N_CH, BEAT_W, clock) geometry
sim-bf:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim_bf.sh
sim-rbf:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim_rbf.sh

package:
	$(VIVADO) -mode batch -nojournal -nolog -notrace -source package_ip.tcl

# the deployed converter geometries (128, 256 and 512-bit beats), all at the
# templates' 312.5 MHz converter clock; the player with the 2 MiB
# (32768-word) TX buffer; tx_clk 322.27 MHz
OOC_CFGS := udp_streamer:128:312.5 udp_streamer:256:312.5 udp_streamer:512:312.5 \
            udp_player:128:312.5 udp_player:256:312.5 udp_player:512:312.5
ooc:
	mkdir -p ooc
	cd ooc && for c in $(OOC_CFGS); do \
	  set -- $$(echo $$c | tr : ' '); \
	  $(VIVADO) -mode batch -nojournal -log ooc_$$1_$$2.log -source ../ooc_timing.tcl \
	    -tclargs $$1 $$2 $$3 ooc_$$1_$$2 $$([ $$1 = udp_player ] && echo TX_BUF_WORDS=32768) \
	    > /dev/null & \
	done; wait; grep -h OOC_RESULT ooc_*.log

clean:
	rm -rf sim/build* ooc .pkg_tmp .Xil
