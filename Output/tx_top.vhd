--------------------------------------------------------------------------------
-- File        : tx_top.vhd
-- Entity      : tx_top
-- Description : Transmit-side top (wiring only). Sends one UDP/IPv4/Ethernet
--               frame per timestamp event out on 64-bit XGMII:
--                 time_event_fifo -> order_tx_xgmii -> XGMII to the PCS
-- Notes       : - s_payload (MSB first): event_type(2) op(2) data(64) side(1)
--                 ts(18); width is C_PAYLOAD_BITS from order_tx_pkg.
--               - Inverts resetn to the active-high reset of order_tx_xgmii.
--               - Each frame holds s_ready low for 10 + G_IPG_WORDS cycles.
-- Standard    : VHDL-2008
--------------------------------------------------------------------------------

library ieee;
  use ieee.std_logic_1164.all;
  use work.order_tx_pkg.all;

entity tx_top is
  generic (
    G_IPG_WORDS : positive := 2            -- idle beats after the terminate beat
  );
  port (
    clk       : in    std_logic;
    resetn    : in    std_logic;           -- synchronous, active low

    ----------------------------------------------------------------------------
    -- Slave: one timestamp event per transfer
    ----------------------------------------------------------------------------
    s_valid   : in    std_logic;
    s_ready   : out   std_logic;
    s_payload : in    std_logic_vector(C_PAYLOAD_BITS - 1 downto 0);

    ----------------------------------------------------------------------------
    -- Master: 64-bit XGMII to the PCS
    ----------------------------------------------------------------------------
    xgmii_txd : out   std_logic_vector(63 downto 0);
    xgmii_txc : out   std_logic_vector(7 downto 0)
  );
end entity tx_top;

architecture rtl of tx_top is

  signal rst : std_logic;

begin

  rst <= not resetn;

  u_order_tx_xgmii : entity work.order_tx_xgmii
    generic map (
      G_IPG_WORDS => G_IPG_WORDS
    )
    port map (
      clk           => clk,
      rst           => rst,

      s_axis_tvalid => s_valid,
      s_axis_tready => s_ready,
      s_axis_tdata  => s_payload,

      xgmii_txd     => xgmii_txd,
      xgmii_txc     => xgmii_txc
    );

end architecture rtl;
