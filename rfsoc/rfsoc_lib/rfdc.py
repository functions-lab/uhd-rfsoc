import logging
import xrfdc
import time
import contextlib

from xrfdc import RFdcDacTile, RFdcAdcTile

from rfsoc_lib.rfdc_config import RFDC_CONFIG
from rfsoc_lib.rfdc_type import MyRFdcType


def nco_on_sysref():
    """True when mixer/NCO/QMC updates are applied on a SYSREF edge.

    RFDC_CONFIG['NCOEventSource']: "TILE" (default) applies them per tile
    as they are written; "SYSREF" holds them until setup() pulses SYSREF into
    the converters, so every tile takes its NCO frequency and phase reset on
    the same edge (cross-tile phase alignment). SYSREF must be running for it --
    with no SYSREF an update never lands.
    """
    src = str(RFDC_CONFIG.get('NCOEventSource', 'TILE')).upper()
    if src not in ('TILE', 'SYSREF'):
        raise ValueError(f"NCOEventSource {src!r}: expected TILE or SYSREF")
    return src == 'SYSREF'


def iq_blocks(kind, q=False):
    """The (tile, block)s of `kind` ('ADC' / 'DAC') the build compiled
    I/Q->I/Q (Protocol §12; the daemon puts them in RFDC_CONFIG from the
    .hwh): the pairs' I converters (C2C mixer), or with q=True their Q
    converters (block + 1), which have no digital path -- no mixer, factor
    or NCO -- and take only analog settings."""
    return {tuple(x) for x in RFDC_CONFIG.get(f'{kind}{"C2CQBlocks" if q else "C2CBlocks"}', ())}


# xrfdc constants by value where an older wrapper lacks the name (xrfdc.h)
MIXER_MODE_C2C = getattr(xrfdc, 'MIXER_MODE_C2C', 1)
MIXER_SCALE_0P7 = getattr(xrfdc, 'MIXER_SCALE_0P7', 2)


class MyRFdcStatus:
    """Status of RF Data Converter"""

    def __init__(self, rfdc):
        # Keep the rfdc handle: IPStatus must be RE-READ for anything dynamic
        # (TileState is a property of the running hardware; measured on a
        # ZCU216, a snapshot read 15 on every tile right after ShutDown()).
        # Enable masks are static configuration and stay snapshotted.
        self._rfdc = rfdc
        self.dac_tile_status = rfdc.IPStatus['DACTileStatus']
        self.adc_tile_status = rfdc.IPStatus['ADCTileStatus']
        self.dac_tile_mask_out = [False, False, False, False]
        self.adc_tile_mask_out = [False, False, False, False]
        # DAC IQ-to-IQ or IQ-to-Real mask
        dac_iq2iq_mask_out = [False, True, False, True]
        dac_iq2r_mask_out = [False, False, False, False]
        dac_r2r_mask_out = [False, False, False, False]
        # ADC IQ-to-IQ or Real-to-IQ mask
        adc_iq2iq_mask_out = [False, True, False, True]
        adc_r2iq_mask_out = [False, False, False, False]
        adc_r2r_mask_out = [False, False, False, False]
        # DAC and ADC mask mode
        self.adc_block_mask_out = adc_r2iq_mask_out
        self.dac_block_mask_out = dac_iq2r_mask_out

        self.dac_clk_dist_status = rfdc.ClkDistribution['DAC']
        self.adc_clk_dist_status = rfdc.ClkDistribution['ADC']

    def get_dac_tile_enb(self, tile_id):
        return self.dac_tile_status[tile_id]['IsEnabled'] and not self.dac_tile_mask_out[tile_id]

    def get_dac_tile_state(self, tile_id):
        return self._rfdc.IPStatus['DACTileStatus'][tile_id]['TileState']

    def get_dac_block_enb(self, tile_id, block_id):
        if self.dac_block_mask_out[block_id]:
            return False
        else:
            return self.dac_tile_status[tile_id]['BlockStatusMask'] & (1 << block_id)

    def get_dac_clk_dist(self, tile_id):
        return self.dac_clk_dist_status[tile_id]

    def get_adc_tile_enb(self, tile_id):
        return self.adc_tile_status[tile_id]['IsEnabled'] and not self.adc_tile_mask_out[tile_id]

    def get_adc_tile_state(self, tile_id):
        return self._rfdc.IPStatus['ADCTileStatus'][tile_id]['TileState']

    def get_adc_block_enb(self, tile_id, block_id):
        if self.adc_block_mask_out[block_id]:
            return False
        else:
            return self.adc_tile_status[tile_id]['BlockStatusMask'] & (1 << block_id)

    def get_adc_clk_dist(self, tile_id):
        return self.adc_clk_dist_status[tile_id]


class MyRFdcDACTile(RFdcDacTile):
    """New DAC tile class that inherits everything from Xilinx's RFdcDacTile class"""

    def __init__(self, tile_id, rfdc_dac_tile=None):
        if rfdc_dac_tile is not None:
            # The __dict__ of an instance holds all instance attributes, the above merely copies over all of those attributes to the new instance.
            self.__dict__.update(rfdc_dac_tile.__dict__)
        self._tile_id = tile_id
        self._tile_phy_id = tile_id + 228

    @property
    def tile_id(self):
        return self._tile_id

    @property
    def tile_phy_id(self):
        return self._tile_phy_id


class MyRFdcADCTile(RFdcAdcTile):
    """New ADC tile class that inherits everything from Xilinx's RFdcAdcTile class"""

    def __init__(self, tile_id, rfdc_adc_tile=None):
        if rfdc_adc_tile is not None:
            self.__dict__.update(rfdc_adc_tile.__dict__)
        self._tile_id = tile_id
        self._tile_phy_id = tile_id + 224

    @property
    def tile_id(self):
        return self._tile_id

    @property
    def tile_phy_id(self):
        return self._tile_phy_id


class MyRFdcFreqConfig:
    """RFDC clock and sampling rate configuration"""

    def __init__(self, ref_clk, dac_samp_rate, dac_nco, dac_interp_rate, adc_samp_rate, adc_nco, adc_interp_rate, clock_src=xrfdc.CLK_SRC_PLL):
        self.ref_clk = ref_clk
        self.clock_src = clock_src
        self.dac_samp_rate = dac_samp_rate
        self.dac_nco = dac_nco
        self.dac_interp_rate = dac_interp_rate
        self.adc_samp_rate = adc_samp_rate
        self.adc_nco = adc_nco
        self.adc_interp_rate = adc_interp_rate
        self.check_config()

    def mandatory_check(self):
        # Check reference clock
        if self.clock_src == xrfdc.CLK_SRC_PLL:
            ref_clk_min, ref_clk_max = RFDC_CONFIG['RefClockForPLLMin'], RFDC_CONFIG['RefClockForPLLMax']
            assert self.ref_clk >= ref_clk_min and self.ref_clk <= ref_clk_max, f"Reference clock frequency shall fall between {ref_clk_min}, {ref_clk_max} Hz if on-chip PLL is enabled."
        else:  # xrfdc.CLK_SRC_EXT
            ref_clk_min_for_dac = RFDC_CONFIG['RefClockNoPLLDacMin']
            ref_clk_max_for_dac = RFDC_CONFIG['RefClockNoPLLDacMax']
            ref_clk_min_for_adc = RFDC_CONFIG['RefClockNoPLLAdcMin']
            ref_clk_max_for_adc = RFDC_CONFIG['RefClockNoPLLAdcMax']
            err_msg = f"Reference clock frequency shall be above DAC:{ref_clk_min_for_dac} or ADC:{ref_clk_min_for_adc} Hz if on-chip PLL is bypassed."
            assert self.ref_clk >= ref_clk_min_for_dac and self.ref_clk >= ref_clk_min_for_adc, err_msg
            # The bypassed tile samples at its reference, so this bound is the
            # converter's own rate limit (fs 2500 sits inside both)
            err_msg = f"Reference clock frequency shall fall below DAC:{ref_clk_max_for_dac} or ADC:{ref_clk_max_for_adc} Hz if on-chip PLL is bypassed."
            if self.ref_clk > ref_clk_max_for_dac or self.ref_clk > ref_clk_max_for_adc:
                logging.warning(err_msg)
        # Check NCO range
        err_msg = f"DAC NCO shall fall between -1/2*Fs and 1/2*Fs"
        if self.dac_samp_rate / 2 >= self.dac_nco >= -self.dac_samp_rate / 2:
            logging.warning(err_msg)
        err_msg = f"ADC NCO shall fall between 0 and 1/2*Fs"
        if self.adc_samp_rate / 2 >= self.adc_nco >= -self.adc_samp_rate / 2:
            logging.warning(err_msg)

    def comm_sys_check(self):
        # Check NCO diirection
        err_msg = f"DAC NCO is normally > 0 while ADC is normally < 0"
        assert self.dac_nco >= 0 and self.adc_nco <= 0, err_msg

    def filter_check(self):
        # Check whether interpolation/decimator factor is valid
        valid_factor_list = [1, 2, 3, 4, 5, 6, 8, 10, 12, 16, 20, 24, 40]
        assert self.dac_interp_rate in valid_factor_list and self.adc_interp_rate in valid_factor_list, f"Interpolation or decimation factor does not fall in the valid range."

    def check_config(self):
        self.checker_list = [self.mandatory_check,
                             self.comm_sys_check, self.filter_check]
        for checker in self.checker_list:
            checker()


class MyRFdcConfig:

    @staticmethod
    def clock_src_for(ref_clk):
        """Pick the tile clock source the reference frequency implies.

        The builds bypass the in-tile PLL and take the sample clock straight
        from the LMX2594 (Refclk_Freq = fs, PLL_Enable false), so their
        reference sits far above RefClockForPLLMax: CLK_SRC_EXT. A reference
        inside the PLL's range is a PLL design: CLK_SRC_PLL.
        """
        if ref_clk > RFDC_CONFIG['RefClockForPLLMax']:
            return xrfdc.CLK_SRC_EXT
        return xrfdc.CLK_SRC_PLL

    def __init__(self):
        self.freq_cfg = MyRFdcFreqConfig(
            ref_clk=RFDC_CONFIG['RefClockForPLL'],
            dac_samp_rate=RFDC_CONFIG['DACSampleRate'],
            dac_nco=RFDC_CONFIG['DACNCO'],
            dac_interp_rate=RFDC_CONFIG['DACInterpolationRate'],
            adc_samp_rate=RFDC_CONFIG['ADCSampleRate'],
            adc_nco=RFDC_CONFIG['ADCNCO'],
            adc_interp_rate=RFDC_CONFIG['ADCInterpolationRate'],
            clock_src=self.clock_src_for(RFDC_CONFIG['RefClockForPLL'])
        )

        self.dac_block_cfg = {
            'InterpolationFactor': self.freq_cfg.dac_interp_rate,
            'NyquistZone': RFDC_CONFIG['DACNyquistZone'],
            'UpdateEvent': xrfdc.EVENT_MIXER,
            'InvSincFIR': RFDC_CONFIG['InvSincFIR'],
        }
        self.dac_block_mixer_cfg = {
            'CoarseMixFreq': xrfdc.COARSE_MIX_BYPASS,
            'EventSource': xrfdc.EVNT_SRC_TILE,
            'FineMixerScale': xrfdc.MIXER_SCALE_1P0,
            'Freq': self.freq_cfg.dac_nco,
            'MixerMode': xrfdc.MIXER_MODE_C2R,
            'MixerType': xrfdc.MIXER_TYPE_FINE,
            'PhaseOffset': 0,
        }

        self.adc_block_cfg = {
            'DecimationFactor': self.freq_cfg.adc_interp_rate,
            'NyquistZone': RFDC_CONFIG['ADCNyquistZone'],
            'UpdateEvent': xrfdc.EVENT_MIXER,
        }
        self.adc_block_mixer_cfg = {
            'CoarseMixFreq': xrfdc.COARSE_MIX_BYPASS,
            'EventSource': xrfdc.EVNT_SRC_TILE,
            'FineMixerScale': xrfdc.MIXER_SCALE_1P0,
            'Freq': self.freq_cfg.adc_nco,
            'MixerMode': xrfdc.MIXER_MODE_R2C,
            'MixerType': xrfdc.MIXER_TYPE_FINE,
            'PhaseOffset': 0
        }


class MyRFdc:
    """My class for controlling the RF Data Converter."""

    def __init__(self, rfdc_ip, debug_mode=False):
        self.rfdc = rfdc_ip
        self.rfdc_status = MyRFdcStatus(self.rfdc)
        self.rfdc_cfg = MyRFdcConfig()
        self.dac_tiles = [MyRFdcDACTile(
            tile_id, tile) for tile_id, tile in enumerate(self.rfdc.dac_tiles)]
        self.adc_tiles = [MyRFdcADCTile(
            tile_id, tile) for tile_id, tile in enumerate(self.rfdc.adc_tiles)]
        self.clock_src = self.rfdc_cfg.freq_cfg.clock_src
        self.debug_mode = debug_mode

    def init(self):
        """Power on DAC/ADC tiles"""
        # Power on DAC tiles
        for tile in self.dac_tiles:
            self.power_on_dac_tile(tile)
        # Power on ADC tiles
        for tile in self.adc_tiles:
            self.power_on_adc_tile(tile)

    def setup(self):
        """Configure DAC/ADC blocks"""
        # Configure DAC blocks within each tile
        with self._sysref_update(self.rfdc.mts_dac_config):
            for tile in self.dac_tiles:
                self.config_dac_blocks(tile)
        # Configure ADC blocks within each tile
        with self._sysref_update(self.rfdc.mts_adc_config):
            for tile in self.adc_tiles:
                self.config_adc_blocks(tile)

    @contextlib.contextmanager
    def _sysref_update(self, mts_config):
        """In SYSREF mode, gate SYSREF off while the blocks are written, then
        pulse it so every tile applies its mixer/QMC update on one edge."""
        if not nco_on_sysref():
            yield
            return
        mts_config.SysRef_Enable = 0
        yield
        mts_config.SysRef_Enable = 1
        time.sleep(1)  # wait for a SYSREF edge to be detected
        mts_config.SysRef_Enable = 0

    def _dynamic_pll_config(self, kind, tile, samp_rate):
        """DynamicPLLConfig, tolerating a tile that receives a distributed clock.

        With the tile PLL bypassed (CLK_SRC_EXT) on a design that distributes
        the sample clock from one tile to its neighbours, the driver refuses a
        source setting on the receiving tiles ("Invalid Source value (2) for
        DAC 0"): their clock is set by the distributing tile. That refusal is
        not an error. Whether the tile really has a clock is decided by the
        TileState == 15 check that follows -- a tile without one still fails
        loudly.
        """
        try:
            tile.DynamicPLLConfig(
                self.clock_src, self.rfdc_cfg.freq_cfg.ref_clk, samp_rate)
        except RuntimeError as e:
            if self.clock_src == xrfdc.CLK_SRC_EXT and "Invalid Source value" in str(e):
                logging.info(f"{kind} tile {tile.tile_id}: clock comes from the "
                             f"distributing tile; source not set here")
            else:
                raise

    def power_on_dac_tile(self, tile):
        """Power on DAC tiles."""
        if self.rfdc_status.get_dac_tile_enb(tile.tile_id):
            # Configure a single tile
            self._dynamic_pll_config("DAC", tile, RFDC_CONFIG[f'DACSampleRate{tile.tile_id}'])
            time.sleep(1)
            tile.SetupFIFO(True)
            # Check tile state
            tile_state = self.rfdc_status.get_dac_tile_state(tile.tile_id)
            if tile_state < 15:
                err_msg = f"DAC tile {tile.tile_id} ({tile.tile_phy_id}) is NOT fully powered up! Stuck at Step {tile_state}: {MyRFdcType.POWER_ON_SEQUENCE_STEPS[tile_state]['State']} Description: {MyRFdcType.POWER_ON_SEQUENCE_STEPS[tile_state]['Description']}"
                if 6 <= tile_state <= 10 and self.debug_mode:
                    logging.info(
                        self.rfdc_status.get_dac_clk_dist(tile.tile_id))
                raise Exception(err_msg)
            logging.info(
                f"DAC tile {tile.tile_id} ({tile.tile_phy_id}) is fully powered up!")

    def power_on_adc_tile(self, tile):
        """Power on ADC tiles."""
        if self.rfdc_status.get_adc_tile_enb(tile.tile_id):
            # Configure a single tile
            self._dynamic_pll_config("ADC", tile, RFDC_CONFIG[f'ADCSampleRate{tile.tile_id}'])
            time.sleep(1)
            tile.SetupFIFO(True)
            # Check tile state
            tile_state = self.rfdc_status.get_adc_tile_state(tile.tile_id)
            if tile_state < 15:
                err_msg = f"ADC tile {tile.tile_id} ({tile.tile_phy_id}) is NOT fully powered up! Stuck at Step {tile_state}: {MyRFdcType.POWER_ON_SEQUENCE_STEPS[tile_state]['State']} Description: {MyRFdcType.POWER_ON_SEQUENCE_STEPS[tile_state]['Description']}"
                if 6 <= tile_state <= 10 and self.debug_mode:
                    logging.info(
                        self.rfdc_status.get_adc_clk_dist(tile.tile_id))
                raise Exception(err_msg)
            logging.info(
                f"ADC tile {tile.tile_id} ({tile.tile_phy_id}) is fully powered up!")

    @staticmethod
    def _check_nco(kind, tile, nco_freq_mhz):
        fs = RFDC_CONFIG[f'{kind}SampleRate{tile.tile_id}']
        if not (fs / 2 >= nco_freq_mhz >= -fs / 2):
            logging.warning(f"{kind} NCO ({nco_freq_mhz}) shall fall between "
                            f"-1/2*Fs ({-fs / 2}) and 1/2*Fs ({fs / 2})")

    @staticmethod
    def _apply_mixer(block):
        """Apply a written mixer setting: now (TILE), or on the next SYSREF
        edge with the NCO phase reset there too (SYSREF)."""
        if nco_on_sysref():
            block.ResetNCOPhase()
        else:
            block.UpdateEvent(xrfdc.EVENT_MIXER)

    @staticmethod
    def _block_mixer_cfg(base, kind, tile_id, block_id):
        """The mixer dict for one block: its own NCO (per-block key, falling
        back to the flat one) and the configured event source. The I
        converter of an I/Q->I/Q pair (iq_blocks) mixes complex to complex
        (C2C) at scale 0.7, as the driver's AUTO scale does for every mode but
        R2C: a full-scale I and Q rotated by the NCO reach sqrt(2) of full
        scale, which 1.0 would clip (3 dB of headroom)."""
        cfg = dict(base)
        cfg['Freq'] = RFDC_CONFIG[f'{kind}NCO{tile_id}{block_id}']
        if (tile_id, block_id) in iq_blocks(kind):
            cfg['MixerMode'] = MIXER_MODE_C2C
            cfg['FineMixerScale'] = MIXER_SCALE_0P7
        if nco_on_sysref():
            cfg['EventSource'] = xrfdc.EVNT_SRC_SYSREF
        return cfg

    @staticmethod
    def _write_nco(kind, tile, block_id, block, nco_freq_mhz):
        """The NCO frequency of a block. On the I converter of an I/Q pair
        the whole C2C mixer goes with it (mode C2C, scale 0.7): the DAC tile
        reset inside MTS (mts.py) brings back the compiled mixer settings,
        and this is the write every bring-up, retune and tune ends with."""
        if (tile.tile_id, block_id) in iq_blocks(kind):
            cfg = dict(block.MixerSettings)
            cfg.update({'Freq': nco_freq_mhz, 'MixerMode': MIXER_MODE_C2C,
                        'FineMixerScale': MIXER_SCALE_0P7})
            block.MixerSettings = cfg
        else:
            block.MixerSettings['Freq'] = nco_freq_mhz

    @staticmethod
    def _config_q_block(kind, tile, block_id, nyquist_zone):
        """The Q converter of an I/Q->I/Q pair: analog only (its digital
        path is the I converter's). The Nyquist zone is the analog side's
        (calibration); anything the driver refuses there is logged, the
        pair's stream is the I block's."""
        try:
            tile.blocks[block_id].NyquistZone = nyquist_zone
        except Exception as e:
            logging.warning(f"{kind} tile {tile.tile_id} block {block_id} (Q of an I/Q "
                            f"pair): NyquistZone not set ({e})")
        logging.info(f"{kind} tile {tile.tile_id} {kind} block {block_id} is the Q "
                     f"converter of an I/Q pair (analog only)")

    def config_dac_nco(self, tile, block_id, nco_freq_mhz):
        """Configure the NCO freq of a DAC block (within +-Fs/2; negative
        for a carrier of an even Nyquist zone)"""
        self._check_nco("DAC", tile, nco_freq_mhz)
        block_enabled = self.rfdc_status.get_dac_block_enb(
            tile.tile_id, block_id)
        if (tile.tile_id, block_id) in iq_blocks("DAC", q=True):
            return      # Q of an I/Q pair: its I converter's NCO mixes both
        if block_enabled:
            block = tile.blocks[block_id]
            self._write_nco("DAC", tile, block_id, block, nco_freq_mhz)
            self._apply_mixer(block)
            logging.info(
                f"DAC tile {tile.tile_id} DAC block {block_id} NCO frequency is set to {nco_freq_mhz} MHz!")
        else:
            logging.info(
                f"DAC tile {tile.tile_id} DAC block {block_id} is NOT enabled!")

    def config_dac_block(self, tile, block_id):
        """Configure a single DAC block within a tile."""
        block_enabled = self.rfdc_status.get_dac_block_enb(
            tile.tile_id, block_id)
        if block_enabled and (tile.tile_id, block_id) in iq_blocks("DAC", q=True):
            self._config_q_block("DAC", tile, block_id, self.rfdc_cfg.dac_block_cfg['NyquistZone'])
        elif block_enabled:
            block = tile.blocks[block_id]
            block.NyquistZone = self.rfdc_cfg.dac_block_cfg['NyquistZone']
            block.MixerSettings = self._block_mixer_cfg(
                self.rfdc_cfg.dac_block_mixer_cfg, 'DAC', tile.tile_id, block_id)
            # Same guard as the ADC: rewriting an unchanged interpolation still
            # re-derives the DAC fabric width and breaks the compiled gearbox.
            interp = RFDC_CONFIG[f'DACInterpFactor{tile.tile_id}{block_id}']
            if block.InterpolationFactor != interp:
                block.InterpolationFactor = interp
            self._apply_mixer(block)
            block.QMCSettings = {'EnablePhase': 0, 'EnableGain': 0, 'GainCorrectionFactor': 0.0,
                                 'PhaseCorrectionFactor': 0.0, 'OffsetCorrectionFactor': 0,
                                 'EventSource': xrfdc.EVNT_SRC_SYSREF if nco_on_sysref() else xrfdc.EVNT_SRC_IMMEDIATE}
            block.InvSincFIR = self.rfdc_cfg.dac_block_cfg['InvSincFIR']
            logging.info(
                f"DAC tile {tile.tile_id} DAC block {block_id} is enabled!")
        else:
            logging.info(
                f"DAC tile {tile.tile_id} DAC block {block_id} is NOT enabled!")

    def config_dac_blocks(self, tile):
        """Configure all DAC blocks within a tile."""
        for block_id in range(len(tile.blocks)):
            self.config_dac_block(tile, block_id)

    def config_adc_nco(self, tile, block_id, nco_freq_mhz):
        """Configure the NCO freq of an ADC block (within +-Fs/2; positive
        for a carrier of an even Nyquist zone)"""
        self._check_nco("ADC", tile, nco_freq_mhz)
        block_enabled = self.rfdc_status.get_adc_block_enb(
            tile.tile_id, block_id)
        if (tile.tile_id, block_id) in iq_blocks("ADC", q=True):
            return      # Q of an I/Q pair: its I converter's NCO mixes both
        block = tile.blocks[block_id]
        if block_enabled:
            self._write_nco("ADC", tile, block_id, block, nco_freq_mhz)
            self._apply_mixer(block)
            logging.info(
                f"ADC tile {tile.tile_id} ADC block {block_id} NCO frequency is set to {nco_freq_mhz} MHz!")
        else:
            logging.info(
                f"ADC tile {tile.tile_id} ADC block {block_id} is NOT enabled!")

    def config_adc_block(self, tile, block_id):
        """Configure a single ADC block within a tile."""
        block_enabled = self.rfdc_status.get_adc_block_enb(
            tile.tile_id, block_id)
        if block_enabled and (tile.tile_id, block_id) in iq_blocks("ADC", q=True):
            self._config_q_block("ADC", tile, block_id, self.rfdc_cfg.adc_block_cfg['NyquistZone'])
        elif block_enabled:
            block = tile.blocks[block_id]
            block.NyquistZone = self.rfdc_cfg.adc_block_cfg['NyquistZone']
            block.MixerSettings = self._block_mixer_cfg(
                self.rfdc_cfg.adc_block_mixer_cfg, 'ADC', tile.tile_id, block_id)
            # WRITE THE DECIMATION ONLY IF IT DIFFERS FROM WHAT THE BITSTREAM
            # COMPILED. XRFdc_SetDecimationFactor is not an idempotent register
            # write: even when the value is unchanged the driver re-derives the
            # fabric interface width from its own defaults, which clobbers the
            # compiled Data_Width gearbox (measured on a ZCU216 with Data_Width
            # 8: the ADC then handed the fabric two complex samples per clock
            # instead of four, every capture 2x time-compressed).
            decim = RFDC_CONFIG[f'ADCDecimFactor{tile.tile_id}{block_id}']
            if block.DecimationFactor != decim:
                block.DecimationFactor = decim
            self._apply_mixer(block)
            block.QMCSettings = {'EnablePhase': 0, 'EnableGain': 0, 'GainCorrectionFactor': 0.0,
                                 'PhaseCorrectionFactor': 0.0, 'OffsetCorrectionFactor': 0,
                                 'EventSource': xrfdc.EVNT_SRC_SYSREF if nco_on_sysref() else xrfdc.EVNT_SRC_TILE}
            logging.info(
                f"ADC tile {tile.tile_id} ADC block {block_id} is enabled!")
        else:
            logging.info(
                f"ADC tile {tile.tile_id} ADC block {block_id} is NOT enabled!")

    def config_adc_blocks(self, tile):
        """Configure all ADC blocks within a tile."""
        for block_id in range(len(tile.blocks)):
            self.config_adc_block(tile, block_id)
