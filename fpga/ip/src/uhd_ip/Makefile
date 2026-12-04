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
# the beamformer checkers import rfsoc_lib (the daemon's library, <repo>/rfsoc)
export PYTHONPATH := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))../../../../rfsoc)$(if $(PYTHONPATH),:$(PYTHONPATH))

.PHONY: all sim sim-streamer sim-player sim-chain sim-ship sim-fmt sim-max sim-wide sim-interleave sim-bf sim-rbf sim-arb sim-ttl package ooc clean

all: sim sim-chain sim-ship sim-fmt sim-max sim-wide sim-interleave sim-bf sim-rbf sim-arb sim-ttl

# sc16 regression: S_WIDTH/M_WIDTH 128/256/512 x TICK_STEP 1/2
sim: sim-streamer sim-player
sim-streamer:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim.sh
sim-player:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim_player.sh
# the deep play-out chain (every v49 build has 8 stages; 64-word stages here
# so the bench fills and drains them): 4 slices per stage in lockstep, no
# slice written while full, flush_busy over every stage's reset-busy, and a
# timed burst still on the beat of its TSF
sim-chain:
	VIVADO_ROOT=$(VIVADO_ROOT) CHAIN=8 CHAIN_D=64 WIDTHS="128 512" TICK_STEPS=1 FMTS="0 3" sim/run_sim_player.sh

# the shipped geometry (every v49 build: TX_BUF_WORDS 32768, 8 stages x 4096
# words): the overflow phase parks the whole chain (32 k words, 64 k at
# fc32) and checks what it took against the geometry; the prog_full
# headroom per stage (fc32 at 512 bits: stage 0's) and the flush swept over
# every hop phase. ~2.5 min per width / format.
sim-ship:
	VIVADO_ROOT=$(VIVADO_ROOT) TXBW=32768 CHAIN=8 CHAIN_D=4096 WIDTHS="128 512" TICK_STEPS=1 FMTS="0 3" sim/run_sim_player.sh

# TTL event inputs and their TTL status packets, self-checking:
# udp_streamer -> udp_player -> axis_pkt_arb, with ARP replies, RX streaming, event storms
sim-ttl:
	VIVADO_ROOT=$(VIVADO_ROOT) sim/run_sim_ttl.sh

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
# templates' 312.5 MHz converter clock; the player with the block designs'
# TX buffer (v49_tx_buffer: 32768-word URAM + 8 x 4096 play-out chain), the
# streamer with the ZCU216's pin roles (8 TTL inputs, 8 timed TTL outputs);
# tx_clk 322.27 MHz
OOC_CFGS := udp_streamer:128:312.5 udp_streamer:256:312.5 udp_streamer:512:312.5 \
            udp_player:128:312.5 udp_player:256:312.5 udp_player:512:312.5
OOC_PLAYER   := TX_BUF_WORDS=32768 META_DEPTH=4096 XFER_DEPTH=512 CHAIN_STAGES=8 CHAIN_DEPTH=4096
OOC_STREAMER := TTL_N=8 TTL_OUT_N=8
ooc:
	mkdir -p ooc
	cd ooc && for c in $(OOC_CFGS); do \
	  set -- $$(echo $$c | tr : ' '); \
	  $(VIVADO) -mode batch -nojournal -log ooc_$$1_$$2.log -source ../ooc_timing.tcl \
	    -tclargs $$1 $$2 $$3 ooc_$$1_$$2 \
	    $$(if [ $$1 = udp_player ]; then echo $(OOC_PLAYER); else echo $(OOC_STREAMER); fi) \
	    > /dev/null & \
	done; wait; grep -h OOC_RESULT ooc_*.log

clean:
	rm -rf sim/build* ooc .pkg_tmp .Xil
