--------------------------------------------------------------------------------
-- File        : level_array.vhd
-- Entity      : level_array
-- Description : The C_NUM_SIDES price level tables (ram_sdp each), one per
--               side, addressed by level. Both sides are read every cycle;
--               writes go to one side at a time (single-bit wsel = side).
--               Geometry and band-table checks come from level_pkg.
-- Notes       : - Read latency C_LVL_READ_LATENCY (1 by default).
--               - Read-during-write returns old data; price_storage forwards
--                 from its write stage for same-level updates.
--               - No valid bit or init: occupancy lives in price_storage.
--               - Slots above C_LVL_USED are allocated but never written.
--               - One read port per side, shared by aggregation and publish.
-- Standard    : VHDL-2008
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

use work.level_cfg_pkg.all;
use work.level_band_pkg.all;
use work.level_pkg.all;

entity level_array is
  port (
    clk   : in  std_logic;

    ----------------------------------------------------------------------------
    -- Write port: one side at a time, chosen by wsel ('0' = side 0,
    -- '1' = side 1 - the design's side encoding)
    ----------------------------------------------------------------------------
    we    : in  std_logic;
    wsel  : in  std_logic;
    waddr : in  t_lvl_addr;
    wdata : in  t_level;

    ----------------------------------------------------------------------------
    -- Read ports: one address and one result per side, every cycle
    ----------------------------------------------------------------------------
    raddr : in  t_lvl_addr_set;
    rdata : out t_level_set
  );
end entity level_array;


architecture rtl of level_array is

  -- One write enable per side, at most one high at a time
  signal we_side : t_lvl_flags;

begin

  ------------------------------------------------------------------------------
  -- Band table validation (elaboration time): the index must be monotone
  -- and bijective over legal prices
  ------------------------------------------------------------------------------

  -- Ascending, non-overlapping bands
  g_band_order : for b in 1 to C_NUM_BANDS - 1 generate
    assert C_BANDS(b).lo_cent > C_BANDS(b - 1).lo_cent
      report "level_array: band " & integer'image(b) & " starts at " &
             integer'image(C_BANDS(b).lo_cent) & "c, which is not above band " &
             integer'image(b - 1) & " at " &
             integer'image(C_BANDS(b - 1).lo_cent) & "c. Bands must ascend."
      severity failure;
  end generate g_band_order;

  -- Each band's width must be a whole number of its ticks
  g_band_divides : for b in 0 to C_NUM_BANDS - 1 generate
    assert (C_BAND_MAP(b).hi_px - C_BAND_MAP(b).lo_px)
             mod C_BAND_MAP(b).tick_px = 0
      report "level_array: band " & integer'image(b) & " spans " &
             integer'image(C_BAND_MAP(b).hi_px - C_BAND_MAP(b).lo_px) &
             " price units, which is not a whole number of " &
             integer'image(C_BAND_MAP(b).tick_px) & "-unit ticks."
      severity failure;
  end generate g_band_divides;

  -- Wire resolution must be at least 0.1c
  assert C_PX_PER_CENT mod 10 = 0
    report "level_array: C_PX_PER_CENT = " & integer'image(C_PX_PER_CENT) &
           " is not a multiple of 10. Tick sizes are given in tenths of a " &
           "cent and cannot be represented at this wire resolution."
    severity failure;

  -- The cap has to sit inside the last band, or levels go missing.
  assert C_LVL_MAX_CENT > C_BANDS(C_NUM_BANDS - 1).lo_cent
    report "level_array: C_LVL_MAX_CENT = " & integer'image(C_LVL_MAX_CENT) &
           "c is not above the start of the last band at " &
           integer'image(C_BANDS(C_NUM_BANDS - 1).lo_cent) & "c."
    severity failure;

  ------------------------------------------------------------------------------
  -- Geometry guard rails
  ------------------------------------------------------------------------------
  assert C_LVL_ADDR_W <= C_LVL_ADDR_W_MAX
    report "level_array: C_LVL_MAX_CENT = " & integer'image(C_LVL_MAX_CENT) &
           "c needs " & integer'image(C_LVL_LEVELS) & " levels and " &
           integer'image(C_LVL_ADDR_W) & " address bits, across " &
           integer'image(C_NUM_SIDES) & " sides. Above " &
           integer'image(C_LVL_ADDR_W_MAX) &
           " the array will not elaborate in reasonable time or synthesise. " &
           "Lower the price cap."
    severity failure;

  -- The price field must hold the cap (compared in the log domain)
  assert C_LVL_PRICE_W >= natural(ceil(log2(real(C_LVL_MAX_PX + 1))))
    report "level_array: C_LVL_PRICE_W = " & integer'image(C_LVL_PRICE_W) &
           " bits cannot represent the maximum price of " &
           integer'image(C_LVL_MAX_PX) & " units, which needs " &
           integer'image(natural(ceil(log2(real(C_LVL_MAX_PX + 1))))) & "."
    severity failure;

  assert C_LVL_GRP_W < C_LVL_ADDR_W
    report "level_array: C_LVL_GRP_W = " & integer'image(C_LVL_GRP_W) &
           " is not smaller than C_LVL_ADDR_W = " &
           integer'image(C_LVL_ADDR_W) &
           ". The priority encoder would have a single group, i.e. be flat, " &
           "and will not close timing at this depth."
    severity warning;

  -- A single-bit wsel can name only two tables; a third would never be
  -- written (fatal). To go wider, restore t_lvl_sel and the unsigned
  -- compare in g_wdecode.
  assert C_NUM_SIDES <= 2
    report "level_array: C_NUM_SIDES = " & integer'image(C_NUM_SIDES) &
           ", but wsel is a single bit and can only select 2 tables. Sides " &
           "2 and above would be allocated and readable but never writable. " &
           "Widen wsel to t_lvl_sel to support more."
    severity failure;

  -- Report how much of the allocated memory the band map can reach
  assert C_LVL_USED = C_LVL_DEPTH
    report "level_array: " & integer'image(C_LVL_USED) & " of " &
           integer'image(C_LVL_DEPTH) & " allocated slots are reachable (" &
           integer'image(100 * C_LVL_USED / C_LVL_DEPTH) &
           "%). ram_sdp rounds depth to a power of two; see the header note " &
           "on adding G_DEPTH to reclaim the remainder."
    severity note;

  -- Printed once at elaboration so a simulation log records what was built
  assert false
    report "level_array geometry: " & level_geometry_string
    severity note;

  ------------------------------------------------------------------------------
  -- Decode wsel into per-side write enables (a metavalue drops the write)
  ------------------------------------------------------------------------------
  g_wdecode : for s in 0 to C_NUM_SIDES - 1 generate
    we_side(s) <= we when (s = 0 and wsel = '0')
                      or (s = 1 and wsel = '1')
                  else '0';
  end generate g_wdecode;

  ------------------------------------------------------------------------------
  -- The tables: identical and independent, both sides read every cycle
  ------------------------------------------------------------------------------
  g_sides : for s in 0 to C_NUM_SIDES - 1 generate

    u_ram : entity work.ram_sdp
      generic map (
        G_ADDR_W    => C_LVL_ADDR_W,
        G_DATA_W    => C_LEVEL_W,
        G_OUT_REG   => C_LVL_RAM_OUT_REG,
        G_RAM_STYLE => C_LVL_RAM_STYLE
      )
      port map (
        clk   => clk,
        we    => we_side(s),
        waddr => waddr,
        wdata => wdata,
        raddr => raddr(s),
        rdata => rdata(s)
      );

  end generate g_sides;

end architecture rtl;
